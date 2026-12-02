import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import UniformTypeIdentifiers

/// Hardware H.264 + Silent AAC fragmented MP4 HLS encoder using `AVAssetWriter` (`mpeg4AppleHLS`).
/// Normalizes all timestamps to `.zero` relative to the first frame (`initialSegmentStartTime = .zero`)
/// and runs a frame-repeat heartbeat timer so AirPlay playback never stalls when CollaNote is static.
final class HLSSegmentEncoder: NSObject, AVAssetWriterDelegate {
    private let store: HLSMemoryStore
    private let encodeQueue = DispatchQueue(label: "com.collacast.encode", qos: .userInitiated)

    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var audioFormatDesc: CMAudioFormatDescription?

    private var latestPixelBuffer: CVPixelBuffer?
    private var sessionStarted = false
    private var sessionBaseHostTime: CMTime = .invalid
    private var lastVideoRelPTS: CMTime = .invalid
    private var totalAudioSamplesSent: Int64 = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var activeConfig: CropConfiguration
    private var isStopped = false

    private let audioSampleRate: Double = 48_000

    init(store: HLSMemoryStore) {
        self.store = store
        self.activeConfig = store.currentConfig()
        super.init()
        setupAudioFormatDescription()
    }

    func start() {
        encodeQueue.async { [weak self] in
            guard let self else { return }
            self.isStopped = false
            self.activeConfig = self.store.currentConfig()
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
            let needsWriterReset = config.resolutionPreset != self.activeConfig.resolutionPreset
                || config.targetFPS != self.activeConfig.targetFPS
                || abs(config.segmentDurationSeconds - self.activeConfig.segmentDurationSeconds) > 0.01
                || config.bitrateBps != self.activeConfig.bitrateBps

            if needsWriterReset {
                self.activeConfig = config
                self.heartbeatTimer?.cancel()
                self.heartbeatTimer = nil
                self.tearDownWriter { [weak self] in
                    guard let self, !self.isStopped else { return }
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
            self.emitFrameIfReady()
        }
    }

    private func setupAudioFormatDescription() {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: audioSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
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
        audioFormatDesc = desc
    }

    private func configureWriter(with config: CropConfiguration) {
        do {
            let w = try AVAssetWriter(contentType: .mpeg4Movie)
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
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: config.bitrateBps,
                    AVVideoMaxKeyFrameIntervalKey: keyFrameCount,
                    AVVideoMaxKeyFrameIntervalDurationKey: config.segmentDurationSeconds,
                    AVVideoExpectedSourceFrameRateKey: config.targetFPS,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel,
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
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32_000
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
            self.totalAudioSamplesSent = 0
        } catch {
            self.writer = nil
        }
    }

    private func tearDownWriter(completion: (() -> Void)? = nil) {
        guard let w = writer else {
            completion?()
            return
        }
        writer = nil
        videoInput = nil
        adaptor = nil
        audioInput = nil
        sessionStarted = false
        sessionBaseHostTime = .invalid
        lastVideoRelPTS = .invalid
        totalAudioSamplesSent = 0

        if w.status == .writing {
            w.finishWriting {
                completion?()
            }
        } else {
            w.cancelWriting()
            completion?()
        }
    }

    private func startHeartbeat() {
        let intervalMs = max(16, Int(1000.0 / Double(max(10, activeConfig.targetFPS))))
        let timer = DispatchSource.makeTimerSource(queue: encodeQueue)
        timer.schedule(deadline: .now() + .milliseconds(intervalMs), repeating: .milliseconds(intervalMs))
        timer.setEventHandler { [weak self] in
            self?.emitFrameIfReady()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func emitFrameIfReady() {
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
            totalAudioSamplesSent = 0
            pixelAdaptor.append(pixelBuffer, withPresentationTime: .zero)
            pumpSilentAudioUpTo(relSeconds: 0.0)
            return
        }

        let relPTS = CMTimeConvertScale(
            CMTimeSubtract(now, sessionBaseHostTime),
            timescale: 600,
            method: .default
        )
        let minFrameDelta = 1.0 / Double(max(10, activeConfig.targetFPS))
        let elapsed = CMTimeSubtract(relPTS, lastVideoRelPTS).seconds
        if elapsed >= (minFrameDelta * 0.8), vInput.isReadyForMoreMediaData {
            lastVideoRelPTS = relPTS
            pixelAdaptor.append(pixelBuffer, withPresentationTime: relPTS)
        }

        pumpSilentAudioUpTo(relSeconds: max(0.0, relPTS.seconds))
    }

    private func pumpSilentAudioUpTo(relSeconds: Double) {
        guard let aInput = audioInput,
              let fmt = audioFormatDesc else {
            return
        }

        let desiredTotalSamples = Int64(relSeconds * audioSampleRate) + 1024

        var iterations = 0
        while (desiredTotalSamples - totalAudioSamplesSent) >= 1024,
              aInput.isReadyForMoreMediaData,
              iterations < 4 {
            iterations += 1
            let chunk = min(2048, Int(desiredTotalSamples - totalAudioSamplesSent))
            let chunkPTS = CMTime(value: totalAudioSamplesSent, timescale: Int32(audioSampleRate))

            let byteCount = chunk * 2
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
                sampleCount: chunk,
                presentationTimeStamp: chunkPTS,
                packetDescriptions: nil,
                sampleBufferOut: &sampleBuffer
            )
            if sbStatus == noErr, let sampleBuffer {
                aInput.append(sampleBuffer)
                totalAudioSamplesSent += Int64(chunk)
            } else {
                break
            }
        }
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
                .duration.seconds ?? activeConfig.segmentDurationSeconds
            store.appendSeparableSegment(segmentData, duration: videoTrackDur)
        @unknown default:
            break
        }
    }
}
