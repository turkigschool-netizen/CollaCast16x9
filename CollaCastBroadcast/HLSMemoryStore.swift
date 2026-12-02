import Foundation

/// Thread-safe LL-HLS ring buffer holding fMP4 init box (`ftyp+moov`), completed parent segments,
/// live sub-second `#EXT-X-PART` fragments (`moof+mdat`), and async blocking-reload waiters.
final class HLSMemoryStore: @unchecked Sendable {
    struct PartialSegment {
        let index: Int
        let duration: Double
        let data: Data
    }

    struct Segment {
        let index: Int
        let duration: Double
        let data: Data
        let parts: [PartialSegment]
    }

    private struct PlaylistWaiter {
        let targetMSN: Int
        let targetPart: Int?
        let completion: (String?) -> Void
        var timeoutItem: DispatchWorkItem?
    }

    private struct PartWaiter {
        let targetMSN: Int
        let targetPart: Int
        let completion: (Data?) -> Void
        var timeoutItem: DispatchWorkItem?
    }

    enum PlaylistMode: Sendable {
        case llhls
        case minimalShortIDR
        case minimalAbsoluteURIs
    }

    private let lock = NSLock()
    private let waiterQueue = DispatchQueue(label: "com.collacast.waiters", qos: .userInitiated)

    private var initSegment: Data?
    private var segments: [Segment] = []
    private var pendingParts: [PartialSegment] = []
    private let maxSegments = 12
    private let partsToRetainHistory = 3
    private var nextSequence = 1
    private var maxPartDurationSeen = 0.25
    var playlistMode: PlaylistMode
    private var baseURLPrefix: String?

    private var playlistWaiters: [UUID: PlaylistWaiter] = [:]
    private var partWaiters: [UUID: PartWaiter] = [:]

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

    init(port: UInt16 = CropConfiguration.defaultPort, playlistMode: PlaylistMode = .minimalShortIDR) {
        self.activePort = port
        self.playlistMode = playlistMode
    }

