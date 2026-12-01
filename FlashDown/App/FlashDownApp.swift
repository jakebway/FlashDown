import SwiftUI

@main
struct FlashDownApp: App {
    @StateObject private var app = AppState.shared
    @StateObject private var store = BrowserStore.shared
    @StateObject private var downloads = DownloadManager.shared
    @StateObject private var settings = AppSettings.shared
    @StateObject private var shield = Shield.shared
    @Environment(\.scenePhase) private var phase

    init() {
        Paths.prepare()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .environmentObject(store)
                .environmentObject(downloads)
                .environmentObject(settings)
                .environmentObject(shield)
                .tint(Theme.blue)
                .preferredColorScheme(.dark)
                .background(Theme.bg.ignoresSafeArea())
                .onOpenURL { url in app.handle(url: url) }
                .onChange(of: phase) { _, new in
                    if new == .active { app.checkClipboard() }
                }
        }
    }
}
