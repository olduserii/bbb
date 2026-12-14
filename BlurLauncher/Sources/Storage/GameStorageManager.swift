import Foundation
import Observation

enum GameLocationSource: String, Sendable {
    case appDocuments
    case externalBookmark

    var localizedTitle: String {
        switch self {
        case .appDocuments:
            return "Папка приложения («Файлы»)"
        case .externalBookmark:
            return "Внешняя папка (без копирования)"
        }
    }
}

struct GameFolderStats: Sendable, Equatable {
    let fileCount: Int
    let totalSizeBytes: Int64

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalSizeBytes, countStyle: .file)
    }
}

struct DiscoveredGame: Sendable, Equatable {
    let rootDirectory: URL
    let indexHTMLURL: URL
    let source: GameLocationSource
    let displayPath: String
}

@Observable
@MainActor
final class GameStorageManager {
    private enum Keys {
        static let externalBookmark = "blur.storage.externalFolderBookmark"
    }

    private(set) var discoveredGame: DiscoveredGame?
    private(set) var folderStats: GameFolderStats?
    private(set) var isScanning: Bool = false
    private(set) var externalFolderName: String?
    private(set) var lastErrorMessage: String?

    private var activeSecurityScopedURL: URL?
    private var scanTask: Task<Void, Never>?
    private let logStore: LogStore
    private let defaults: UserDefaults

    init(logStore: LogStore, defaults: UserDefaults = .standard) {
        self.logStore = logStore
        self.defaults = defaults

        ensureDefaultFoldersExist()
        restoreExternalBookmarkIfNeeded()
        rescan()
    }

