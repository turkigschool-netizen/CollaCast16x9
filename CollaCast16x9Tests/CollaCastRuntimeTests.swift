import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
import ReplayKit
import Network

private final class RequestLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    func joined() -> String {
        lock.lock()
        let out = entries.joined(separator: " | ")
        lock.unlock()
        return out
    }
}

final class CollaCastRuntimeTests: XCTestCase {

    func testCropGeometry16x9Invariants() {
        let screens: [(String, CGSize)] = [
            ("iPad 10.9/11 Landscape", CGSize(width: 2360, height: 1640)),
            ("iPad Pro 13 Landscape", CGSize(width: 2752, height: 2064)),
            ("iPad Pro 11 Portrait", CGSize(width: 1668, height: 2420)),
            ("iPad Mini Landscape", CGSize(width: 2266, height: 1488))
        ]

        for (label, size) in screens {
            for widthFrac in [1.0, 0.85, 0.5, 0.25] {
                for yNorm in [0.0, 0.16, 0.5, 1.0] {
                    let cfg = CropConfiguration(
                        normalizedX: 0.0,
                        normalizedY: yNorm,
                        normalizedWidth: widthFrac,
                        resolutionPreset: .p1080,
                        targetFPS: 60,
                        bitrateBps: 8_500_000,
                        segmentDurationSeconds: 0.20
                    )
                    let topLeft = cfg.exact16x9RectTopLeft(forDisplaySize: size)
                    let ciRect = cfg.exact16x9RectCoreImage(forDisplaySize: size)

                    XCTAssertEqual(Int(topLeft.width) % 2, 0, "\(label): even width required")
                    XCTAssertEqual(Int(topLeft.height) % 2, 0, "\(label): even height required")
                    XCTAssertGreaterThanOrEqual(topLeft.minX, 0)
                    XCTAssertGreaterThanOrEqual(topLeft.minY, 0)
                    XCTAssertLessThanOrEqual(topLeft.maxX, size.width + 0.01)
                    XCTAssertLessThanOrEqual(topLeft.maxY, size.height + 0.01)

                    let ratio = topLeft.width / topLeft.height
                    XCTAssertEqual(ratio, 16.0 / 9.0, accuracy: 0.015, "\(label): aspect ratio mismatch")
                    XCTAssertEqual(ciRect.width, topLeft.width, accuracy: 0.01)
                    XCTAssertEqual(ciRect.height, topLeft.height, accuracy: 0.01)
                    XCTAssertEqual(ciRect.minY, size.height - topLeft.maxY, accuracy: 0.01)
                }
            }
        }
    }

    func testPixelCropPipelineUprightAndOrientations() throws {
        let pipeline = PixelCropPipeline()
        var cfg = CropConfiguration.default
        cfg.normalizedY = 0.0 // Full top band: top half of screen is bright, bottom half dark.

        // 1. Upright .up (2360x1640): row 0..820 = bright (235), row 820..1640 = dark (20).
        // Cropped 16:9 top band height is 1326px => top ~62% of output is bright, bottom ~38% is dark.
        let upSample = try makeSplitPatternSample(width: 2360, height: 1640, topVal: 235, bottomVal: 20, orientation: .up)
        let upOut = try XCTUnwrap(pipeline.process(sampleBuffer: upSample, config: cfg))
        XCTAssertEqual(CVPixelBufferGetWidth(upOut.pixelBuffer), 1920)
        XCTAssertEqual(CVPixelBufferGetHeight(upOut.pixelBuffer), 1080)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(upOut.pixelBuffer), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        let (topY, bottomY) = sampleTopAndBottomLuma(pixelBuffer: upOut.pixelBuffer)
        XCTAssertGreaterThan(topY, 180, "Output row near top must be bright (got \(topY)), not upside down!")
        XCTAssertLessThan(bottomY, 60, "Output row near bottom must be dark (got \(bottomY)), not upside down!")

        // 2. .down (180deg rotated buffer where visual top sits at raw bottom): CIImage.oriented(.down) must restore bright on top!
        let downSample = try makeSplitPatternSample(width: 2360, height: 1640, topVal: 20, bottomVal: 235, orientation: .down)
        let downOut = try XCTUnwrap(pipeline.process(sampleBuffer: downSample, config: cfg))
        let (dTopY, dBottomY) = sampleTopAndBottomLuma(pixelBuffer: downOut.pixelBuffer)
        XCTAssertGreaterThan(dTopY, 180, ".down orientation must place rotated visual top at row top (got \(dTopY))")
        XCTAssertLessThan(dBottomY, 60, ".down orientation must place rotated visual bottom at row bottom (got \(dBottomY))")

        // 3. .rotate180 manual override on an unrotated sample flips top<->bottom cleanly
        var rotCfg = cfg
        rotCfg.orientationMode = .rotate180
        let rotOut = try XCTUnwrap(pipeline.process(sampleBuffer: upSample, config: rotCfg))
        let (rTopY, rBottomY) = sampleTopAndBottomLuma(pixelBuffer: rotOut.pixelBuffer)
        XCTAssertLessThan(rTopY, 60, "rotate180 override should flip top->bottom")
        XCTAssertGreaterThan(rBottomY, 180, "rotate180 override should flip bottom->top")
    }

