import Foundation

/// Stores independent fMP4 segments for the local HTTP/1.1 AirPlay stream.
final class HLSMemoryStore: @unchecked Sendable {
    private struct Segment {
        let index: Int
        let duration: Double
        let data: Data
        let initialization: Int
    }

    private let lock = NSLock()
    private let maxSegments = 24
    private var segments: [Segment] = []
    private var initSegments: [Int: Data] = [:]
    private var currentInitialization = 0
    private var nextSequence = 1

    private var config: CropConfiguration = .default
    private var framesProcessed = 0
    private var framesDropped = 0
    private var audioBuffersReceived = 0
    private var inputWidth = 0
    private var inputHeight = 0
    private var cropRectDesc = "-"
    private var lastSegmentDuration = 0.0
    private var isStreaming = false
    private let activePort: UInt16

    // Rolling latency and memory telemetry
    private var emaCropMs = 0.0
    private var emaEncodeMs = 0.0
    private var lastRawOrientation: UInt32 = 1
    private var directClientsConnected = 0
    private var freeMemoryMB = 0
    private var recentFrameTimestamps: [UInt64] = []

    var onConfigChanged: ((CropConfiguration) -> Void)?
    var onStopRequested: (() -> Void)?

    init(port: UInt16 = CropConfiguration.defaultPort) {
        self.activePort = port
    }

    func setStreaming(_ streaming: Bool) {
        lock.lock()
        isStreaming = streaming
        if !streaming {
            segments.removeAll()
            initSegments.removeAll()
            currentInitialization = 0
            nextSequence = 1
            lastSegmentDuration = 0
            recentFrameTimestamps.removeAll()
        }
        lock.unlock()
    }

    func updateConfig(_ newConfig: CropConfiguration) {
        lock.lock()
        let changed = (config != newConfig)
        config = newConfig
        lock.unlock()
        if changed {
            onConfigChanged?(newConfig)
        }
    }

    func currentConfig() -> CropConfiguration {
        lock.lock()
        defer { lock.unlock() }
        return config
    }

    func recordFrameStats(
        processed: Bool,
        inputW: Int,
        inputH: Int,
        cropDesc: String,
        cropMs: Double = 0,
        rawOrientation: UInt32 = 1,
        freeMemMB: Int = 0
    ) {
        lock.lock()
        if processed {
            framesProcessed += 1
            inputWidth = inputW
            inputHeight = inputH
            cropRectDesc = cropDesc
            lastRawOrientation = rawOrientation
            if freeMemMB > 0 {
                freeMemoryMB = freeMemMB
            }
            if cropMs > 0 {
                emaCropMs = emaCropMs == 0 ? cropMs : (emaCropMs * 0.8 + cropMs * 0.2)
            }
            let now = DispatchTime.now().uptimeNanoseconds
            recentFrameTimestamps.append(now)
            let cutoff = now > 1_000_000_000 ? now - 1_000_000_000 : 0
            recentFrameTimestamps.removeAll { $0 < cutoff }
        } else {
            framesDropped += 1
        }
        lock.unlock()
    }

    func recordEncodeMs(_ ms: Double) {
        lock.lock()
        emaEncodeMs = emaEncodeMs == 0 ? ms : (emaEncodeMs * 0.8 + ms * 0.2)
        lock.unlock()
    }

    func setDirectClientsConnected(_ count: Int) {
        lock.lock()
        directClientsConnected = count
        lock.unlock()
    }

    func recordAudioBufferReceived() {
        lock.lock()
        audioBuffersReceived += 1
        lock.unlock()
    }

    func setInitSegment(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard isStreaming else { return }
        // Each writer resets its timestamps and may also change the video format.
        currentInitialization = (segments.last?.initialization ?? 0) + 1
        initSegments[currentInitialization] = data
    }

    func appendSegment(_ data: Data, duration: Double) {
        lock.lock()
        defer { lock.unlock() }
        guard isStreaming, initSegments[currentInitialization] != nil else { return }

        let safeDuration = duration.isFinite && duration > 0 ? duration : config.segmentDurationSeconds
        segments.append(Segment(
            index: nextSequence, duration: safeDuration, data: data,
            initialization: currentInitialization
        ))
        nextSequence += 1
        lastSegmentDuration = safeDuration

        if segments.count > maxSegments {
            segments.removeFirst(segments.count - maxSegments)
            if let first = segments.first {
                initSegments = initSegments.filter { $0.key >= first.initialization }
            }
        }
    }

    func getInitSegment(index: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return initSegments[index]
    }

    func getSegment(index: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return segments.first(where: { $0.index == index })?.data
    }

    func buildPlaylist() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard segments.count >= CropConfiguration.minimumHLSSegments, let first = segments.first else { return nil }

        // A fixed target duration keeps AVPlayer from rejecting a live playlist reload.
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:1",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MEDIA-SEQUENCE:\(first.index)",
            "#EXT-X-DISCONTINUITY-SEQUENCE:\(first.initialization - 1)",
            "#EXT-X-MAP:URI=\"init_\(first.initialization).mp4\""
        ]
        var initialization = first.initialization
        for segment in segments {
            if segment.initialization != initialization {
                initialization = segment.initialization
                lines.append("#EXT-X-DISCONTINUITY")
                lines.append("#EXT-X-MAP:URI=\"init_\(initialization).mp4\"")
            }
            lines.append(String(
                format: "#EXTINF:%.6f,", locale: Locale(identifier: "en_US_POSIX"), arguments: [segment.duration]
            ))
            lines.append("seg_\(segment.index).m4s")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func snapshot() -> StreamStatusSnapshot {
        lock.lock()
        let snap = StreamStatusSnapshot(
            isStreaming: isStreaming,
            activePort: activePort,
            lanIPv4: NetworkInterfaceHelper.currentWiFiIPv4Address(),
            segmentsGenerated: nextSequence - 1,
            partsGenerated: nextSequence - 1,
            framesProcessed: framesProcessed,
            framesDropped: framesDropped,
            inputWidth: inputWidth,
            inputHeight: inputHeight,
            outputWidth: config.resolutionPreset.width,
            outputHeight: config.resolutionPreset.height,
            cropRectDescription: cropRectDesc,
            lastSegmentDuration: lastSegmentDuration,
            cropAvgMs: emaCropMs,
            encodeAvgMs: emaEncodeMs,
            measuredFPS: Double(recentFrameTimestamps.count),
            freeMemoryMB: freeMemoryMB,
            rawOrientation: lastRawOrientation,
            directClientsConnected: directClientsConnected,
            audioBuffersReceived: audioBuffersReceived
        )
        lock.unlock()
        return snap
    }
}