    var documentsDirectoryURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
    }

    var defaultBlurServerURL: URL {
        documentsDirectoryURL.appendingPathComponent("blur_server", isDirectory: true)
    }

    var hasExternalFolder: Bool {
        activeSecurityScopedURL != nil
    }

    func ensureDefaultFoldersExist() {
        let fileManager = FileManager.default
        let blurDir = defaultBlurServerURL
        if !fileManager.fileExists(atPath: blurDir.path) {
            do {
                try fileManager.createDirectory(at: blurDir, withIntermediateDirectories: true)
            } catch {
                logStore.append(
                    level: .warning,
                    source: .system,
                    message: "Не удалось создать папку blur_server: \(error.localizedDescription)"
                )
            }
        }
    }

    func attachExternalFolder(url: URL) {
        lastErrorMessage = nil

        let accessGranted = url.startAccessingSecurityScopedResource()
        guard accessGranted else {
            let message = "iOS не предоставила доступ к выбранной папке."
            lastErrorMessage = message
            logStore.append(level: .error, source: .system, message: message)
            return
        }

        do {
            let bookmarkData = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            releaseCurrentSecurityScopedAccess()
            defaults.set(bookmarkData, forKey: Keys.externalBookmark)
            activeSecurityScopedURL = url
            externalFolderName = url.lastPathComponent
            logStore.append(
                level: .info,
                source: .system,
                message: "Подключена внешняя папка: \(url.lastPathComponent)"
            )
            rescan()
        } catch {
            url.stopAccessingSecurityScopedResource()
            let message = "Не удалось сохранить доступ к папке: \(error.localizedDescription)"
            lastErrorMessage = message
            logStore.append(level: .error, source: .system, message: message)
        }
    }

    func detachExternalFolder() {
        releaseCurrentSecurityScopedAccess()
        defaults.removeObject(forKey: Keys.externalBookmark)
        externalFolderName = nil
        lastErrorMessage = nil
        logStore.append(
            level: .info,
            source: .system,
            message: "Внешняя папка отключена, возврат к «На iPhone -> BlurLauncher»"
        )
        rescan()
    }

    func rescan() {
        scanTask?.cancel()
        isScanning = true
        lastErrorMessage = nil

        let externalURL = activeSecurityScopedURL
        let documentsURL = documentsDirectoryURL

        scanTask = Task { [weak self] in
            let discovery = await Task.detached(priority: .userInitiated) {
                Self.discoverGameSync(externalURL: externalURL, documentsURL: documentsURL)
            }.value

            guard !Task.isCancelled, let self else { return }

            self.discoveredGame = discovery

            guard let discovery else {
                self.folderStats = nil
                self.isScanning = false
                return
            }

            let stats = await Task.detached(priority: .utility) {
                Self.computeFolderStatsSync(at: discovery.rootDirectory)
            }.value

            guard !Task.isCancelled else { return }

            self.folderStats = stats
            self.isScanning = false
        }
    }

    private func restoreExternalBookmarkIfNeeded() {
        guard let data = defaults.data(forKey: Keys.externalBookmark) else {
            return
        }

        do {
            var isStale = false
            let resolvedURL = try URL(
                resolvingBookmarkData: data,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            guard resolvedURL.startAccessingSecurityScopedResource() else {
                defaults.removeObject(forKey: Keys.externalBookmark)
                logStore.append(
                    level: .warning,
                    source: .system,
                    message: "Срок доступа к внешней папке истёк — выберите папку заново."
                )
                return
            }

            activeSecurityScopedURL = resolvedURL
            externalFolderName = resolvedURL.lastPathComponent

            if isStale {
                if let refreshed = try? resolvedURL.bookmarkData(
                    options: .minimalBookmark,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                ) {
                    defaults.set(refreshed, forKey: Keys.externalBookmark)
                }
            }
        } catch {
            defaults.removeObject(forKey: Keys.externalBookmark)
            logStore.append(
                level: .warning,
                source: .system,
                message: "Не удалось восстановить внешнюю папку: \(error.localizedDescription)"
            )
        }
    }

    private func releaseCurrentSecurityScopedAccess() {
        if let existing = activeSecurityScopedURL {
            existing.stopAccessingSecurityScopedResource()
            activeSecurityScopedURL = nil
        }
    }

    // MARK: - Synchronous Off-Main-Thread Scanning (Swift 6 Safe)

    private nonisolated static func discoverGameSync(
        externalURL: URL?,
        documentsURL: URL
    ) -> DiscoveredGame? {
        if let externalURL {
            if let indexURL = findIndexHTMLSync(inside: externalURL, allowExtraNesting: true) {
                let rootDir = indexURL.deletingLastPathComponent()
                let relative = relativeDisplayPath(of: indexURL, base: externalURL, baseLabel: externalURL.lastPathComponent)
                return DiscoveredGame(
                    rootDirectory: rootDir,
                    indexHTMLURL: indexURL,
                    source: .externalBookmark,
                    displayPath: relative
                )
            }
        }

        let blurDir = documentsURL.appendingPathComponent("blur_server", isDirectory: true)
        if let indexURL = findIndexHTMLSync(inside: blurDir, allowExtraNesting: true) {
            let rootDir = indexURL.deletingLastPathComponent()
            let relative = relativeDisplayPath(of: indexURL, base: documentsURL, baseLabel: "BlurLauncher")
            return DiscoveredGame(
                rootDirectory: rootDir,
                indexHTMLURL: indexURL,
                source: .appDocuments,
                displayPath: relative
            )
        }

        if let indexURL = findIndexHTMLSync(inside: documentsURL, allowExtraNesting: true) {
            let rootDir = indexURL.deletingLastPathComponent()
            let relative = relativeDisplayPath(of: indexURL, base: documentsURL, baseLabel: "BlurLauncher")
            return DiscoveredGame(
                rootDirectory: rootDir,
                indexHTMLURL: indexURL,
                source: .appDocuments,
                displayPath: relative
            )
        }

        return nil
    }

    private nonisolated static func findIndexHTMLSync(
        inside baseDirectory: URL,
        allowExtraNesting: Bool
    ) -> URL? {
        let fileManager = FileManager.default

        // 1. Direct index.html inside baseDirectory
        let directIndex = baseDirectory.appendingPathComponent("index.html")
        if isRegularFile(at: directIndex, fileManager: fileManager) {
            return directIndex
        }

        // 2. Direct subfolder named blur_server
        let nestedBlurIndex = baseDirectory
            .appendingPathComponent("blur_server", isDirectory: true)
            .appendingPathComponent("index.html")
        if isRegularFile(at: nestedBlurIndex, fileManager: fileManager) {
            return nestedBlurIndex
        }

        guard allowExtraNesting else { return nil }

        // 3. One level deeper (handles double-nested extraction like blur_server/blur_server/index.html)
        let firstLevelDirs = immediateSubdirectories(of: baseDirectory, fileManager: fileManager)
        for subdir in firstLevelDirs {
            let candidate = subdir.appendingPathComponent("index.html")
            if isRegularFile(at: candidate, fileManager: fileManager) {
                return candidate
            }
        }

        // 4. Two levels deeper for Documents/<archive>/<inner>/index.html
        for subdir in firstLevelDirs {
            let secondLevelDirs = immediateSubdirectories(of: subdir, fileManager: fileManager)
            for innerDir in secondLevelDirs {
                let candidate = innerDir.appendingPathComponent("index.html")
                if isRegularFile(at: candidate, fileManager: fileManager) {
                    return candidate
                }
            }
        }

        return nil
    }

    private nonisolated static func immediateSubdirectories(
        of directory: URL,
        fileManager: FileManager
    ) -> [URL] {
        guard let items = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return items
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private nonisolated static func isRegularFile(at url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }

    private nonisolated static func relativeDisplayPath(
        of fileURL: URL,
        base: URL,
        baseLabel: String
    ) -> String {
        let basePath = base.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path
        if filePath.hasPrefix(basePath) {
            let suffix = String(filePath.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return suffix.isEmpty ? baseLabel : "\(baseLabel)/\(suffix)"
        }
        return "\(baseLabel)/\(fileURL.lastPathComponent)"
    }

    private nonisolated static func computeFolderStatsSync(at rootURL: URL) -> GameFolderStats {
        let fileManager = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]

        guard let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) else {
            return GameFolderStats(fileCount: 0, totalSizeBytes: 0)
        }

        var count = 0
        var totalBytes: Int64 = 0

        for case let itemURL as URL in enumerator {
            guard let values = try? itemURL.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile == true else {
                continue
            }
            count += 1
            if let size = values.fileSize {
                totalBytes += Int64(size)
            }
        }

        return GameFolderStats(fileCount: count, totalSizeBytes: totalBytes)
    }
}
