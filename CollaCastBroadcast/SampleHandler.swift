import ReplayKit
import CoreMedia
import os

private struct UncheckedSampleBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    private let store = HLSMemoryStore(port: CropConfiguration.defaultPort)
    private lazy var httpServer = LocalHTTPServer(port: CropConfiguration.defaultPort, store: store)
    private let directEncoder = LiveH264StreamEncoder(port: CropConfiguration.directStreamPort)
    private let cropPipeline = PixelCropPipeline()
    private lazy var hlsEncoder = HLSSegmentEncoder(store: store)
    private let processQueue = DispatchQueue(label: "com.collacast.crop", qos: .userInteractive)
    private let frameGate = DispatchSemaphore(value: 1)

    override init() {
        super.init()
        store.onConfigChanged = { [weak self] newConfig in
            self?.hlsEncoder.reconfigureIfNeeded(config: newConfig)
        }
        store.onStopRequested = { [weak self] in
            self?.stopFromHostApp()
        }
        directEncoder.onEncodeMetrics = { [weak self] ms in
            self?.store.recordEncodeMs(ms)
        }
        directEncoder.onClientCountChanged = { [weak self] count in
            self?.store.setDirectClientsConnected(count)
        }
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        store.setStreaming(true)
        do {
            try httpServer.start()
            try directEncoder.start()
        } catch {
            finishBroadcastWithError(error)
            return
        }
        hlsEncoder.start()
    }

    override func broadcastPaused() {
        // Keep HTTP, Direct TCP, and heartbeat alive cleanly.
    }

    override func broadcastResumed() {
        directEncoder.forceKeyframe()
    }

    override func broadcastFinished() {
        store.setStreaming(false)
        directEncoder.stop()
        hlsEncoder.stop()
        httpServer.stop()
    }

    private func stopFromHostApp() {
        store.setStreaming(false)
        directEncoder.stop()
        hlsEncoder.stop { [weak self] in
            self?.httpServer.stop()
            let err = NSError(
                domain: "com.collacast.broadcast",
                code: 0,
                userInfo: [NSLocalizedDescriptionKey: "تم إيقاف البث من داخل CollaCast 16:9 لحماية الخصوصية."]
            )
            self?.finishBroadcastWithError(err)
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .audioApp:
            hlsEncoder.appendAppAudio(sampleBuffer)
            return
        case .audioMic:
            return
        case .video:
            break
        @unknown default:
            return
        }

        // Drop incoming frame immediately if GPU crop is busy to prevent memory buildup & latency queue.
        guard frameGate.wait(timeout: .now()) == .success else {
            store.recordFrameStats(processed: false, inputW: 0, inputH: 0, cropDesc: "busy-drop")
            return
        }

        let captureHostNanos = DispatchTime.now().uptimeNanoseconds
        let config = store.currentConfig()
        let boxedSample = UncheckedSampleBufferBox(buffer: sampleBuffer)
        processQueue.async { [weak self] in
            guard let self else { return }
            defer { self.frameGate.signal() }
            autoreleasepool {
                if let processed = self.cropPipeline.process(sampleBuffer: boxedSample.buffer, config: config) {
                    let freeMemMB = Int(os_proc_available_memory() / (1024 * 1024))
                    self.store.recordFrameStats(
                        processed: true,
                        inputW: processed.inputW,
                        inputH: processed.inputH,
                        cropDesc: processed.cropDesc,
                        cropMs: processed.cropMs,
                        rawOrientation: processed.rawOrientation,
                        freeMemMB: freeMemMB
                    )
                    self.directEncoder.encode(
                        pixelBuffer: processed.pixelBuffer,
                        captureHostNanos: captureHostNanos,
                        config: config
                    )
                    self.hlsEncoder.updateLatestPixelBuffer(processed.pixelBuffer)
                } else {
                    self.store.recordFrameStats(
                        processed: false,
                        inputW: 0,
                        inputH: 0,
                        cropDesc: "-"
                    )
                }
            }
        }
    }
}
