import Foundation

/// Thread-safe in-memory LL-HLS ring buffer holding fMP4 init box (`ftyp+moov`), sub-second
/// independent IDR partial segments (`#EXT-X-PART`), and combined parent segments (`seg_M.m4s`).
/// Keeps <= 4 full parent segments (~3.2s window, <3.5 MB RAM) to minimize TV jitter while staying
/// well inside ReplayKit's 50 MB extension cap.
final class HLSMemoryStore: @unchecked Sendable {
    struct Part {
        let globalIndex: Int
        let msn: Int
        let partIndexInSegment: Int
        let duration: Double
        let data: Data
    }

    struct FullSegment {
        let msn: Int
        let duration: Double
        let data: Data
        let parts: [Part]
        let hasDiscontinuityBefore: Bool
    }

    private struct PlaylistWaiter {
        let id: UUID
        let targetMsn: Int
        let targetPart: Int?
        let callback: @Sendable (String?) -> Void
    }

    private struct PartWaiter {
        let id: UUID
        let globalIndex: Int
        let callback: @Sendable (Data?) -> Void
    }

    private let lock = NSLock()
    private var initSegment: Data?
    private var fullSegments: [FullSegment] = []
    private var inProgressParts: [Part] = []
    private let maxFullSegments = 4
    private let maxPartRetentionSegments = 3

    private var nextFullMsn = 1
    private var nextPartGlobalIndex = 1
    private var pendingDiscontinuity = false

    private var config: CropConfiguration = .default
    private var framesProcessed = 0
    private var framesDropped = 0
    private var partsGeneratedCount = 0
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

    private var playlistWaiters: [PlaylistWaiter] = []
    private var partWaiters: [PartWaiter] = []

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
            fullSegments.removeAll(keepingCapacity: false)
            inProgressParts.removeAll(keepingCapacity: false)
            nextFullMsn = 1
            nextPartGlobalIndex = 1
            partsGeneratedCount = 0
            lastSegmentDuration = 0.0
            pendingDiscontinuity = false
            recentFrameTimestamps.removeAll(keepingCapacity: false)
            let pWaiters = playlistWaiters
            let cWaiters = partWaiters
            playlistWaiters.removeAll()
            partWaiters.removeAll()
            lock.unlock()
            for w in pWaiters { w.callback(nil) }
            for w in cWaiters { w.callback(nil) }
            return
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

    func markDiscontinuity() {
        lock.lock()
        pendingDiscontinuity = true
        lock.unlock()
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
        initSegment = data
        lock.unlock()
    }

    func appendPartChunk(_ data: Data, duration: Double) {
        var readyPlaylist: String?
        var resolvedPlaylistWaiters: [PlaylistWaiter] = []
        var resolvedPartWaiters: [(PartWaiter, Data)] = []

        lock.lock()
        guard isStreaming else {
            lock.unlock()
            return
        }

        let safeDuration = max(0.05, duration)
        let partIndexInSeg = inProgressParts.count
        let part = Part(
            globalIndex: nextPartGlobalIndex,
            msn: nextFullMsn,
            partIndexInSegment: partIndexInSeg,
            duration: safeDuration,
            data: data
        )
        nextPartGlobalIndex += 1
        partsGeneratedCount += 1
        lastSegmentDuration = safeDuration
        inProgressParts.append(part)

        if inProgressParts.count >= CropConfiguration.partsPerFullSegment {
            let combinedData = inProgressParts.reduce(into: Data()) { $0.append($1.data) }
            let combinedDur = inProgressParts.reduce(0.0) { $0 + $1.duration }
            let full = FullSegment(
                msn: nextFullMsn,
                duration: combinedDur,
                data: combinedData,
                parts: inProgressParts,
                hasDiscontinuityBefore: pendingDiscontinuity
            )
            pendingDiscontinuity = false
            fullSegments.append(full)
            inProgressParts.removeAll(keepingCapacity: true)
            nextFullMsn += 1

            if fullSegments.count > maxFullSegments {
                fullSegments.removeFirst(fullSegments.count - maxFullSegments)
            }
        }

        // Resolve matching part preload waiters
        var remainingPartWaiters: [PartWaiter] = []
        for waiter in partWaiters {
            if waiter.globalIndex == part.globalIndex {
                resolvedPartWaiters.append((waiter, part.data))
            } else if waiter.globalIndex < part.globalIndex, let found = findPartLocked(globalIndex: waiter.globalIndex) {
                resolvedPartWaiters.append((waiter, found))
            } else {
                remainingPartWaiters.append(waiter)
            }
        }
        partWaiters = remainingPartWaiters

        // Resolve matching blocking playlist waiters
        if let pl = buildPlaylistLocked() {
            readyPlaylist = pl
            var remainingPlWaiters: [PlaylistWaiter] = []
            for waiter in playlistWaiters {
                if isTargetSatisfiedLocked(targetMsn: waiter.targetMsn, targetPart: waiter.targetPart) {
                    resolvedPlaylistWaiters.append(waiter)
                } else {
                    remainingPlWaiters.append(waiter)
                }
            }
            playlistWaiters = remainingPlWaiters
        }
        lock.unlock()

        for (waiter, bytes) in resolvedPartWaiters {
            waiter.callback(bytes)
        }
        if let readyPlaylist {
            for waiter in resolvedPlaylistWaiters {
                waiter.callback(readyPlaylist)
            }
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
        return fullSegments.first(where: { $0.msn == index })?.data
    }

    func getPart(globalIndex: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return findPartLocked(globalIndex: globalIndex)
    }

    func buildPlaylist() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return buildPlaylistLocked()
    }