    func setStreaming(_ streaming: Bool) {
        lock.lock()
        isStreaming = streaming
        if !streaming {
            initSegment = nil
            segments.removeAll(keepingCapacity: false)
            pendingParts.removeAll(keepingCapacity: false)
            nextSequence = 1
            partsGeneratedCount = 0
            lastSegmentDuration = 0.0
            maxPartDurationSeen = 0.25
        }
        let pWaiters = playlistWaiters
        let chunkWaiters = partWaiters
        if !streaming {
            playlistWaiters.removeAll()
            partWaiters.removeAll()
        }
        lock.unlock()

        if !streaming {
            for (_, w) in pWaiters {
                w.timeoutItem?.cancel()
                w.completion(nil)
            }
            for (_, w) in chunkWaiters {
                w.timeoutItem?.cancel()
                w.completion(nil)
            }
        }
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

    func setBaseURLPrefix(_ prefix: String?) {
        lock.lock()
        baseURLPrefix = prefix
        lock.unlock()
    }

    /// Appends one `0.20s` independent IDR fMP4 fragment (`moof+mdat`).
    /// When `enableLLHLSParts` is true, immediately exposes it as `#EXT-X-PART` and merges every
    /// `partsPerFullSegment` parts into a full `.m4s`; otherwise publishes it immediately as a direct segment.
    func appendPartChunk(_ data: Data, duration: Double) {
        lock.lock()
        guard isStreaming else {
            lock.unlock()
            return
        }

        let safeDuration = max(0.05, duration)
        maxPartDurationSeen = max(maxPartDurationSeen, safeDuration)
        partsGeneratedCount += 1
        lastSegmentDuration = safeDuration

        let msn = nextSequence
        let partIndex: Int
        if playlistMode == .llhls {
            partIndex = pendingParts.count
            let part = PartialSegment(index: partIndex, duration: safeDuration, data: data)
            pendingParts.append(part)

            if pendingParts.count >= CropConfiguration.partsPerFullSegment {
                let totalDuration = pendingParts.reduce(0.0) { $0 + $1.duration }
                let totalBytes = pendingParts.reduce(0) { $0 + $1.data.count }
                var combined = Data(capacity: totalBytes)
                for p in pendingParts {
                    combined.append(p.data)
                }
                let finishedSeg = Segment(
                    index: msn,
                    duration: totalDuration,
                    data: combined,
                    parts: pendingParts
                )
                segments.append(finishedSeg)
                pendingParts.removeAll(keepingCapacity: true)
                nextSequence += 1
            }
        } else {
            partIndex = 0
            let finishedSeg = Segment(index: msn, duration: safeDuration, data: data, parts: [])
            segments.append(finishedSeg)
            nextSequence += 1
        }

        if segments.count > maxSegments {
            segments.removeFirst(segments.count - maxSegments)
        }
        // Strip part slices from older segments beyond `partsToRetainHistory` to keep memory minimal.
        if segments.count > partsToRetainHistory {
            let cutoff = segments.count - partsToRetainHistory
            for i in 0..<cutoff where !segments[i].parts.isEmpty {
                let s = segments[i]
                segments[i] = Segment(index: s.index, duration: s.duration, data: s.data, parts: [])
            }
        }

        let playlistNow = buildPlaylistLocked()

        var readyPlaylistWaiters: [(PlaylistWaiter, String?)] = []
        if let playlistNow {
            var remaining: [UUID: PlaylistWaiter] = [:]
            for (id, w) in playlistWaiters {
                if isPlaylistTargetSatisfiedLocked(targetMSN: w.targetMSN, targetPart: w.targetPart) {
                    readyPlaylistWaiters.append((w, playlistNow))
                } else {
                    remaining[id] = w
                }
            }
            playlistWaiters = remaining
        }

        var readyPartWaiters: [(PartWaiter, Data)] = []
        var remainingPartWaiters: [UUID: PartWaiter] = [:]
        for (id, w) in partWaiters {
            if w.targetMSN == msn && w.targetPart == partIndex {
                readyPartWaiters.append((w, data))
            } else if w.targetMSN < nextSequence && (w.targetMSN != msn || w.targetPart < partIndex) {
                if let existing = getPartLocked(segmentIndex: w.targetMSN, partIndex: w.targetPart) {
                    readyPartWaiters.append((w, existing))
                }
            } else {
                remainingPartWaiters[id] = w
            }
        }
        partWaiters = remainingPartWaiters
        lock.unlock()

        for (w, payload) in readyPartWaiters {
            w.timeoutItem?.cancel()
            w.completion(payload)
        }
        for (w, pl) in readyPlaylistWaiters {
            w.timeoutItem?.cancel()
            w.completion(pl)
        }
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

    func getPart(segmentIndex: Int, partIndex: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return getPartLocked(segmentIndex: segmentIndex, partIndex: partIndex)
    }

    func buildPlaylist() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return buildPlaylistLocked()
    }

    /// Supports RFC 8216bis `_HLS_msn` and `_HLS_part` blocking playlist reloads.
    func waitForPlaylist(msn: Int?, part: Int?, timeoutSeconds: Double = 1.8, completion: @escaping (String?) -> Void) {
        lock.lock()
        if !isStreaming {
            lock.unlock()
            completion(nil)
            return
        }
        if let msn {
            if isPlaylistTargetSatisfiedLocked(targetMSN: msn, targetPart: part),
               let current = buildPlaylistLocked() {
                lock.unlock()
                completion(current)
                return
            }
            // Reject wildly stale or far-future blocking targets immediately with current playlist.
            if msn > nextSequence + 2 {
                let current = buildPlaylistLocked()
                lock.unlock()
                completion(current)
                return
            }

            let id = UUID()
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let popped = self.playlistWaiters.removeValue(forKey: id)
                let fallback = self.buildPlaylistLocked()
                self.lock.unlock()
                popped?.completion(fallback)
            }
            let waiter = PlaylistWaiter(targetMSN: msn, targetPart: part, completion: completion, timeoutItem: timeoutItem)
            playlistWaiters[id] = waiter
            lock.unlock()
            waiterQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)
            return
        }

