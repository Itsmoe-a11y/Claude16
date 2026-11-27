import SwiftUI
import UIKit

extension Notification.Name {
    static let claudeDeviceDidShake = Notification.Name("claudeDeviceDidShake")
}

extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: .claudeDeviceDidShake, object: nil)
        }
        super.motionEnded(motion, with: event)
    }
}

@main
struct Claude16App: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
