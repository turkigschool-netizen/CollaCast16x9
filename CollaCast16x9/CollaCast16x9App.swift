import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if connectingSceneSession.role == .windowExternalDisplayNonInteractive {
            let cfg = UISceneConfiguration(
                name: "External Display",
                sessionRole: connectingSceneSession.role
            )
            cfg.delegateClass = ExternalDisplaySceneDelegate.self
            return cfg
        }
        return connectingSceneSession.configuration
    }
}

@main
struct CollaCast16x9App: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = AirPlayCastController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
        }
    }
}
