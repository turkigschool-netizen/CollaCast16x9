import Foundation
import AVFoundation
import CoreMedia
import Network
import Combine

/// Receives zero-delay H.264 AVCC frames over `127.0.0.1:8889` from `CollaCastBroadcast`
/// and feeds registered `AVSampleBufferDisplayLayer` surfaces immediately with `DisplayImmediately`.
@MainActor
final class DirectStreamClient: ObservableObject {
    static let shared = DirectStreamClient()

    @Published private(set) var isConnected = false
    @Published private(set) var isReceivingFrames = false
    @Published private(set) var pipelineLatencyMs: Double = 0
    @Published private(set) var ipcLatencyMs: Double = 0
    @Published private(set) var directFPS: Double = 0
    @Published private(set) var videoResolutionDesc: String = "-"

    private final class WeakLayerBox {
        weak var layer: AVSampleBufferDisplayLayer?
        init(_ layer: AVSampleBufferDisplayLayer) { self.layer = layer }
    }

    private var layers: [ObjectIdentifier: WeakLayerBox] = [:]
    private let netQueue = DispatchQueue(label: "com.collacast.directclient", qos: .userInteractive)
    private var connection: NWConnection?
    private var rxBuffer = Data()
    private var formatDesc: CMVideoFormatDescription?
    private var hasKeyframe = false
    private var shouldBeActive = false
    private var targetPort: UInt16 = CropConfiguration.directStreamPort
    private var recentReceiveNanos: [UInt64] = []

    private init() {}

    func registerLayer(_ layer: AVSampleBufferDisplayLayer) {
        let key = ObjectIdentifier(layer)
        layers[key] = WeakLayerBox(layer)
        layers = layers.filter { $0.value.layer != nil }
    }

    func unregisterLayer(_ layer: AVSampleBufferDisplayLayer) {
        layers.removeValue(forKey: ObjectIdentifier(layer))
    }

    func start(port: UInt16 = CropConfiguration.directStreamPort) {
        targetPort = port
        if shouldBeActive && connection != nil {
            return
        }
        shouldBeActive = true
        connect()
    }

    func stop() {
        shouldBeActive = false
        isConnected = false
        isReceivingFrames = false
        pipelineLatencyMs = 0
        ipcLatencyMs = 0
        directFPS = 0
        recentReceiveNanos.removeAll()
        hasKeyframe = false
        formatDesc = nil
        netQueue.async { [weak self] in
            self?.connection?.cancel()
            self?.connection = nil
            self?.rxBuffer.removeAll()
        }
        flushAllLayers()
    }

    private func flushAllLayers() {
        layers = layers.filter { $0.value.layer != nil }
        for box in layers.values {
            box.layer?.flushAndRemoveImage()
        }
    }

