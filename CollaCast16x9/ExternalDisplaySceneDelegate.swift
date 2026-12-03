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

    private var externalWindow: UIWindow?
    private var connectObserver: NSObjectProtocol?
    private var disconnectObserver: NSObjectProtocol?
    private var isMonitoring = false

    private init() {}

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        connectObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.didConnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshExternalScreens()
            }
        }

        disconnectObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshExternalScreens()
            }
        }

        refreshExternalScreens()
    }

    func refreshExternalScreens() {
        let screens = UIScreen.screens
        guard screens.count > 1, let targetScreen = screens.last else {
            externalWindow?.isHidden = true
            externalWindow = nil
            isConnected = false
            screenSizeDescription = "-"
            return
        }

        if let existing = externalWindow, existing.screen == targetScreen {
            isConnected = true
            screenSizeDescription = "\(Int(targetScreen.bounds.width))×\(Int(targetScreen.bounds.height))"
            return
        }

        let extWindow = UIWindow(frame: targetScreen.bounds)
        extWindow.screen = targetScreen
        extWindow.rootViewController = UIHostingController(rootView: ExternalDisplayRootView())
        extWindow.isHidden = false
        self.externalWindow = extWindow

        isConnected = true
        screenSizeDescription = "\(Int(targetScreen.bounds.width))×\(Int(targetScreen.bounds.height))"
    }
}

private struct ExternalDisplayRootView: View {
    @ObservedObject private var directClient = DirectStreamClient.shared
    @ObservedObject private var extState = ExternalDisplayState.shared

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
                TimelineView(.periodic(from: .now, by: 0.033)) { ctx in
                    VStack(alignment: .trailing, spacing: 4) {
                        Text(clockString(ctx.date))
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
        }
    }

    private func clockString(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss.SSS"
        return fmt.string(from: date)
    }
}
