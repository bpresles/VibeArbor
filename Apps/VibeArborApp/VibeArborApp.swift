import ExtensionFoundation
import SwiftUI

extension AppExtensionPoint {
    @Definition
    static var bunWorker: AppExtensionPoint {
        Name("bun-worker")
        Scope(restriction: .application)
        UserInterface(false)
    }
}

@main
struct VibeArborApp: App {
    var body: some Scene {
        WindowGroup {
            M0SpikeDashboardView()
        }
    }
}
