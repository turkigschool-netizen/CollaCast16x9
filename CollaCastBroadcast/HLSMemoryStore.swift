import Foundation

/// Thread-safe in-memory HLS ring buffer holding fMP4 init box (`ftyp+moov`) and short independent IDR
/// segments (`moof+mdat`). Retaining 20 short 0.25s segments (~5.0s window, <4 MB RAM at 5.5 Mbps)
/// prevents live-edge segment eviction before `AVPlayer` or an AirPlay receiver begins decoding.
final class HLSMemoryStore: @unchecked Sendable {
    struct Segment {
        let index: Int
        let duration: Double
        let data: Data
    }

    private let lock = NSLock()
    private var initSegment: Data?
    private var segments: [Segment] = []
    private let maxSegments = 20
    private var nextSequence = 1

    private var config: CropConfiguration = .default
    private var framesProcessed = 0
    private var framesDropped = 0
    private var partsGeneratedCount = 0
    private var inputWidth = 0
    private var inputHeight = 0
    private var cropRectDesc = "-"
    private var lastSegmentDuration = 0.0
    private var isStreaming = false
    private let activePort: UInt16

    var onConfigChanged: ((CropConfiguration) -> Void)?
    var onStopRequested: (() -> Void)?

    init(port: UInt16 = CropConfiguration.defaultPort) {
        self.activePort = port
    }

    func setStreaming(_ streaming: Bool) {
        lock.lock()
        isStreaming = streaming
        if !streaming {
            initSegment = nil
            segments.removeAll(keepingCapacity: false)
            nextSequence = 1
            partsGeneratedCount = 0
            lastSegmentDuration = 0.0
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

    func recordFrameStats(processed: Bool, inputW: Int, inputH: Int, cropDesc: String) {
        lock.lock()
        if processed {
            framesProcessed += 1
            inputWidth = inputW
            inputHeight = inputH
            cropRectDesc = cropDesc
        } else {
            framesDropped += 1
        }
        lock.unlock()
    }

    func setInitSegment(_ data: Data) {
        lock.lock()
        initSegment = data
        lock.unlock()
    }

    func appendPartChunk(_ data: Data, duration: Double) {
        lock.lock()
        guard isStreaming else {
            lock.unlock()
            return
        }

        let safeDuration = max(0.05, duration)
        let seg = Segment(index: nextSequence, duration: safeDuration, data: data)
        nextSequence += 1
        partsGeneratedCount += 1
        lastSegmentDuration = safeDuration
        segments.append(seg)
        if segments.count > maxSegments {
            segments.removeFirst(segments.count - maxSegments)
        }
        lock.unlock()
    }

    func getInitSegment() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return initSegment
    }

    func getSegment(index: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return segments.first(where: { $0.index == index })?.data
    }

    func buildPlaylist() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard initSegment != nil, segments.count >= 2, let first = segments.first else {
            return nil
        }

        let maxSegDur = max(1, Int(ceil(segments.map(\.duration).max() ?? 1.0)))
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(maxSegDur)",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MEDIA-SEQUENCE:\(first.index)",
            "#EXT-X-MAP:URI=\"init.mp4\""
        ]
        for seg in segments {
            lines.append(String(format: "#EXTINF:%.6f,", seg.duration))
            lines.append("seg_\(seg.index).m4s")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    func snapshot() -> StreamStatusSnapshot {
        lock.lock()
        let snap = StreamStatusSnapshot(
            isStreaming: isStreaming,
            activePort: activePort,
            lanIPv4: NetworkInterfaceHelper.currentWiFiIPv4Address(),
            segmentsGenerated: max(0, nextSequence - 1),
            partsGenerated: partsGeneratedCount,
            framesProcessed: framesProcessed,
            framesDropped: framesDropped,
            inputWidth: inputWidth,
            inputHeight: inputHeight,
            outputWidth: config.resolutionPreset.width,
            outputHeight: config.resolutionPreset.height,
            cropRectDescription: cropRectDesc,
            lastSegmentDuration: lastSegmentDuration
        )
        lock.unlock()
        return snap
    }
}
