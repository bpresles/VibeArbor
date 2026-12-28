import Foundation
import UIKit
import VibeArborCore

/// `UIApplication`-backed lifecycle controller bridging idle timer and background task APIs
/// into `VibeArborCore.BackgroundRunGuardian` without leaking UIKit into extension-safe targets.
@MainActor
final class UIKitApplicationLifecycleController: ApplicationLifecycleControlling {
    func setIdleTimerDisabled(_ disabled: Bool) {
        UIApplication.shared.isIdleTimerDisabled = disabled
    }

    func beginBackgroundTask(
        named name: String,
        expirationHandler: @escaping @MainActor @Sendable () -> Void
    ) -> UInt? {
        let identifier = UIApplication.shared.beginBackgroundTask(withName: name) {
            Task { @MainActor in
                expirationHandler()
            }
        }
        guard identifier != .invalid else {
            return nil
        }
        return UInt(bitPattern: identifier.rawValue)
    }

    func endBackgroundTask(_ identifier: UInt) {
        let taskIdentifier = UIBackgroundTaskIdentifier(rawValue: Int(bitPattern: identifier))
        guard taskIdentifier != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(taskIdentifier)
    }
}
