import UIKit
import SwiftUI
import AVFoundation
import Combine

@MainActor
final class ExternalDisplayState: ObservableObject {
    static let shared = ExternalDisplayState()

    @Published var isConnected = false
    @Published var screenSizeDescription = "-"
    @Published var showLatencyProbeOverlay = false

    private init() {}
}

/// Renders a true 16:9 `AVSampleBufferDisplayLayer` directly onto a connected external/AirPlay
/// Mirroring display via `UIWindowSceneSessionRoleExternalDisplayNonInteractive`, bypassing HLS segment
/// buffering completely for ultra-low classroom pencil latency.
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let bounds = windowScene.coordinateSpace.bounds
        let extWindow = UIWindow(windowScene: windowScene)
        extWindow.rootViewController = UIHostingController(rootView: ExternalDisplayRootView())
        self.window = extWindow
        extWindow.makeKeyAndVisible()

        Task { @MainActor in
            ExternalDisplayState.shared.isConnected = true
            ExternalDisplayState.shared.screenSizeDescription = "\(Int(bounds.width))×\(Int(bounds.height))"
        }
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        window = nil
        Task { @MainActor in
            ExternalDisplayState.shared.isConnected = false
            ExternalDisplayState.shared.screenSizeDescription = "-"
        }
    }
}

private struct ExternalDisplayRootView: View {
    @ObservedObject private var directClient = DirectStreamClient.shared
    @ObservedObject private var extState = ExternalDisplayState.shared
    @State private var now = Date()

    private let probeTimer = Timer.publish(every: 0.016, on: .main, in: .common).autoconnect()

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            DirectSampleDisplayView()
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !directClient.isReceivingFrames {
                VStack(spacing: 14) {
                    Image(systemName: "airplayvideo")
                        .font(.system(size: 64))
                        .foregroundStyle(.cyan)
                    Text("CollaCast 16:9 جاهز للشاشة الخارجية")
                        .font(.largeTitle.bold())
                        .foregroundStyle(.white)
                    Text("ابدأ الالتقاط داخل التطبيق ثم ضع نافذة CollaNote أعلى الشاشة")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }

            if extState.showLatencyProbeOverlay {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(clockString(now))
                        .font(.system(size: 32, weight: .bold, design: .monospaced))
                        .foregroundColor(.yellow)
                    Text(String(format: "In-iPad: %.1f ms | %.0f fps", directClient.pipelineLatencyMs, directClient.directFPS))
                        .font(.caption.monospaced())
                        .foregroundColor(.green)
                }
                .padding(12)
                .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                .padding(18)
            }
        }
        .onReceive(probeTimer) { dt in
            if extState.showLatencyProbeOverlay {
                now = dt
            }
        }
    }

    private func clockString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        return fmt.string(from: date)
    }
}
