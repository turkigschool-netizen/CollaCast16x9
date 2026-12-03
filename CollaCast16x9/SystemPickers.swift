import SwiftUI
import ReplayKit
import AVKit
import AVFoundation

/// Discovers the embedded Broadcast Upload Extension bundle identifier dynamically so sideloading tools
/// that rewrite bundle prefixes (Sideloadly / AltStore / SideStore) continue matching the extension.
enum BroadcastExtensionResolver {
    static func preferredExtensionIdentifier() -> String? {
        if let plugInsURL = Bundle.main.builtInPlugInsURL,
           let items = try? FileManager.default.contentsOfDirectory(at: plugInsURL, includingPropertiesForKeys: nil) {
            for url in items where url.pathExtension == "appex" {
                if let bundle = Bundle(url: url),
                   let extDict = bundle.infoDictionary?["NSExtension"] as? [String: Any],
                   let point = extDict["NSExtensionPointIdentifier"] as? String,
                   point == "com.apple.broadcast-services-upload",
                   let id = bundle.bundleIdentifier {
                    return id
                }
            }
        }
        return (Bundle.main.bundleIdentifier ?? "com.collacast.app") + ".broadcast"
    }
}

struct BroadcastPickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        picker.preferredExtension = BroadcastExtensionResolver.preferredExtensionIdentifier()
        picker.showsMicrophoneButton = false
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.imageView?.tintColor = .white
                button.tintColor = .white
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = BroadcastExtensionResolver.preferredExtensionIdentifier()
    }
}

struct AirPlayRoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.tintColor = .white
        picker.activeTintColor = .systemGreen
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// Hardware-accelerated `AVSampleBufferDisplayLayer` view for ultra-low-latency preview & TV display.
final class SampleBufferLayerUIView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

struct DirectSampleDisplayView: UIViewRepresentable {
    func makeUIView(context: Context) -> SampleBufferLayerUIView {
        let view = SampleBufferLayerUIView()
        DirectStreamClient.shared.registerLayer(view.displayLayer)
        return view
    }

    func updateUIView(_ uiView: SampleBufferLayerUIView, context: Context) {
        DirectStreamClient.shared.registerLayer(uiView.displayLayer)
    }

    static func dismantleUIView(_ uiView: SampleBufferLayerUIView, coordinator: ()) {
        DirectStreamClient.shared.unregisterLayer(uiView.displayLayer)
    }
}

/// Keeps the `AVPlayer` alive during background transitions when AirPlay Video (LL-HLS) is active.
final class DetachingPlayerUIView: UIView {
    private var resignObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    weak var boundPlayer: AVPlayer?

    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = UIColor.black.cgColor

        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.playerLayer.player = nil
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.playerLayer.player = self.boundPlayer
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }
}

struct AirPlayPlayerPreview: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> DetachingPlayerUIView {
        let view = DetachingPlayerUIView()
        view.boundPlayer = player
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: DetachingPlayerUIView, context: Context) {
        uiView.boundPlayer = player
        if UIApplication.shared.applicationState == .active {
            uiView.playerLayer.player = player
        }
    }
}
