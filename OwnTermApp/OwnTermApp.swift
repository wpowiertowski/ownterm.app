import SwiftUI

/// App entry and composition root (docs/ARCHITECTURE.md, section 5).
@main
struct OwnTermApp: App {
    var body: some Scene {
        WindowGroup {
            BridgeStatusView()
        }
    }
}
