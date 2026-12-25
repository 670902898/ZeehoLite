import Foundation

/// 诊断日志条目（网络 / 蓝牙 / BMS / 投屏 / 签到统一归口）
public struct DiagnosticEntry: Identifiable, Hashable, Sendable {
    public enum Level: String, Sendable {
        case info = "INFO"
        case ok = "OK"
        case warn = "WARN"
        case error = "ERR"
    }

    public let id = UUID()
    public let timestamp: Date
    public let category: String
    public let level: Level
    public let message: String

    public var formattedLine: String {
        let timeText = Self.formatter.string(from: timestamp)
        return "[\(timeText)] [\(category)] [\(level.rawValue)] \(message)"
    }

    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()
}

/// 线程安全环形日志缓冲区，支持在设置页实时查看与一键导出
@MainActor
final class DiagnosticsStore: ObservableObject {
    static let shared = DiagnosticsStore()

    @Published private(set) var entries: [DiagnosticEntry] = []
    private let limit = 400

    private init() {}

    nonisolated static func log(_ category: String, _ message: String, level: DiagnosticEntry.Level = .info) {
        let entry = DiagnosticEntry(timestamp: Date(), category: category, level: level, message: message)
        Task { @MainActor in
            DiagnosticsStore.shared.append(entry)
        }
    }

    func append(_ entry: DiagnosticEntry) {
        entries.append(entry)
        if entries.count > limit {
            entries.removeFirst(entries.count - limit)
        }
    }

    func clear() {
        entries.removeAll()
    }

    func exportText() -> String {
        entries.map(\.formattedLine).joined(separator: "\n")
    }
}
