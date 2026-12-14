import SwiftUI

@main
struct BlurLauncherApp: App {
    @Environment(\.scenePhase) private var scenePhase

    @State private var settings: AppSettings
    @State private var logStore: LogStore
    @State private var storageManager: GameStorageManager
    @State private var server: LocalHTTPServer

    init() {
        let appSettings = AppSettings()
        let logs = LogStore()
        let storage = GameStorageManager(logStore: logs)
        let httpServer = LocalHTTPServer(logStore: logs)

        _settings = State(initialValue: appSettings)
        _logStore = State(initialValue: logs)
        _storageManager = State(initialValue: storage)
        _server = State(initialValue: httpServer)
    }

    var body: some Scene {
        WindowGroup {
            LauncherView(
                settings: settings,
                logStore: logStore,
                storageManager: storageManager,
                server: server
            )
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active else { return }

            let activeConfig: HTTPServerConfiguration?
            if let game = storageManager.discoveredGame {
                activeConfig = HTTPServerConfiguration(
                    rootDirectory: game.rootDirectory,
                    port: settings.port,
                    allowLAN: settings.allowLANAccess,
                    enableCrossOriginIsolation: settings.enableCrossOriginIsolation
                )
            } else {
                activeConfig = nil
            }

            server.restartIfNeeded(with: activeConfig)
        }
    }
}
