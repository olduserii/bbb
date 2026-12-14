import Foundation
import Observation

enum LogLevel: String, Sendable, CaseIterable {
    case info = "INFO"
    case warning = "WARN"
    case error = "ERROR"
}

enum LogSource: String, Sendable, CaseIterable {
    case console = "JS"
    case http = "HTTP"
    case system = "SYS"
}

struct LogEntry: Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let level: LogLevel
    let source: LogSource
    let message: String

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: LogLevel,
        source: LogSource,
        message: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.source = source
        self.message = message
    }
}

@Observable
@MainActor
final class LogStore {
    private static let maxEntries = 500

    private(set) var entries: [LogEntry] = []

    var errorCount: Int {
        entries.reduce(into: 0) { count, entry in
            if entry.level == .error {
                count += 1
            }
        }
    }

    func append(level: LogLevel, source: LogSource, message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        entries.append(LogEntry(level: level, source: source, message: trimmed))
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }

    func exportText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return entries.map { entry in
            "[\(formatter.string(from: entry.timestamp))] [\(entry.source.rawValue)] [\(entry.level.rawValue)] \(entry.message)"
        }.joined(separator: "\n")
    }
}