    func waitForPlaylist(
        targetMsn: Int,
        targetPart: Int?,
        timeoutSeconds: Double = 1.5,
        completion: @escaping @Sendable (String?) -> Void
    ) {
        lock.lock()
        if !isStreaming {
            lock.unlock()
            completion(nil)
            return
        }
        if let pl = buildPlaylistLocked(), isTargetSatisfiedLocked(targetMsn: targetMsn, targetPart: targetPart) {
            lock.unlock()
            completion(pl)
            return
        }

        let waiterId = UUID()
        playlistWaiters.append(PlaylistWaiter(id: waiterId, targetMsn: targetMsn, targetPart: targetPart, callback: completion))
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let idx = self.playlistWaiters.firstIndex { $0.id == waiterId }
            let waiter = idx.map { self.playlistWaiters.remove(at: $0) }
            let fallback = self.buildPlaylistLocked()
            self.lock.unlock()
            waiter?.callback(fallback)
        }
    }

    func waitForPart(
        globalIndex: Int,
        timeoutSeconds: Double = 1.5,
        completion: @escaping @Sendable (Data?) -> Void
    ) {
        lock.lock()
        if let existing = findPartLocked(globalIndex: globalIndex) {
            lock.unlock()
            completion(existing)
            return
        }
        if !isStreaming || globalIndex < max(1, nextPartGlobalIndex - 16) {
            lock.unlock()
            completion(nil)
            return
        }

        let waiterId = UUID()
        partWaiters.append(PartWaiter(id: waiterId, globalIndex: globalIndex, callback: completion))
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let idx = self.partWaiters.firstIndex { $0.id == waiterId }
            let waiter = idx.map { self.partWaiters.remove(at: $0) }
            let lateData = self.findPartLocked(globalIndex: globalIndex)
            self.lock.unlock()
            waiter?.callback(lateData)
        }
    }

    func snapshot() -> StreamStatusSnapshot {
        lock.lock()
        let snap = StreamStatusSnapshot(
            isStreaming: isStreaming,
            activePort: activePort,
            lanIPv4: NetworkInterfaceHelper.currentWiFiIPv4Address(),
            segmentsGenerated: max(0, nextFullMsn - 1),
            partsGenerated: partsGeneratedCount,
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

    // MARK: - Private Locked Helpers

    private func findPartLocked(globalIndex: Int) -> Data? {
        if let p = inProgressParts.first(where: { $0.globalIndex == globalIndex }) {
            return p.data
        }
        for seg in fullSegments {
            if let p = seg.parts.first(where: { $0.globalIndex == globalIndex }) {
                return p.data
            }
        }
        return nil
    }

    private func isTargetSatisfiedLocked(targetMsn: Int, targetPart: Int?) -> Bool {
        if nextFullMsn > targetMsn {
            return true
        }
        if nextFullMsn == targetMsn {
            let wantedPart = targetPart ?? 0
            return inProgressParts.contains { $0.partIndexInSegment >= wantedPart }
        }
        return false
    }

    private func buildPlaylistLocked() -> String? {
        guard initSegment != nil, fullSegments.count >= 1, let firstFull = fullSegments.first else {
            return nil
        }

        let partRetentionStartIdx = max(0, fullSegments.count - maxPartRetentionSegments)
        var maxPartDur = config.segmentDurationSeconds
        for idx in partRetentionStartIdx..<fullSegments.count {
            for p in fullSegments[idx].parts {
                maxPartDur = max(maxPartDur, p.duration)
            }
        }
        for p in inProgressParts {
            maxPartDur = max(maxPartDur, p.duration)
        }

        let partTarget = max(0.15, ceil(maxPartDur * 1000.0) / 1000.0 + 0.025)
        let partHoldBack = max(0.35, partTarget * 2.15)
        let maxFullDur = fullSegments.map(\.duration).max() ?? 1.0
        let targetDuration = max(1, Int(ceil(max(maxFullDur, partTarget))))

        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(targetDuration)",
            String(format: "#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES,PART-HOLD-BACK=%.3f", partHoldBack),
            String(format: "#EXT-X-PART-INF:PART-TARGET=%.6f", partTarget),
            String(format: "#EXT-X-START:TIME-OFFSET=-%.3f,PRECISE=YES", min(0.60, partHoldBack)),
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MEDIA-SEQUENCE:\(firstFull.msn)",
            "#EXT-X-MAP:URI=\"init.mp4\""
        ]

        for (idx, seg) in fullSegments.enumerated() {
            if seg.hasDiscontinuityBefore {
                lines.append("#EXT-X-DISCONTINUITY")
            }
            if idx >= partRetentionStartIdx {
                for p in seg.parts {
                    lines.append(String(format: "#EXT-X-PART:DURATION=%.6f,URI=\"part_%d.m4s\",INDEPENDENT=YES", p.duration, p.globalIndex))
                }
            }
            lines.append(String(format: "#EXTINF:%.6f,", seg.duration))
            lines.append("seg_\(seg.msn).m4s")
        }

        for p in inProgressParts {
            lines.append(String(format: "#EXT-X-PART:DURATION=%.6f,URI=\"part_%d.m4s\",INDEPENDENT=YES", p.duration, p.globalIndex))
        }

        lines.append("#EXT-X-PRELOAD-HINT:TYPE=PART,URI=\"part_\(nextPartGlobalIndex).m4s\"")
        return lines.joined(separator: "\n") + "\n"
    }
}
