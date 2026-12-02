import ReplayKit
import CoreMedia

private struct UncheckedSampleBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    private let store = HLSMemoryStore(port: CropConfiguration.defaultPort)
    private lazy var httpServer = LocalHTTPServer(port: CropConfiguration.defaultPort, store: store)
    private let cropPipeline = PixelCropPipeline()
    private lazy var encoder = HLSSegmentEncoder(store: store)
    private let processQueue = DispatchQueue(label: "com.collacast.crop", qos: .userInteractive)
    private let frameGate = DispatchSemaphore(value: 1)

    override init() {
        super.init()
        store.onConfigChanged = { [weak self] newConfig in
            self?.encoder.reconfigureIfNeeded(config: newConfig)
        }
        store.onStopRequested = { [weak self] in
            self?.stopFromHostApp()
        }
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        store.setStreaming(true)
        do {
            try httpServer.start()
        } catch {
            finishBroadcastWithError(error)
            return
        }
        encoder.start()
    }

    override func broadcastPaused() {
        // Keep HTTP server and heartbeat alive cleanly.
    }

    override func broadcastResumed() {
        // Resumes incoming ReplayKit frames automatically.
    }

    override func broadcastFinished() {
        store.setStreaming(false)
        encoder.stop()
        httpServer.stop()
    }

    private func stopFromHostApp() {
        store.setStreaming(false)
        encoder.stop { [weak self] in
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
        guard sampleBufferType == .video else {
            return
        }

        // Drop incoming frame immediately if GPU crop is busy to prevent memory buildup & latency queue.
        guard frameGate.wait(timeout: .now()) == .success else {
            store.recordFrameStats(processed: false, inputW: 0, inputH: 0, cropDesc: "busy-drop")
            return
        }

        let config = store.currentConfig()
        let boxedSample = UncheckedSampleBufferBox(buffer: sampleBuffer)
        processQueue.async { [weak self] in
            guard let self else { return }
            defer { self.frameGate.signal() }
            autoreleasepool {
                if let processed = self.cropPipeline.process(sampleBuffer: boxedSample.buffer, config: config) {
                    self.store.recordFrameStats(
                        processed: true,
                        inputW: processed.inputW,
                        inputH: processed.inputH,
                        cropDesc: processed.cropDesc
                    )
                    self.encoder.updateLatestPixelBuffer(processed.pixelBuffer)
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
