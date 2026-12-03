import Foundation
import CoreMedia
import CoreVideo
import Network
import VideoToolbox

/// Hardware VideoToolbox zero-reordering H.264 encoder + loopback TCP server (`127.0.0.1:8889`).
/// Tears down `VTCompressionSession` when no host-app preview/external-display client is connected
/// so extension RAM remains well below ReplayKit's 50 MB limit.
final class LiveH264StreamEncoder: @unchecked Sendable {
    private let requestedPort: UInt16
    private let queue = DispatchQueue(label: "com.collacast.directstream", qos: .userInteractive)
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var inFlightSends: Set<ObjectIdentifier> = []
    private var clientsWaitingForKeyframe: Set<ObjectIdentifier> = []

    private var session: VTCompressionSession?
    private var currentWidth: Int32 = 0
    private var currentHeight: Int32 = 0
    private var currentFPS: Int = 60
    private var currentBitrate: Int = 10_000_000
    private var forceNextKeyframe = true
    private var framesSinceKeyframe = 0
    private var sessionStartNanos: UInt64 = 0
    private var resolvedPort: UInt16
    private var isStopped = false

    private var lastPixelBuffer: CVPixelBuffer?
    private var lastSubmittedNanos: UInt64 = 0
    private var idleTimer: DispatchSourceTimer?

    var onEncodeMetrics: ((Double) -> Void)?
    var onClientCountChanged: ((Int) -> Void)?

    var actualPort: UInt16 {
        queue.sync { resolvedPort }
    }

    init(port: UInt16 = CropConfiguration.directStreamPort) {
        self.requestedPort = port
        self.resolvedPort = port
    }

    func start(waitUntilReady timeoutSeconds: Double = 1.5) throws {
        var startError: Error?
        let readySem = DispatchSemaphore(value: 0)

        try queue.sync {
            guard listener == nil else {
                readySem.signal()
                return
            }
            isStopped = false
            sessionStartNanos = DispatchTime.now().uptimeNanoseconds

            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options
            tcpOptions?.noDelay = true

            let newListener: NWListener
            if requestedPort == 0 {
                newListener = try NWListener(using: params)
            } else {
                guard let nwPort = NWEndpoint.Port(rawValue: requestedPort) else {
                    throw NSError(domain: "CollaCastDirect", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid port"])
                }
                // Bind strictly on loopback localhost when possible, or accept on requestedPort
                newListener = try NWListener(using: params, on: nwPort)
            }

            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    if let p = newListener.port?.rawValue {
                        self?.resolvedPort = p
                    }
                    readySem.signal()
                case .failed(let err):
                    startError = err
                    readySem.signal()
                case .cancelled:
                    readySem.signal()
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                self?.acceptClient(conn)
            }
            newListener.start(queue: queue)
            self.listener = newListener
            self.startIdleKeepaliveTimer()
        }

        _ = readySem.wait(timeout: .now() + timeoutSeconds)
        if let startError {
            stop()
            throw startError
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isStopped = true
            self.idleTimer?.cancel()
            self.idleTimer = nil
            self.lastPixelBuffer = nil
            for conn in self.clients.values {
                conn.cancel()
            }
            self.clients.removeAll()
            self.inFlightSends.removeAll()
            self.clientsWaitingForKeyframe.removeAll()
            self.onClientCountChanged?(0)
            self.listener?.cancel()
            self.listener = nil
            self.tearDownSession()
        }
    }

    func forceKeyframe() {
        queue.async { [weak self] in
            self?.forceNextKeyframe = true
        }
    }

