import SwiftUI

@main
struct HelyxApp: App {
    @StateObject private var store = Store()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .onOpenURL { url in store.openURL(url) }
        }
        .onChange(of: scenePhase) { _, phase in
            store.scenePhase(phase)
        }
    }
}