        let current = buildPlaylistLocked()
        lock.unlock()
        completion(current)
    }

    /// Supports `#EXT-X-PRELOAD-HINT` early GET blocking until the active upcoming part lands.
    func waitForPart(segmentIndex: Int, partIndex: Int, timeoutSeconds: Double = 1.8, completion: @escaping (Data?) -> Void) {
        lock.lock()
        if let existing = getPartLocked(segmentIndex: segmentIndex, partIndex: partIndex) {
            lock.unlock()
            completion(existing)
            return
        }

        let isPreloadHint = isStreaming
            && segmentIndex == nextSequence
            && partIndex >= pendingParts.count
            && partIndex < CropConfiguration.partsPerFullSegment

        guard isPreloadHint else {
            lock.unlock()
            completion(nil)
            return
        }

        let id = UUID()
        let timeoutItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let popped = self.partWaiters.removeValue(forKey: id)
            let data = self.getPartLocked(segmentIndex: segmentIndex, partIndex: partIndex)
            self.lock.unlock()
            popped?.completion(data)
        }
        partWaiters[id] = PartWaiter(targetMSN: segmentIndex, targetPart: partIndex, completion: completion, timeoutItem: timeoutItem)
        lock.unlock()
        waiterQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)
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

    // MARK: - Private Locked Helpers

    private func getPartLocked(segmentIndex: Int, partIndex: Int) -> Data? {
        if segmentIndex == nextSequence {
            return pendingParts.first(where: { $0.index == partIndex })?.data
        }
        return segments
            .first(where: { $0.index == segmentIndex })?
            .parts
            .first(where: { $0.index == partIndex })?
            .data
    }

    private func isPlaylistTargetSatisfiedLocked(targetMSN: Int, targetPart: Int?) -> Bool {
        guard initSegment != nil, !segments.isEmpty else {
            return false
        }
        if nextSequence > targetMSN {
            return true
        }
        if nextSequence == targetMSN {
            if let targetPart {
                return pendingParts.count > targetPart
            }
            return false
        }
        return false
    }

    private func buildPlaylistLocked() -> String? {
        guard initSegment != nil, let first = segments.first else {
            return nil
        }

        let prefix = (playlistMode == .minimalAbsoluteURIs ? (baseURLPrefix ?? "") : "")

        if playlistMode != .llhls {
            let maxSegDur = max(1, Int(ceil(segments.map(\.duration).max() ?? 1.0)))
            var lines: [String] = [
                "#EXTM3U",
                "#EXT-X-VERSION:7",
                "#EXT-X-TARGETDURATION:\(maxSegDur)",
                "#EXT-X-INDEPENDENT-SEGMENTS",
                "#EXT-X-MEDIA-SEQUENCE:\(first.index)",
                "#EXT-X-MAP:URI=\"\(prefix)init.mp4\""
            ]
            for seg in segments {
                lines.append(String(format: "#EXTINF:%.6f,", seg.duration))
                lines.append("\(prefix)seg_\(seg.index).m4s")
            }
            return lines.joined(separator: "\n") + "\n"
        }

        let maxSegDur = max(1, Int(ceil(segments.map(\.duration).max() ?? 1.0)))
        let basePartTarget = max(0.30, ceil((maxPartDurationSeen * 1.15) * 100.0) / 100.0)
        let partHoldBack = max(basePartTarget * 2.2, 0.70)
        // RFC 8216bis §4.4.3.8: HOLD-BACK MUST be at least 3 * EXT-X-TARGETDURATION.
        let holdBack = Double(maxSegDur) * 3.0

        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(maxSegDur)",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            String(format: "#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES,HOLD-BACK=%.3f,PART-HOLD-BACK=%.3f", holdBack, partHoldBack),
            String(format: "#EXT-X-PART-INF:PART-TARGET=%.6f", basePartTarget),
            "#EXT-X-MEDIA-SEQUENCE:\(first.index)",
            "#EXT-X-MAP:URI=\"init.mp4\""
        ]

        for seg in segments {
            for part in seg.parts {
                lines.append(String(format: "#EXT-X-PART:DURATION=%.6f,URI=\"part_%d_%d.m4s\",INDEPENDENT=YES", part.duration, seg.index, part.index))
            }
            lines.append(String(format: "#EXTINF:%.6f,", seg.duration))
            lines.append("seg_\(seg.index).m4s")
        }

        for part in pendingParts {
            lines.append(String(format: "#EXT-X-PART:DURATION=%.6f,URI=\"part_%d_%d.m4s\",INDEPENDENT=YES", part.duration, nextSequence, part.index))
        }

        let hintMsn = nextSequence
        let hintPart = pendingParts.count
        lines.append("#EXT-X-PRELOAD-HINT:TYPE=PART,URI=\"part_\(hintMsn)_\(hintPart).m4s\"")

        return lines.joined(separator: "\n") + "\n"
    }
}
