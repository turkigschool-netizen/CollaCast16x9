import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import UniformTypeIdentifiers

/// Encodes independent H.264/AAC fMP4 segments for local AirPlay Video playback.
/// Accepts real `RPSampleBufferType.audioApp` PCM (handling Big/Little-Endian conversion seamlessly)
/// and falls back to silent AAC heartbeat frames during quiet periods so AirPlay never stalls.
final class HLSSegmentEncoder: NSObject, AVAssetWriterDelegate {
    private let store: HLSMemoryStore
    private let encodeQueue = DispatchQueue(label: "com.collacast.hlsencode", qos: .userInitiated)

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var silentAudioFormatDesc: CMAudioFormatDescription?

    private var latestPixelBuffer: CVPixelBuffer?
    private var sessionStarted = false
    private var sessionBaseHostTime: CMTime = .invalid
    private var lastVideoRelPTS: CMTime = .invalid
    private var totalAudioFramesSent: Int64 = 0
    private var lastRealAudioHostNanos: UInt64 = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var activeConfig: CropConfiguration
    private var isStopped = false

    private let audioSampleRate: Double = 48_000
    private let audioChannels: UInt32 = 2

    init(store: HLSMemoryStore) {
        self.store = store
        self.activeConfig = store.currentConfig()
        super.init()
        setupSilentAudioFormatDescription()
    }

