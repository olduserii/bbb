import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LauncherView: View {
    let settings: AppSettings
    let logStore: LogStore
    let storageManager: GameStorageManager
    let server: LocalHTTPServer

    @State private var isPlaying = false
    @State private var isShowingFolderPicker = false
    @State private var isShowingConsole = false
    @State private var portInputText: String = ""
    @State private var portValidationError: String?
    @State private var copiedAddressMessage: String?
    @State private var alertMessage: String?
    @State private var showFullResetConfirmation = false
    @State private var didPerformAutoLaunch = false

    var body: some View {
        NavigationStack {
            List {
                gameStatusSection
                launchActionSection
                serverStatusSection
                settingsSection
                maintenanceSection
            }
            .navigationTitle("BlurLauncher")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        storageManager.rescan()
                        server.refreshNetworkInfo()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Обновить статус папки")
                }
            }
            .fileImporter(
                isPresented: $isShowingFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                handleFolderImport(result)
            }
            .sheet(isPresented: $isShowingConsole) {
                LogConsoleView(logStore: logStore)
            }
            .fullScreenCover(isPresented: $isPlaying) {
                if let url = currentGameURL {
                    GameContainerView(
                        gameURL: url,
                        settings: settings,
                        logStore: logStore
                    ) {
                        isPlaying = false
                    }
                } else {
                    Color.black
                        .ignoresSafeArea()
                        .onAppear { isPlaying = false }
                }
            }
            .alert("BlurLauncher", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("ОК", role: .cancel) {
                    alertMessage = nil
                }
            } message: {
                Text(alertMessage ?? "")
            }
            .alert("Удалить сохранения игры?", isPresented: $showFullResetConfirmation) {
                Button("Отмена", role: .cancel) {}
                Button("Удалить всё", role: .destructive) {
                    Task {
                        await WebViewDataCleaner.clearAllDataIncludingSaves()
                        logStore.append(
                            level: .warning,
                            source: .system,
                            message: "Кэш WebView и сохранения (localStorage / IndexedDB) полностью очищены"
                        )
                        alertMessage = "Кэш WebView и все сохранения игры удалены."
                    }
                }
            } message: {
                Text("Будут удалены кэш, localStorage и IndexedDB. Прогресс в локальной игре нельзя будет восстановить.")
            }
            .onAppear {
                portInputText = String(settings.port)
                attemptAutoLaunchIfReady()
            }
            .onChange(of: storageManager.discoveredGame) { _, newGame in
                if let newGame, server.isRunning {
                    server.start(configuration: makeServerConfig(for: newGame))
                } else if newGame == nil && server.isRunning {
                    server.stop()
                }
                attemptAutoLaunchIfReady()
            }
        }
    }

    private var currentGameURL: URL? {
        server.localBaseURL ?? URL(string: "http://127.0.0.1:\(settings.port)/")
    }

    // MARK: - Sections

    private var gameStatusSection: some View {
        Section {
            if let game = storageManager.discoveredGame {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.green)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Игра найдена и готова к запуску")
                                .font(.headline)
                            Text(game.source.localizedTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent("Путь к index.html") {
                        Text(game.displayPath)
                            .font(.caption.monospaced())
                            .multilineTextAlignment(.trailing)
                            .foregroundStyle(.secondary)
                    }

                    if storageManager.isScanning {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Подсчёт файлов и размера папки...")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let stats = storageManager.folderStats {
                        LabeledContent("Файлов") {
                            Text("\(stats.fileCount)")
                                .monospacedDigit()
                        }
                        LabeledContent("Размер папки") {
                            Text(stats.formattedSize)
                                .monospacedDigit()
                        }
                    }
                }
                .padding(.vertical, 4)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Image(systemName: "folder.badge.questionmark")
                            .font(.title2)
                            .foregroundStyle(.orange)
                        Text("Папка blur_server не найдена")
                            .font(.headline)
                    }

                    Text("Как добавить игру на iPhone:")
                        .font(.subheadline.weight(.semibold))

                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. Распакуйте архив с игрой (папка blur_server с файлом index.html).")
                        Text("2. Откройте стандартное приложение «Файлы» на iPhone.")
                        Text("3. Перейдите в «На iPhone» → «BlurLauncher» и перенесите туда папку blur_server.")
                        Text("4. Или подключите уже распакованную папку ниже без копирования (экономит 3+ ГБ памяти).")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    if let error = storageManager.lastErrorMessage {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.vertical, 6)
            }

            Button {
                isShowingFolderPicker = true
            } label: {
                Label("Выбрать внешнюю папку (без копирования)", systemImage: "folder.badge.plus")
            }

            if storageManager.hasExternalFolder {
                Button(role: .destructive) {
                    storageManager.detachExternalFolder()
                } label: {
                    Label("Отключить внешнюю папку", systemImage: "eject")
                }
            }
        } header: {
            Text("Файлы игры (blur_server)")
        }
    }

    private var launchActionSection: some View {
        Section {
            Button {
                launchGame()
            } label: {
                HStack {
                    Spacer()
                    Image(systemName: "play.fill")
                        .font(.title3)
                    Text("Запустить игру")
                        .font(.title3.weight(.semibold))
                    Spacer()
                }
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
            .listRowBackground(Color.clear)
            .disabled(storageManager.discoveredGame == nil)
        }
    }

    private var serverStatusSection: some View {
        Section {
            HStack {
                Circle()
                    .fill(serverStatusColor)
                    .frame(width: 10, height: 10)
                Text(serverStatusText)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button(server.isRunning ? "Остановить" : "Запустить") {
                    if server.isRunning {
                        server.stop()
                    } else if let game = storageManager.discoveredGame {
                        server.start(configuration: makeServerConfig(for: game))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(storageManager.discoveredGame == nil)
            }

            let localAddress = "http://127.0.0.1:\(settings.port)"
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Локальный адрес")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(localAddress)
                        .font(.subheadline.monospaced())
                }
                Spacer()
                Button {
                    copyAddress(localAddress)
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.borderless)
            }

            if settings.allowLANAccess {
                let lanAddress = server.localWiFiIP.map { "http://\($0):\(settings.port)" } ?? "Wi-Fi не подключён"
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Адрес в локальной сети (0.0.0.0)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(lanAddress)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(server.localWiFiIP == nil ? .secondary : .primary)
                    }
                    Spacer()
                    if server.localWiFiIP != nil {
                        Button {
                            copyAddress(lanAddress)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if let copiedAddressMessage {
                Text(copiedAddressMessage)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        } header: {
            Text("Встроенный HTTP-сервер")
        }
    }

    private var settingsSection: some View {
        Section {
            HStack {
                Text("Порт сервера")
                Spacer()
                TextField("8000", text: $portInputText)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 84)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        applyPortChange()
                    }
                Button("ОК") {
                    applyPortChange()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if let portValidationError {
                Text(portValidationError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Toggle("Автозапуск игры при открытии", isOn: Binding(
                get: { settings.autoLaunchGame },
                set: { settings.autoLaunchGame = $0 }
            ))

            Toggle(isOn: Binding(
                get: { settings.enableCrossOriginIsolation },
                set: { newValue in
                    settings.enableCrossOriginIsolation = newValue
                    restartServerIfRunning()
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Заголовки COOP / COEP")
                    Text("Включите, если игре требуется SharedArrayBuffer (WASM-потоки)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { settings.allowLANAccess },
                set: { newValue in
                    settings.allowLANAccess = newValue
                    server.refreshNetworkInfo()
                    restartServerIfRunning()
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Доступ по Wi-Fi (0.0.0.0)")
                    Text("Позволяет открыть игру с других устройств в вашей сети")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("Игнорировать Safe Area в игре", isOn: Binding(
                get: { settings.ignoreSafeArea },
                set: { settings.ignoreSafeArea = $0 }
            ))
        } header: {
            Text("Настройки")
        }
    }

    private var maintenanceSection: some View {
        Section {
            Button {
                isShowingConsole = true
            } label: {
                HStack {
                    Label("Консоль логов", systemImage: "terminal")
                    Spacer()
                    if logStore.errorCount > 0 {
                        Text("\(logStore.errorCount)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Color.red, in: Capsule())
                    } else {
                        Text("\(logStore.entries.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button {
                Task {
                    await WebViewDataCleaner.clearCachePreservingSaves()
                    logStore.append(
                        level: .info,
                        source: .system,
                        message: "Кэш WebView очищен (сохранения localStorage / IndexedDB сохранены)"
                    )
                    alertMessage = "Кэш WebView очищен. Сохранения игры (localStorage и IndexedDB) не затронуты."
                }
            } label: {
                Label("Сбросить кэш WebView (сохранения останутся)", systemImage: "arrow.triangle.2.circlepath")
            }

            Button(role: .destructive) {
                showFullResetConfirmation = true
            } label: {
                Label("Сбросить кэш и сохранения игры", systemImage: "trash")
            }
        } header: {
            Text("Диагностика и данные")
        }
    }

    // MARK: - Helpers

    private var serverStatusColor: Color {
        switch server.state {
        case .running:
            return .green
        case .starting:
            return .orange
        case .stopped:
            return .gray
        case .failed:
            return .red
        }
    }

    private var serverStatusText: String {
        switch server.state {
        case .running:
            return "Сервер запущен"
        case .starting:
            return "Запуск сервера..."
        case .stopped:
            return "Сервер остановлен"
        case .failed(let message):
            return "Ошибка: \(message)"
        }
    }

    private func makeServerConfig(for game: DiscoveredGame) -> HTTPServerConfiguration {
        HTTPServerConfiguration(
            rootDirectory: game.rootDirectory,
            port: settings.port,
            allowLAN: settings.allowLANAccess,
            enableCrossOriginIsolation: settings.enableCrossOriginIsolation
        )
    }

    private func launchGame() {
        guard let game = storageManager.discoveredGame else { return }
        let config = makeServerConfig(for: game)
        if !server.isRunning || server.activeConfiguration != config {
            server.start(configuration: config)
        }
        isPlaying = true
    }

    private func attemptAutoLaunchIfReady() {
        guard settings.autoLaunchGame, !didPerformAutoLaunch, storageManager.discoveredGame != nil else {
            return
        }
        didPerformAutoLaunch = true
        launchGame()
    }

    private func restartServerIfRunning() {
        guard server.isRunning, let game = storageManager.discoveredGame else { return }
        server.start(configuration: makeServerConfig(for: game))
    }

    private func applyPortChange() {
        let trimmed = portInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed), parsed >= 1024 && parsed <= 65535 else {
            portValidationError = "Укажите порт от 1024 до 65535."
            return
        }
        portValidationError = nil
        let newPort = UInt16(parsed)
        guard settings.port != newPort else { return }
        settings.port = newPort
        restartServerIfRunning()
    }

    private func copyAddress(_ address: String) {
        UIPasteboard.general.string = address
        copiedAddressMessage = "Скопировано: \(address)"
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedAddressMessage == "Скопировано: \(address)" {
                copiedAddressMessage = nil
            }
        }
    }

    private func handleFolderImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            storageManager.attachExternalFolder(url: url)
        case .failure(let error):
            let message = "Не удалось выбрать папку: \(error.localizedDescription)"
            logStore.append(level: .error, source: .system, message: message)
            alertMessage = message
        }
    }
}
