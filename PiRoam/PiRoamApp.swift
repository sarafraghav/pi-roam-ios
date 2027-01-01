import SwiftUI

@main
struct PiRoamApp: App {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var config: AppConfig
    @StateObject private var store: WebViewStore

    init() {
        let appConfig = AppConfig()
        _config = StateObject(wrappedValue: appConfig)
        _store = StateObject(wrappedValue: WebViewStore(config: appConfig))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(config: config, store: store)
                .onAppear {
                    store.startIfConfigured()
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                store.handleSceneActive()
            case .background:
                store.handleSceneBackground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }
}
