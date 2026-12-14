import SwiftUI
import UIKit

struct LogConsoleView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all = "Все"
        case errors = "Ошибки"
        case js = "JS"
        case http = "HTTP"

        var id: String { rawValue }
    }

    let logStore: LogStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedFilter: Filter = .all
    @State private var didCopyFeedback = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var filteredEntries: [LogEntry] {
        switch selectedFilter {
        case .all:
            return logStore.entries
        case .errors:
            return logStore.entries.filter { $0.level == .error || $0.level == .warning }
        case .js:
            return logStore.entries.filter { $0.source == .console }
        case .http:
            return logStore.entries.filter { $0.source == .http }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Фильтр", selection: $selectedFilter) {
                    ForEach(Filter.allCases) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 10)

                if filteredEntries.isEmpty {
                    ContentUnavailableView(
                        "Логи отсутствуют",
                        systemImage: "terminal",
                        description: Text("Сообщения console.log, ошибки JavaScript и ответы HTTP 404/500 появятся здесь.")
                    )
                } else {
                    List(filteredEntries.reversed()) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)

                                Text(entry.source.rawValue)
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.secondary.opacity(0.18), in: RoundedRectangle(cornerRadius: 4))

                                Text(entry.level.rawValue)
                                    .font(.caption2.monospaced().weight(.bold))
                                    .foregroundStyle(color(for: entry.level))
                            }

                            Text(entry.message)
                                .font(.caption.monospaced())
                                .foregroundStyle(entry.level == .error ? Color.red : Color.primary)
                                .textSelection(.enabled)
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Консоль логов")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") {
                        dismiss()
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = logStore.exportText()
                        didCopyFeedback = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            didCopyFeedback = false
                        }
                    } label: {
                        Image(systemName: didCopyFeedback ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(logStore.entries.isEmpty)

                    Button(role: .destructive) {
                        logStore.clear()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(logStore.entries.isEmpty)
                }
            }
        }
    }

    private func color(for level: LogLevel) -> Color {
        switch level {
        case .info:
            return .secondary
        case .warning:
            return .orange
        case .error:
            return .red
        }
    }
}