    func start() {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.isStopped = false
            self.activeConfig = self.store.currentConfig()
            guard self.activeConfig.hlsEnabled else { return }
            self.configureWriter(with: self.activeConfig)
            self.startHeartbeat()
        }
    }

    func stop(completion: (() -> Void)? = nil) {
        encodeQueue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.isStopped = true
            self.heartbeatTimer?.cancel()
            self.heartbeatTimer = nil
            self.latestPixelBuffer = nil
            self.tearDownWriter(completion: completion)
        }
    }

    func reconfigureIfNeeded(config: CropConfiguration) {
        encodeQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }

            if !config.hlsEnabled {
                self.activeConfig = config
                self.heartbeatTimer?.cancel()
                self.heartbeatTimer = nil
                self.tearDownWriter()
                return
            }

            let writerInactive = (self.writer == nil)
            let needsWriterReset = writerInactive
                || config.resolutionPreset != self.activeConfig.resolutionPreset
                || config.targetFPS != self.activeConfig.targetFPS
                || abs(config.segmentDurationSeconds - self.activeConfig.segmentDurationSeconds) > 0.01
                || config.bitrateBps != self.activeConfig.bitrateBps

            if needsWriterReset {
                self.activeConfig = config
                self.heartbeatTimer?.cancel()
                self.heartbeatTimer = nil
                self.tearDownWriter { [weak self] in
                    guard let self, !self.isStopped, self.activeConfig.hlsEnabled else { return }
                    self.configureWriter(with: config)
                    self.startHeartbeat()
                }
            }
        }
    }

    func updateLatestPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        encodeQueue.async { [weak self] in
            guard let self, !self.isStopped else { return }
            self.latestPixelBuffer = pixelBuffer
            guard self.activeConfig.hlsEnabled, self.writer != nil else { return }
            self.emitVideoFrameIfReady(force: true)
        }
    }

    func appendAppAudio(_ sampleBuffer: CMSampleBuffer) {
        let converted = normalizeAppAudioSampleBuffer(sampleBuffer)
        guard let normalized = converted else { return }
        store.recordAudioBufferReceived()

        encodeQueue.async { [weak self] in
            guard let self, !self.isStopped, self.activeConfig.hlsEnabled else { return }
            guard let w = self.writer, w.status == .writing, self.sessionStarted,
                  let aInput = self.audioInput, aInput.isReadyForMoreMediaData else {
                return
            }

            let now = CMClockGetTime(CMClockGetHostTimeClock())
            let relSeconds = max(0.0, CMTimeSubtract(now, self.sessionBaseHostTime).seconds)
            let targetFrameOffset = Int64(relSeconds * self.audioSampleRate)
            if targetFrameOffset > self.totalAudioFramesSent {
                // Keep timeline tightly synchronized without gap jumps.
                self.totalAudioFramesSent = targetFrameOffset
            }

            let pts = CMTime(value: self.totalAudioFramesSent, timescale: Int32(self.audioSampleRate))
            let numSamples = CMSampleBufferGetNumSamples(normalized)
            if let desc = CMSampleBufferGetFormatDescription(normalized),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
               asbd.mSampleRate > 0 {
                let resampledFrames = Int64(round(Double(numSamples) * (self.audioSampleRate / asbd.mSampleRate)))
                if let retimed = self.retimeAudioSampleBuffer(normalized, pts: pts) {
                    if aInput.append(retimed) {
                        self.totalAudioFramesSent += max(1, resampledFrames)
                        self.lastRealAudioHostNanos = DispatchTime.now().uptimeNanoseconds
                    }
                }
            }
        }
    }

    // MARK: - Setup & Teardown

    private func setupSilentAudioFormatDescription() {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: audioSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: audioChannels,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        silentAudioFormatDesc = desc
    }

    private func configureWriter(with config: CropConfiguration) {
        let w = AVAssetWriter(contentType: .mpeg4Movie)
        w.outputFileTypeProfile = .mpeg4AppleHLS
        w.preferredOutputSegmentInterval = CMTime(seconds: config.segmentDurationSeconds, preferredTimescale: 600)
        w.initialSegmentStartTime = .zero
        w.delegate = self

        let outW = config.resolutionPreset.width
        let outH = config.resolutionPreset.height
        let keyFrameCount = max(1, Int(round(Double(config.targetFPS) * config.segmentDurationSeconds)))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: config.bitrateBps,
                AVVideoMaxKeyFrameIntervalKey: keyFrameCount,
                AVVideoExpectedSourceFrameRateKey: config.targetFPS,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoH264EntropyModeKey: AVVideoH264EntropyModeCABAC,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH
        ]
        let pixelAdaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: adaptorAttrs
        )

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: audioSampleRate,
            AVNumberOfChannelsKey: Int(audioChannels),
            AVEncoderBitRateKey: 96_000
        ]
        let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        aInput.expectsMediaDataInRealTime = true

        if w.canAdd(vInput) { w.add(vInput) }
        if w.canAdd(aInput) { w.add(aInput) }

        w.startWriting()

        self.writer = w
        self.videoInput = vInput
        self.adaptor = pixelAdaptor
        self.audioInput = aInput
        self.sessionStarted = false
        self.sessionBaseHostTime = .invalid
        self.lastVideoRelPTS = .invalid
        self.totalAudioFramesSent = 0
        self.lastRealAudioHostNanos = 0
    }

    private func tearDownWriter(completion: (() -> Void)? = nil) {
        guard let w = writer else {
            completion?()
            return
        }
        let vIn = videoInput
        let aIn = audioInput
        writer = nil
        videoInput = nil
        adaptor = nil
        audioInput = nil
        sessionStarted = false
        sessionBaseHostTime = .invalid
        lastVideoRelPTS = .invalid
        totalAudioFramesSent = 0

        if w.status == .writing {
            vIn?.markAsFinished()
            aIn?.markAsFinished()
        }
        w.delegate = nil
        w.cancelWriting()
        completion?()
    }

    private func startHeartbeat() {
        let intervalMs = max(16, Int(1000.0 / Double(max(15, activeConfig.targetFPS))))
        let timer = DispatchSource.makeTimerSource(queue: encodeQueue)
        timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs))
        timer.setEventHandler { [weak self] in
            self?.emitVideoFrameIfReady(force: false)
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func emitVideoFrameIfReady(force: Bool) {
        guard !isStopped,
              let pixelBuffer = latestPixelBuffer,
              let w = writer,
              w.status == .writing,
              let vInput = videoInput,
              let pixelAdaptor = adaptor else {
            return
        }

        let now = CMClockGetTime(CMClockGetHostTimeClock())

        if !sessionStarted {
            sessionBaseHostTime = now
            w.startSession(atSourceTime: .zero)
            sessionStarted = true
            lastVideoRelPTS = .zero
            totalAudioFramesSent = 0
            pixelAdaptor.append(pixelBuffer, withPresentationTime: .zero)
            pumpSilentAudioIfQuiet(relSeconds: 0.0)
            return
        }

        let relPTS = CMTimeConvertScale(
            CMTimeSubtract(now, sessionBaseHostTime),
            timescale: 600,
            method: .default
        )
        let minFrameDelta = 1.0 / Double(max(15, activeConfig.targetFPS))
        let elapsed = CMTimeSubtract(relPTS, lastVideoRelPTS).seconds
        let minAccepted = force ? 0.004 : (minFrameDelta * 0.85)
        if elapsed >= minAccepted, vInput.isReadyForMoreMediaData {
            lastVideoRelPTS = relPTS
            pixelAdaptor.append(pixelBuffer, withPresentationTime: relPTS)
        }

        pumpSilentAudioIfQuiet(relSeconds: max(0.0, relPTS.seconds))
    }

    private func pumpSilentAudioIfQuiet(relSeconds: Double) {
        let nowNanos = DispatchTime.now().uptimeNanoseconds
        if lastRealAudioHostNanos > 0 && nowNanos >= lastRealAudioHostNanos && (nowNanos - lastRealAudioHostNanos) < 45_000_000 {
            return
        }
        guard let aInput = audioInput,
              let fmt = silentAudioFormatDesc else {
            return
        }

        let desiredTotalFrames = max(1024, Int64((relSeconds + 0.015) * audioSampleRate))

        var iterations = 0
        while (desiredTotalFrames - totalAudioFramesSent) >= 1024,
              aInput.isReadyForMoreMediaData,
              iterations < 4 {
            iterations += 1
            let chunkFrames = min(2048, Int(desiredTotalFrames - totalAudioFramesSent))
            let chunkPTS = CMTime(value: totalAudioFramesSent, timescale: Int32(audioSampleRate))
            let byteCount = chunkFrames * 4

            var blockBuffer: CMBlockBuffer?
            let status = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
            guard status == noErr, let blockBuffer else { break }
            guard CMBlockBufferFillDataBytes(with: 0, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount) == noErr else {
                break
            }

            var sampleBuffer: CMSampleBuffer?
            let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                formatDescription: fmt,
                sampleCount: chunkFrames,
                presentationTimeStamp: chunkPTS,
                packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            )
            if sbStatus == noErr, let sampleBuffer {
                aInput.append(sampleBuffer)
                totalAudioFramesSent += Int64(chunkFrames)
            } else {
                break
            }
        }
    }

    // MARK: - ReplayKit Audio Normalization

    private func normalizeAppAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard let fmtDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) else {
            return nil
        }
        var asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }

        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        guard isBigEndian, asbd.mBitsPerChannel == 16 else {
            return sampleBuffer
        }

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return nil }

        var pcmData = Data(count: length)
        let copyStatus = pcmData.withUnsafeMutableBytes { ptr -> OSStatus in
            guard let base = ptr.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        pcmData.withUnsafeMutableBytes { rawPtr in
            let int16Buf = rawPtr.bindMemory(to: Int16.self)
            for idx in 0..<int16Buf.count {
                int16Buf[idx] = Int16(bigEndian: int16Buf[idx])
            }
        }

        asbd.mFormatFlags &= ~kAudioFormatFlagIsBigEndian
        var newDesc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &newDesc
        )
        guard let leDesc = newDesc else { return nil }

        var newBlock: CMBlockBuffer?
        let blkStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &newBlock
        )
        guard blkStatus == kCMBlockBufferNoErr, let leBlock = newBlock,
              CMBlockBufferAssureBlockMemory(leBlock) == kCMBlockBufferNoErr else { return nil }
        let replaceStatus = pcmData.withUnsafeBytes { ptr -> OSStatus in
            guard let base = ptr.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: leBlock, offsetIntoDestination: 0, dataLength: length)
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo()
        CMSampleBufferGetSampleTimingInfo(sampleBuffer, at: 0, timingInfoOut: &timing)
        var outSample: CMSampleBuffer?
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: leBlock,
            formatDescription: leDesc,
            sampleCount: CMSampleBufferGetNumSamples(sampleBuffer),
            presentationTimeStamp: timing.presentationTimeStamp,
            packetDescriptions: nil,
            sampleBufferOut: &outSample
        )
        return sbStatus == noErr ? outSample : nil
    }

    private func retimeAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer, pts: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sampleBuffer),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var outSample: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &outSample
        )
        return status == noErr ? outSample : nil
    }

    // MARK: - AVAssetWriterDelegate

    func assetWriter(
        _ writer: AVAssetWriter,
        didOutputSegmentData segmentData: Data,
        segmentType: AVAssetSegmentType,
        segmentReport: AVAssetSegmentReport?
    ) {
        switch segmentType {
        case .initialization:
            store.setInitSegment(segmentData)
        case .separable:
            let videoTrackDur = segmentReport?.trackReports
                .first(where: { $0.mediaType == .video })?
                .duration.seconds ?? store.currentConfig().segmentDurationSeconds
            store.appendSegment(segmentData, duration: videoTrackDur)
        @unknown default:
            break
        }
    }
}