    private func connect() {
        let portVal = targetPort
        netQueue.async { [weak self] in
            guard let self else { return }
            self.connection?.cancel()
            self.rxBuffer.removeAll()

            guard let nwPort = NWEndpoint.Port(rawValue: portVal) else { return }
            let params = NWParameters.tcp
            let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options
            tcpOptions?.noDelay = true
            let conn = NWConnection(host: NWEndpoint.Host("127.0.0.1"), port: nwPort, using: params)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    Task { @MainActor in
                        self.isConnected = true
                        self.hasKeyframe = false
                    }
                    self.receiveLoop(on: conn)
                case .failed, .cancelled:
                    Task { @MainActor in
                        self.isConnected = false
                        self.isReceivingFrames = false
                        guard self.shouldBeActive else { return }
                        try? await Task.sleep(nanoseconds: 400_000_000)
                        if self.shouldBeActive {
                            self.connect()
                        }
                    }
                default:
                    break
                }
            }
            conn.start(queue: self.netQueue)
        }
    }

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.rxBuffer.append(data)
                var popped: [DirectFrameWireFormat.Packet] = []
                while let pkt = DirectFrameWireFormat.tryPopPacket(from: &self.rxBuffer) {
                    popped.append(pkt)
                }
                if !popped.isEmpty {
                    let rxNanos = DispatchTime.now().uptimeNanoseconds
                    Task { @MainActor in
                        for pkt in popped {
                            self.handlePacket(pkt, receivedAtNanos: rxNanos)
                        }
                    }
                }
            }

            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.receiveLoop(on: conn)
        }
    }

    private func handlePacket(_ packet: DirectFrameWireFormat.Packet, receivedAtNanos: UInt64) {
        if let sps = packet.sps, let pps = packet.pps {
            var newDesc: CMVideoFormatDescription?
            let status: OSStatus = sps.withUnsafeBytes { spsBuf in
                pps.withUnsafeBytes { ppsBuf in
                    guard let spsBase = spsBuf.bindMemory(to: UInt8.self).baseAddress,
                          let ppsBase = ppsBuf.bindMemory(to: UInt8.self).baseAddress else {
                        return -1
                    }
                    let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                    let sizes: [Int] = [sps.count, pps.count]
                    return pointers.withUnsafeBufferPointer { ptrBuf in
                        sizes.withUnsafeBufferPointer { sizeBuf in
                            CMVideoFormatDescriptionCreateFromH264ParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 2,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: sizeBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                formatDescriptionOut: &newDesc
                            )
                        }
                    }
                }
            }
            if status == noErr, let newDesc {
                formatDesc = newDesc
            }
        }

        if packet.isKeyframe {
            hasKeyframe = true
        }
        guard hasKeyframe, let fmt = formatDesc else { return }

        guard let sampleBuffer = buildSampleBuffer(payload: packet.avccPayload, formatDesc: fmt, ptsMicros: packet.ptsMicros) else {
            return
        }

        enqueueSampleBuffer(sampleBuffer)

        isReceivingFrames = true
        videoResolutionDesc = "\(packet.width)×\(packet.height)"

        recentReceiveNanos.append(receivedAtNanos)
        let cutoff = receivedAtNanos > 1_000_000_000 ? receivedAtNanos - 1_000_000_000 : 0
        recentReceiveNanos.removeAll { $0 < cutoff }
        directFPS = Double(recentReceiveNanos.count)

        let finishNanos = DispatchTime.now().uptimeNanoseconds
        if packet.encodeDoneNanos > 0 && finishNanos >= packet.encodeDoneNanos {
            let ms = Double(finishNanos - packet.encodeDoneNanos) / 1_000_000.0
            ipcLatencyMs = ipcLatencyMs == 0 ? ms : (ipcLatencyMs * 0.8 + ms * 0.2)
        }
        if packet.captureHostNanos > 0 && finishNanos >= packet.captureHostNanos {
            let totalMs = Double(finishNanos - packet.captureHostNanos) / 1_000_000.0
            pipelineLatencyMs = pipelineLatencyMs == 0 ? totalMs : (pipelineLatencyMs * 0.8 + totalMs * 0.2)
        }
    }

    private func buildSampleBuffer(payload: Data, formatDesc: CMVideoFormatDescription, ptsMicros: UInt64) -> CMSampleBuffer? {
        let len = payload.count
        guard len > 0 else { return nil }

        var blockBuffer: CMBlockBuffer?
        let allocStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: len,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: len,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard allocStatus == kCMBlockBufferNoErr, let block = blockBuffer,
              CMBlockBufferAssureBlockMemory(block) == kCMBlockBufferNoErr else { return nil }

        let copyStatus = payload.withUnsafeBytes { ptr -> OSStatus in
            guard let base = ptr.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: len)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: Int64(ptsMicros), timescale: 1_000_000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = len
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let ready = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(ready, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return ready
    }

    private func enqueueSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        layers = layers.filter { $0.value.layer != nil }
        for box in layers.values {
            guard let layer = box.layer else { continue }
            if layer.status == .failed {
                layer.flush()
            }
            if layer.isReadyForMoreMediaData {
                layer.enqueue(sampleBuffer)
            }
        }
    }
}