    func testLLHLSPlaylistBlockingReloadAndRangeRequests() async throws {
        let store = HLSMemoryStore(port: 0)
        let server = LocalHTTPServer(port: 0, store: store)
        try server.start(waitUntilReady: 3.0)
        defer { server.stop() }

        let port = server.actualPort
        XCTAssertGreaterThan(port, 0)

        store.setStreaming(true)
        store.setInitSegment(Data("ftypTESTmoov".utf8))

        // Until first parent segment completes (4 parts), /live.m3u8 returns 503
        store.appendPartChunk(Data("PART_1".utf8), duration: 0.20)
        store.appendPartChunk(Data("PART_2".utf8), duration: 0.20)
        store.appendPartChunk(Data("PART_3".utf8), duration: 0.20)
        let (_, earlyResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/live.m3u8")!)
        XCTAssertEqual((earlyResp as? HTTPURLResponse)?.statusCode, 503)

        // 4th part completes seg_1.m4s
        store.appendPartChunk(Data("PART_4_LONGDATA".utf8), duration: 0.20)
        store.appendPartChunk(Data("PART_5".utf8), duration: 0.20)

        let (plData, plResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/live.m3u8")!)
        let httpPl = try XCTUnwrap(plResp as? HTTPURLResponse)
        XCTAssertEqual(httpPl.statusCode, 200)
        let plText = String(decoding: plData, as: UTF8.self)
        XCTAssertTrue(plText.contains("#EXT-X-VERSION:7"))
        XCTAssertTrue(plText.contains("#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES"))
        XCTAssertTrue(plText.contains("#EXT-X-PART-INF:PART-TARGET="))
        XCTAssertTrue(plText.contains("#EXT-X-START:TIME-OFFSET=-"))
        XCTAssertTrue(plText.contains("#EXT-X-PART:DURATION="))
        XCTAssertTrue(plText.contains("#EXT-X-PRELOAD-HINT:TYPE=PART,URI=\"part_6.m4s\""))
        XCTAssertTrue(plText.contains("seg_1.m4s"))

        // Byte-Range 206 Partial Content on parent segment
        var rangeReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/seg_1.m4s")!)
        rangeReq.setValue("bytes=0-5", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await URLSession.shared.data(for: rangeReq)
        XCTAssertEqual((rangeResp as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(String(decoding: rangeData, as: UTF8.self), "PART_1")

        // Blocking reload test: request msn=2 part=1 while only part=0 exists, then publish part_6 asynchronously
        let blockingTask = Task { () -> (String, Int) in
            let url = URL(string: "http://127.0.0.1:\(port)/live.m3u8?_HLS_msn=2&_HLS_part=1")!
            let (d, r) = try await URLSession.shared.data(from: url)
            return (String(decoding: d, as: UTF8.self), (r as? HTTPURLResponse)?.statusCode ?? 0)
        }
        try await Task.sleep(nanoseconds: 120_000_000)
        store.appendPartChunk(Data("PART_6_LIVE".utf8), duration: 0.20)
        let (blockedBody, blockedCode) = try await blockingTask.value
        XCTAssertEqual(blockedCode, 200)
        XCTAssertTrue(blockedBody.contains("part_6.m4s"))

        // /config + /status roundtrip
        var updatedCfg = CropConfiguration.default
        updatedCfg.resolutionPreset = .p720
        var cfgReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/config")!)
        cfgReq.httpMethod = "POST"
        cfgReq.httpBody = try JSONEncoder().encode(updatedCfg)
        cfgReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, cfgResp) = try await URLSession.shared.data(for: cfgReq)
        XCTAssertEqual((cfgResp as? HTTPURLResponse)?.statusCode, 200)

        let (statusData, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/status")!)
        let snap = try JSONDecoder().decode(StreamStatusSnapshot.self, from: statusData)
        XCTAssertEqual(snap.partsGenerated, 6)
        XCTAssertEqual(snap.outputWidth, 1280)
    }

    func testLiveDirectH264StreamEncoderLatency() async throws {
        let server = LiveH264StreamEncoder(port: 0)
        try server.start(waitUntilReady: 2.0)
        defer { server.stop() }

        let port = server.actualPort
        XCTAssertGreaterThan(port, 0)

        let pipeline = PixelCropPipeline()
        let sample = try makeSplitPatternSample(width: 2360, height: 1640, topVal: 220, bottomVal: 30, orientation: .up)
        let cfg = CropConfiguration.default
        let cropped = try XCTUnwrap(pipeline.process(sampleBuffer: sample, config: cfg))

        // Connect lightweight TCP consumer and await first encoded AVCC packet
        let queue = DispatchQueue(label: "test.directclient")
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let gotPacket = expectation(description: "Received live H.264 AVCC keyframe packet")

        var rx = Data()
        var receivedPacket: DirectFrameWireFormat.Packet?

        @Sendable func recvNext() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { data, _, isComplete, error in
                if let data {
                    rx.append(data)
                    if let pkt = DirectFrameWireFormat.tryPopPacket(from: &rx), receivedPacket == nil {
                        receivedPacket = pkt
                        gotPacket.fulfill()
                        return
                    }
                }
                if !isComplete && error == nil && receivedPacket == nil {
                    recvNext()
                }
            }
        }

        conn.stateUpdateHandler = { state in
            if case .ready = state {
                recvNext()
            }
        }
        conn.start(queue: queue)

        try await Task.sleep(nanoseconds: 150_000_000)
        let sendNanos = DispatchTime.now().uptimeNanoseconds
        server.encode(pixelBuffer: cropped.pixelBuffer, captureHostNanos: sendNanos, config: cfg)

        await fulfillment(of: [gotPacket], timeout: 4.0)
        conn.cancel()

        let pkt = try XCTUnwrap(receivedPacket)
        XCTAssertTrue(pkt.isKeyframe)
        XCTAssertEqual(Int(pkt.width), 1920)
        XCTAssertEqual(Int(pkt.height), 1080)
        XCTAssertNotNil(pkt.sps)
        XCTAssertNotNil(pkt.pps)
        XCTAssertGreaterThan(pkt.avccPayload.count, 100)
        let encodeMs = Double(pkt.encodeDoneNanos - pkt.captureHostNanos) / 1_000_000.0
        XCTAssertLessThan(encodeMs, 500.0, "Direct H.264 hardware/realtime encode latency unexpectedly high: \(encodeMs)ms")
    }

    func testLiveEncoderToLocalHTTPToAVPlayerEndToEnd() async throws {
        var cfg = CropConfiguration.default
        cfg.resolutionPreset = .p720
        cfg.segmentDurationSeconds = 0.20

        let store = HLSMemoryStore(port: 0)
        store.updateConfig(cfg)
        store.setStreaming(true)

        let recorder = RequestLogRecorder()
        let server = LocalHTTPServer(port: 0, store: store)
        server.requestLogger = { entry in
            recorder.append(entry)
        }
        try server.start(waitUntilReady: 3.0)
        defer { server.stop() }

        let encoder = HLSSegmentEncoder(store: store)
        encoder.start()

        let pipeline = PixelCropPipeline()
        let prebuiltCropped: [CVPixelBuffer] = try [60, 140, 210].map { shade in
            let sample = try makeSplitPatternSample(width: 1920, height: 1440, topVal: UInt8(shade), bottomVal: UInt8(shade / 2), orientation: .up)
            return try XCTUnwrap(pipeline.process(sampleBuffer: sample, config: cfg)).pixelBuffer
        }

        let feedTask = Task {
            for i in 0..<260 {
                if Task.isCancelled { break }
                encoder.updateLatestPixelBuffer(prebuiltCropped[i % prebuiltCropped.count])
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }

        let readyDeadline = Date().addingTimeInterval(8.0)
        var initialPlaylist: String?
        while Date() < readyDeadline {
            if let pl = store.buildPlaylist(), store.snapshot().segmentsGenerated >= 1 {
                initialPlaylist = pl
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        let initData = try XCTUnwrap(store.getInitSegment(), "Missing init.mp4")
        XCTAssertTrue(containsBox(initData, fourCC: "ftyp"), "init.mp4 missing ftyp")
        XCTAssertTrue(containsBox(initData, fourCC: "moov"), "init.mp4 missing moov")

        let seg1 = try XCTUnwrap(store.getSegment(index: 1), "Missing seg_1.m4s")
        XCTAssertTrue(containsBox(seg1, fourCC: "moof"), "seg_1.m4s missing moof")
        XCTAssertTrue(containsBox(seg1, fourCC: "mdat"), "seg_1.m4s missing mdat")

        let url = URL(string: "http://127.0.0.1:\(server.actualPort)/live.m3u8")!
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 0.45
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.isMuted = true
        player.playImmediately(atRate: 1.0)

        var becamePlaying = false
        let playDeadline = Date().addingTimeInterval(14.0)
        while Date() < playDeadline {
            if item.status == .failed {
                break
            }
            if item.status == .readyToPlay && (player.currentTime().seconds > 0.05 || player.timeControlStatus == .playing) {
                becamePlaying = true
                break
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }

        var diagnosticSummary = ""
        if !becamePlaying {
            let reqSummary = recorder.joined()
            let errorEvents = (item.errorLog()?.events ?? []).map { ev in
                "code=\(ev.errorStatusCode) domain=\(ev.errorDomain) uri=\(ev.uri ?? "-") comment=\(ev.errorComment ?? "-")"
            }.joined(separator: " ; ")
            diagnosticSummary = "status=\(item.status.rawValue) rate=\(player.rate) t=\(player.currentTime().seconds) ctrl=\(player.timeControlStatus.rawValue) errorLog=[\(errorEvents)] reqs=[\(reqSummary)] playlist=[\(initialPlaylist ?? "nil")]"
        }

        feedTask.cancel()
        _ = await feedTask.result
        player.pause()
        player.replaceCurrentItem(with: nil)
        await encoder.stopAsync()

        XCTAssertNil(item.error, "AVPlayerItem error: \(String(describing: item.error)) | \(diagnosticSummary)")
        XCTAssertTrue(becamePlaying, "AVPlayer did not advance playback | \(diagnosticSummary)")
    }

    // MARK: - Helpers

    private func makeSplitPatternSample(
        width: Int,
        height: Int,
        topVal: UInt8,
        bottomVal: UInt8,
        orientation: CGImagePropertyOrientation
    ) throws -> CMSampleBuffer {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let pixelBuffer = pb else {
            throw NSError(domain: "CollaCastTest", code: Int(status))
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let halfH = height / 2
            memset(base, Int32(topVal), bytesPerRow * halfH)
            memset(base.advanced(by: bytesPerRow * halfH), Int32(bottomVal), bytesPerRow * (height - halfH))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var formatDesc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard let desc = formatDesc else {
            throw NSError(domain: "CollaCastTest", code: -2)
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        guard let readySample = sample else {
            throw NSError(domain: "CollaCastTest", code: -3)
        }
        CMSetAttachment(
            readySample,
            key: RPVideoSampleOrientationKey as CFString,
            value: NSNumber(value: orientation.rawValue),
            attachmentMode: kCMAttachmentMode_ShouldPropagate
        )
        return readySample
    }

    private func sampleTopAndBottomLuma(pixelBuffer: CVPixelBuffer) -> (Int, Int) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else {
            return (-1, -1)
        }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let midX = width / 2
        let topRowPtr = base.assumingMemoryBound(to: UInt8.self).advanced(by: 16 * stride + midX)
        let botRowPtr = base.assumingMemoryBound(to: UInt8.self).advanced(by: (height - 16) * stride + midX)
        return (Int(topRowPtr.pointee), Int(botRowPtr.pointee))
    }

    private func containsBox(_ data: Data, fourCC: String) -> Bool {
        data.range(of: Data(fourCC.utf8)) != nil
    }
}