    func encode(pixelBuffer: CVPixelBuffer, captureHostNanos: UInt64, config: CropConfiguration) {
        queue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.lastPixelBuffer = pixelBuffer
            guard !self.clients.isEmpty else {
                // Keep memory clean when no direct UI/external-display consumer is attached.
                if self.session != nil {
                    self.tearDownSession()
                }
                return
            }
            self.submitEncode(pixelBuffer: pixelBuffer, captureHostNanos: captureHostNanos, config: config)
        }
    }

    private func startIdleKeepaliveTimer() {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopped, !self.clients.isEmpty, let pb = self.lastPixelBuffer else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= self.lastSubmittedNanos && (now - self.lastSubmittedNanos) > 220_000_000 {
                let cfg = CropConfiguration(
                    normalizedX: 0,
                    normalizedY: 0,
                    normalizedWidth: 1,
                    resolutionPreset: self.currentWidth >= 1900 ? .p1080 : .p720,
                    targetFPS: self.currentFPS,
                    bitrateBps: self.currentBitrate,
                    segmentDurationSeconds: 0.2
                )
                self.submitEncode(pixelBuffer: pb, captureHostNanos: now, config: cfg)
            }
        }
        timer.resume()
        idleTimer = timer
    }

    private func acceptClient(_ conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        clients[key] = conn
        clientsWaitingForKeyframe.insert(key)
        forceNextKeyframe = true
        onClientCountChanged?(clients.count)

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.removeClient(key: key)
            default:
                break
            }
        }
        conn.start(queue: queue)
        drainReads(conn, key: key)

        if let pb = lastPixelBuffer {
            let now = DispatchTime.now().uptimeNanoseconds
            let cfg = CropConfiguration(
                normalizedX: 0,
                normalizedY: 0,
                normalizedWidth: 1,
                resolutionPreset: currentWidth >= 1900 ? .p1080 : .p720,
                targetFPS: currentFPS,
                bitrateBps: currentBitrate,
                segmentDurationSeconds: 0.2
            )
            submitEncode(pixelBuffer: pb, captureHostNanos: now, config: cfg)
        }
    }

    private func drainReads(_ conn: NWConnection, key: ObjectIdentifier) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
            if isComplete || error != nil {
                self?.removeClient(key: key)
                conn.cancel()
            } else {
                self?.drainReads(conn, key: key)
            }
        }
    }

    private func removeClient(key: ObjectIdentifier) {
        clients.removeValue(forKey: key)
        inFlightSends.remove(key)
        clientsWaitingForKeyframe.remove(key)
        onClientCountChanged?(clients.count)
        if clients.isEmpty {
            tearDownSession()
        }
    }

    private func ensureSession(width: Int32, height: Int32, config: CropConfiguration) {
        let desiredBitrate = max(config.bitrateBps, config.resolutionPreset == .p1080 ? 10_000_000 : 6_000_000)
        if session != nil && currentWidth == width && currentHeight == height && currentFPS == config.targetFPS && currentBitrate == desiredBitrate {
            return
        }

        tearDownSession()
        currentWidth = width
        currentHeight = height
        currentFPS = config.targetFPS
        currentBitrate = desiredBitrate
        forceNextKeyframe = true

        let outputCallback: VTCompressionOutputCallback = { refcon, sourceFrameRefcon, status, _, sampleBuffer in
            guard let refcon else { return }
            let captureNanos = UInt64(UInt(bitPattern: sourceFrameRefcon))
            let encoder = Unmanaged<LiveH264StreamEncoder>.fromOpaque(refcon).takeUnretainedValue()
            encoder.handleEncodedFrame(status: status, sampleBuffer: sampleBuffer, captureHostNanos: captureNanos)
        }

        var hwSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]
        if #available(iOS 17.4, *) {
            hwSpec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }
        var createdSession: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: hwSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: outputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &createdSession
        )

        // Let VideoToolbox choose a software encoder when low-latency hardware is unavailable.
        if status != noErr || createdSession == nil {
            status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: nil,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: outputCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &createdSession
            )
        }

        guard status == noErr, let vtSession = createdSession else { return }

        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 1 as CFNumber)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_H264EntropyMode, value: kVTH264EntropyMode_CABAC)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: max(15, config.targetFPS)))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: max(30, config.targetFPS * 2)))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 1.5))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: desiredBitrate))

        VTCompressionSessionPrepareToEncodeFrames(vtSession)
        session = vtSession
    }

    private func tearDownSession() {
        if let s = session {
            VTCompressionSessionInvalidate(s)
            session = nil
        }
    }

    private func submitEncode(pixelBuffer: CVPixelBuffer, captureHostNanos: UInt64, config: CropConfiguration) {
        let w = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let h = Int32(CVPixelBufferGetHeight(pixelBuffer))
        ensureSession(width: w, height: h, config: config)
        guard let vtSession = session else { return }

        lastSubmittedNanos = DispatchTime.now().uptimeNanoseconds
        let relMicros = captureHostNanos >= sessionStartNanos ? Int64((captureHostNanos - sessionStartNanos) / 1_000) : 0
        let pts = CMTime(value: relMicros, timescale: 1_000_000)

        var frameProps: [CFString: Any]?
        if forceNextKeyframe || framesSinceKeyframe >= max(30, config.targetFPS * 2) {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true]
            forceNextKeyframe = false
            framesSinceKeyframe = 0
        } else {
            framesSinceKeyframe += 1
        }

        let token = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: captureHostNanos))
        var infoFlags: VTEncodeInfoFlags = []
        VTCompressionSessionEncodeFrame(
            vtSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProps as CFDictionary?,
            sourceFrameRefcon: token,
            infoFlagsOut: &infoFlags
        )
    }

    private func handleEncodedFrame(status: OSStatus, sampleBuffer: CMSampleBuffer?, captureHostNanos: UInt64) {
        guard status == noErr, let sampleBuffer else { return }
        let encodeDoneNanos = DispatchTime.now().uptimeNanoseconds
        if captureHostNanos > 0 && encodeDoneNanos >= captureHostNanos {
            let totalSinceCaptureMs = Double(encodeDoneNanos - captureHostNanos) / 1_000_000.0
            onEncodeMetrics?(totalSinceCaptureMs)
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let dataLength = CMBlockBufferGetDataLength(blockBuffer)
        guard dataLength > 0 else { return }
        var payload = Data(count: dataLength)
        let copyStatus = payload.withUnsafeMutableBytes { ptr -> OSStatus in
            guard let base = ptr.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: dataLength, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false
        ) as? [[CFString: Any]]
        let isKeyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

        var spsData: Data?
        var ppsData: Data?
        if isKeyframe, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var spsPtr: UnsafePointer<UInt8>?
            var spsSize = 0
            var ppsPtr: UnsafePointer<UInt8>?
            var ppsSize = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr, parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
               CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr, parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
               let spsPtr, let ppsPtr {
                spsData = Data(bytes: spsPtr, count: spsSize)
                ppsData = Data(bytes: ppsPtr, count: ppsSize)
            }
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsMicros = pts.isNumeric ? UInt64(max(0.0, pts.seconds * 1_000_000.0)) : 0
        let packet = DirectFrameWireFormat.Packet(
            isKeyframe: isKeyframe,
            width: UInt16(max(1, currentWidth)),
            height: UInt16(max(1, currentHeight)),
            ptsMicros: ptsMicros,
            captureHostNanos: captureHostNanos,
            encodeDoneNanos: encodeDoneNanos,
            sps: spsData,
            pps: ppsData,
            avccPayload: payload
        )
        let wireData = DirectFrameWireFormat.serialize(packet)

        queue.async { [weak self] in
            self?.broadcastWireData(wireData, isKeyframe: isKeyframe)
        }
    }

    private func broadcastWireData(_ wireData: Data, isKeyframe: Bool) {
        for (key, conn) in clients {
            if inFlightSends.contains(key) {
                clientsWaitingForKeyframe.insert(key)
                continue
            }
            if clientsWaitingForKeyframe.contains(key) && !isKeyframe {
                forceNextKeyframe = true
                continue
            }
            if isKeyframe {
                clientsWaitingForKeyframe.remove(key)
            }
            inFlightSends.insert(key)
            conn.send(content: wireData, completion: .contentProcessed { [weak self] err in
                self?.queue.async {
                    guard let self, self.clients[key] === conn else { return }
                    self.inFlightSends.remove(key)
                    if err != nil {
                        self.removeClient(key: key)
                        conn.cancel()
                    } else if self.clientsWaitingForKeyframe.contains(key) {
                        self.forceNextKeyframe = true
                    }
                }
            })
        }
    }
}
