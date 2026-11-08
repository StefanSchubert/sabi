import SwiftUI

/// Sabi — offline-first aquarium data manager with bidirectional synchronization.
///
/// Entry point. The app boots the local persistence layer (GRDB, WAL) and wires
/// the feature roots. The sync engine is trigger-based (FR-016) and never blocks
/// the UI (FR-006).
@main
struct SabiApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

/// Minimal root until the feature modules (US1) replace it.
struct RootView: View {
    var body: some View {
        NavigationStack {
            Text("Sabi")
                .font(.largeTitle)
                .navigationTitle(String(localized: "app.title"))
        }
    }
}
