import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
import ReplayKit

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
                for yNorm in [0.0, 0.032, 0.5, 1.0] {
                    let cfg = CropConfiguration(
                        normalizedX: 0.0,
                        normalizedY: yNorm,
                        normalizedWidth: widthFrac,
                        resolutionPreset: .p1080,
                        targetFPS: 30,
                        bitrateBps: 5_500_000,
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

    func testPixelCropPipelineProduces1080p420v() throws {
        let sample = try makeSyntheticVideoSample(width: 2360, height: 1640, fillByte: 210)
        let pipeline = PixelCropPipeline()
        let config = CropConfiguration.default

        let first = try XCTUnwrap(pipeline.process(sampleBuffer: sample, config: config))
        XCTAssertEqual(first.inputW, 2360)
        XCTAssertEqual(first.inputH, 1640)
        XCTAssertEqual(CVPixelBufferGetWidth(first.pixelBuffer), 1920)
        XCTAssertEqual(CVPixelBufferGetHeight(first.pixelBuffer), 1080)
        XCTAssertEqual(
            CVPixelBufferGetPixelFormatType(first.pixelBuffer),
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )

        let second = try XCTUnwrap(pipeline.process(sampleBuffer: sample, config: config))
        XCTAssertEqual(CVPixelBufferGetWidth(second.pixelBuffer), 1920)
        XCTAssertEqual(CVPixelBufferGetHeight(second.pixelBuffer), 1080)
    }

    func testLLHLSStoreHTTPBlockingReloadAndPreloadHint() async throws {
        let store = HLSMemoryStore(port: 0)
        let server = LocalHTTPServer(port: 0, store: store)
        try server.start(waitUntilReady: 3.0)
        defer { server.stop() }

        let port = server.actualPort
        XCTAssertGreaterThan(port, 0)

        store.setStreaming(true)
        store.setInitSegment(Data("ftypTESTmoov".utf8))

        // Before 1 complete parent segment (3 parts), /live.m3u8 should return 503.
        let (_, earlyResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/live.m3u8")!)
        XCTAssertEqual((earlyResp as? HTTPURLResponse)?.statusCode, 503)

        // Append 3 parts to complete seg_1, plus 1 pending part (part_2_0).
        store.appendPartChunk(Data("PART_1_0".utf8), duration: 0.20)
        store.appendPartChunk(Data("PART_1_1".utf8), duration: 0.20)
        store.appendPartChunk(Data("PART_1_2".utf8), duration: 0.20)
        store.appendPartChunk(Data("PART_2_0".utf8), duration: 0.20)

        let (plData, plResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/live.m3u8")!)
        XCTAssertEqual((plResp as? HTTPURLResponse)?.statusCode, 200)
        let plText = String(decoding: plData, as: UTF8.self)
        XCTAssertTrue(plText.contains("#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES"))
        XCTAssertTrue(plText.contains("PART-HOLD-BACK="))
        XCTAssertTrue(plText.contains("#EXT-X-PART-INF:PART-TARGET="))
        XCTAssertTrue(plText.contains("#EXT-X-PART:DURATION="))
        XCTAssertTrue(plText.contains("#EXT-X-PRELOAD-HINT:TYPE=PART,URI=\"part_2_1.m4s\""))

        // Verify concatenated full segment + Byte-Range 206 Partial Content.
        var rangeReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/seg_1.m4s")!)
        rangeReq.setValue("bytes=0-7", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await URLSession.shared.data(for: rangeReq)
        XCTAssertEqual((rangeResp as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(String(decoding: rangeData, as: UTF8.self), "PART_1_0")

        // Verify RFC 8216bis blocking playlist reload for _HLS_msn=2&_HLS_part=1 AND PRELOAD-HINT blocking GET.
        let blockingPlaylistTask = Task { () -> String in
            let url = URL(string: "http://127.0.0.1:\(port)/live.m3u8?_HLS_msn=2&_HLS_part=1")!
            let (d, r) = try await URLSession.shared.data(from: url)
            XCTAssertEqual((r as? HTTPURLResponse)?.statusCode, 200)
            return String(decoding: d, as: UTF8.self)
        }
        let preloadPartTask = Task { () -> Data in
            let url = URL(string: "http://127.0.0.1:\(port)/part_2_1.m4s")!
            let (d, r) = try await URLSession.shared.data(from: url)
            XCTAssertEqual((r as? HTTPURLResponse)?.statusCode, 200)
            return d
        }

        try await Task.sleep(nanoseconds: 100_000_000)
        store.appendPartChunk(Data("PART_2_1_LIVE".utf8), duration: 0.20)

        let unblockedPlaylist = try await blockingPlaylistTask.value
        let preloadedPartData = try await preloadPartTask.value
        XCTAssertTrue(unblockedPlaylist.contains("part_2_1.m4s"))
        XCTAssertEqual(String(decoding: preloadedPartData, as: UTF8.self), "PART_2_1_LIVE")

        // Verify /config POST + /status GET reflect live updates.
        var updatedCfg = CropConfiguration.default
        updatedCfg.resolutionPreset = .p720
        var cfgReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/config")!)
        cfgReq.httpMethod = "POST"
        cfgReq.httpBody = try JSONEncoder().encode(updatedCfg)
        cfgReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, cfgResp) = try await URLSession.shared.data(for: cfgReq)
        XCTAssertEqual((cfgResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(store.currentConfig().resolutionPreset, .p720)

        let (statusData, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/status")!)
        let snap = try JSONDecoder().decode(StreamStatusSnapshot.self, from: statusData)
        XCTAssertEqual(snap.segmentsGenerated, 1)
        XCTAssertEqual(snap.partsGenerated, 5)
        XCTAssertEqual(snap.outputWidth, 1280)
    }

    func testLiveEncoderToLocalHTTPToAVPlayerEndToEnd() async throws {
        var cfg = CropConfiguration.default
        cfg.resolutionPreset = .p720

        let store = HLSMemoryStore(port: 0)
        store.updateConfig(cfg)
        store.setStreaming(true)

        let server = LocalHTTPServer(port: 0, store: store)
        try server.start(waitUntilReady: 3.0)
        defer { server.stop() }

        let encoder = HLSSegmentEncoder(store: store)
        encoder.start()
        defer {
            let stopSem = DispatchSemaphore(value: 0)
            encoder.stop { stopSem.signal() }
            _ = stopSem.wait(timeout: .now() + 2.0)
        }

        let pipeline = PixelCropPipeline()
        let sampleA = try makeSyntheticVideoSample(width: 1920, height: 1440, fillByte: 180)
        let cropped = try XCTUnwrap(pipeline.process(sampleBuffer: sampleA, config: cfg))

        // Pump synthetic frames so AVAssetWriter generates init.mp4 and real fMP4 chunks.
        let feedTask = Task {
            for i in 0..<45 {
                let sample = try self.makeSyntheticVideoSample(width: 1920, height: 1440, fillByte: UInt8(80 + (i % 120)))
                if let out = pipeline.process(sampleBuffer: sample, config: cfg) {
                    encoder.updateLatestPixelBuffer(out.pixelBuffer)
                } else {
                    encoder.updateLatestPixelBuffer(cropped.pixelBuffer)
                }
                try await Task.sleep(nanoseconds: 45_000_000)
            }
        }

        // Wait up to 6s for real fMP4 init.mp4 + first parent segment.
        var readySnapshot: StreamStatusSnapshot?
        let deadline = Date().addingTimeInterval(6.0)
        while Date() < deadline {
            let snap = store.snapshot()
            if store.buildPlaylist() != nil, snap.segmentsGenerated >= 1 {
                readySnapshot = snap
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        let snap = try XCTUnwrap(readySnapshot, "Encoder should emit LL-HLS playlist and at least 1 full segment")
        XCTAssertGreaterThanOrEqual(snap.partsGenerated, 3)

        let initData = try XCTUnwrap(store.getInitSegment())
        XCTAssertTrue(containsBox(initData, fourCC: "ftyp"), "init.mp4 must contain ftyp box")
        XCTAssertTrue(containsBox(initData, fourCC: "moov"), "init.mp4 must contain moov box")

        let seg1 = try XCTUnwrap(store.getSegment(index: 1))
        XCTAssertTrue(containsBox(seg1, fourCC: "moof"), "seg_1.m4s must contain moof box")
        XCTAssertTrue(containsBox(seg1, fourCC: "mdat"), "seg_1.m4s must contain mdat box")

        // Verify real AVPlayer consumes our localhost LL-HLS stream cleanly.
        let url = URL(string: "http://127.0.0.1:\(server.actualPort)/live.m3u8")!
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 0.40
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.isMuted = true
        player.play()

        var becameReady = false
        let playDeadline = Date().addingTimeInterval(6.0)
        while Date() < playDeadline {
            if item.status == .failed {
                XCTFail("AVPlayerItem failed: \(String(describing: item.error))")
                break
            }
            if item.status == .readyToPlay && player.currentTime().seconds > 0.05 {
                becameReady = true
                break
            }
            try await Task.sleep(nanoseconds: 120_000_000)
        }

        _ = try? await feedTask.value
        player.pause()
        XCTAssertTrue(becameReady, "AVPlayer should become readyToPlay and advance playback on live LL-HLS stream (status=\(item.status.rawValue), error=\(String(describing: item.error)))")
    }

    // MARK: - Helpers

    private func makeSyntheticVideoSample(width: Int, height: Int, fillByte: UInt8) throws -> CMSampleBuffer {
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
            memset(base, Int32(fillByte), bytesPerRow * height)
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
            duration: CMTime(value: 1, timescale: 30),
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
            value: NSNumber(value: CGImagePropertyOrientation.up.rawValue),
            attachmentMode: kCMAttachmentMode_ShouldPropagate
        )
        return readySample
    }

    private func containsBox(_ data: Data, fourCC: String) -> Bool {
        data.range(of: Data(fourCC.utf8)) != nil
    }
}
