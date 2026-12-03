import SwiftUI

@main
struct CollaCast16x9App: App {
    @StateObject private var controller = AirPlayCastController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
        }
    }
}
