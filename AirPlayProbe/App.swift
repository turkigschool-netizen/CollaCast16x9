import AVFoundation
import UIKit
import os

private let log = Logger(subsystem: "com.collacast.airplayprobe", category: "display")

@main
final class ProbeAppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        log.notice("Connecting scene role=\(session.role.rawValue, privacy: .public)")
        return session.configuration
    }
}

final class MainSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let instructions = UILabel()
        instructions.text = "اختبار CollaCast\nفعّل انعكاس الشاشة من مركز التحكم.\nإذا ظهرت دائرة متبدّلة على التلفزيون، افتح CollaNote."
        instructions.textAlignment = .center
        instructions.numberOfLines = 0
        instructions.translatesAutoresizingMaskIntoConstraints = false
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        controller.view.addSubview(instructions)
        let guide = controller.view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            instructions.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            instructions.centerYAnchor.constraint(equalTo: guide.centerYAnchor),
            instructions.widthAnchor.constraint(lessThanOrEqualTo: guide.widthAnchor, multiplier: 0.9)
        ])
        window.rootViewController = controller
        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        log.notice("iPad scene became active")
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        log.notice("iPad scene entered background")
    }
}

final class ExternalSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var presenter: TestPatternController?

    func scene(
        _ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene,
              session.role == .windowExternalDisplayNonInteractive else { return }
        let bounds = scene.screen.nativeBounds
        log.notice("External scene connected at \(Int(bounds.width))×\(Int(bounds.height))")
        let window = UIWindow(windowScene: scene)
        let presenter = TestPatternController()
        self.presenter = presenter
        window.rootViewController = presenter
        self.window = window
        window.makeKeyAndVisible()
        presenter.start()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        log.notice("External scene entered background")
        presenter?.setPresentationActive(false)
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        log.notice("External scene will enter foreground")
        presenter?.setPresentationActive(true)
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        log.notice("External scene disconnected")
        presenter?.stop()
        presenter = nil
        window = nil
    }
}

private final class TestPatternView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}

private final class TestPatternController: UIViewController {
    private let surface = TestPatternView()
    private var frames: [CMSampleBuffer] = []
    private var link: CADisplayLink?
    private var lastPhase = -1
    private var displayedFrames = 0
    private var nextRecoveryAttempt: CFTimeInterval = 0

    override func loadView() {
        surface.displayLayer.videoGravity = .resizeAspect
        surface.backgroundColor = .black
        view = surface
    }

    func start() {
        frames = [makeFrame(.systemGreen, number: "1"), makeFrame(.systemBlue, number: "2")].compactMap { $0 }
        guard frames.count == 2 else {
            log.error("Could not create 16:9 test sample buffers")
            return
        }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    func setPresentationActive(_ active: Bool) {
        link?.isPaused = !active
        if active {
            surface.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            lastPhase = -1
            nextRecoveryAttempt = 0
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let phase = Int(link.timestamp * 2) % frames.count
        let renderer = surface.displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            guard link.timestamp >= nextRecoveryAttempt else { return }
            log.notice("External renderer recovery error=\((renderer.error as NSError?)?.code ?? 0)")
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            nextRecoveryAttempt = link.timestamp + 1
            lastPhase = -1
            return
        }
        guard phase != lastPhase, renderer.isReadyForMoreMediaData else { return }
        renderer.enqueue(frames[phase])
        lastPhase = phase
        displayedFrames += 1
        if displayedFrames == 1 || displayedFrames.isMultiple(of: 8) {
            log.notice("External layer submissions=\(self.displayedFrames) rendererStatus=\(renderer.status.rawValue)")
        }
    }

    private func makeFrame(_ color: UIColor, number: String) -> CMSampleBuffer? {
        let width = 1280
        let height = 720
        var pixelBuffer: CVPixelBuffer?
        let attributes = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  attributes, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(pixelBuffer), width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        context.setFillColor(UIColor.black.cgColor)
        context.fill(bounds)
        context.setStrokeColor(UIColor.white.cgColor)
        context.setLineWidth(6)
        context.stroke(bounds.insetBy(dx: 12, dy: 12))
        context.setFillColor(color.cgColor)
        context.fillEllipse(in: CGRect(x: 440, y: 160, width: 400, height: 400))
        context.setFillColor(UIColor.white.cgColor)
        let blockCount = number == "1" ? 1 : 2
        for index in 0..<blockCount {
            context.fill(CGRect(x: 70 + CGFloat(index) * 105, y: 42, width: 72, height: 22))
        }
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                            formatDescriptionOut: &description) == noErr,
              let description else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer,
                                                        formatDescription: description, sampleTiming: &timing,
                                                        sampleBufferOut: &sample) == noErr,
              let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return nil }
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return sample
    }
}
