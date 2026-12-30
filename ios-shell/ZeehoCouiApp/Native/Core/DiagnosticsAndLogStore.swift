import Foundation
import ZeehoSystemShared

/// 应用全局诊断日志中心（环形缓冲区 + App Group 投屏扩展日志聚合 + 一键导出 .txt）
final class DiagnosticsStore: ObservableObject {
    static let shared = DiagnosticsStore()

    enum Level: String, Codable {
        case info = "INFO"
        case ok = "OK"
        case warn = "WARN"
        case error = "ERR"
    }

    struct Entry: Identifiable, Codable, Equatable {
        let id: UUID
        let timestamp: Date
        let tag: String
        let level: Level
        let message: String

        init(id: UUID = UUID(), timestamp: Date = Date(), tag: String, level: Level, message: String) {
            self.id = id
            self.timestamp = timestamp
            self.tag = tag
            self.level = level
            self.message = message
        }
    }

    @Published private(set) var entries: [Entry] = []

    private let lock = NSLock()
    private var ringBuffer: [Entry] = []
    private let maxEntries = 500
    private let persistKey = "zeehocoui.native.app.log.v1"
    private let screenCastLogKey = "zeehocoui.screen-cast.log.v1"

    private static let formatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return df
    }()

    private init() {
        if let data = UserDefaults.standard.data(forKey: persistKey),
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            ringBuffer = Array(saved.suffix(maxEntries))
            entries = ringBuffer.reversed()
        }
    }

    static func log(_ tag: String, _ message: String, level: Level = .info) {
        shared.append(tag: tag, message: message, level: level)
    }

    func append(tag: String, message: String, level: Level = .info) {
        let item = Entry(tag: tag, level: level, message: message)
        lock.lock()
        ringBuffer.append(item)
        if ringBuffer.count > maxEntries {
            ringBuffer.removeFirst(ringBuffer.count - maxEntries)
        }
        let snapshot = ringBuffer
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.entries = snapshot.reversed()
        }
        if snapshot.count % 5 == 0, let encoded = try? JSONEncoder().encode(Array(snapshot.suffix(200))) {
            UserDefaults.standard.set(encoded, forKey: persistKey)
        }
    }

    func clear() {
        lock.lock()
        ringBuffer.removeAll()
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: persistKey)
        DispatchQueue.main.async { [weak self] in
            self?.entries = []
        }
    }

    /// 读取 BroadcastUpload 扩展写入 App Group 的投屏诊断事件（含 encoder-ready / first-frame-sent / protocol-failed）
    func readScreenCastExtensionLogs() -> [String] {
        let resolution = AppGroup.resolve()
        guard resolution.available,
              let defaults = UserDefaults(suiteName: resolution.identifier) else { return [] }
        if let rows = defaults.stringArray(forKey: screenCastLogKey) {
            return Array(rows.suffix(200))
        }
        if let data = defaults.data(forKey: screenCastLogKey),
           let rows = try? JSONDecoder().decode([String].self, from: data) {
            return Array(rows.suffix(200))
        }
        return []
    }

    /// 生成完整诊断日志纯文本供分享或导出文件
    func exportText(extraSummary: String = "") -> String {
        lock.lock()
        let hostEntries = ringBuffer.suffix(300)
        lock.unlock()
        let castRows = readScreenCastExtensionLogs()

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.26.8"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "91"
        var lines: [String] = [
            "=== ZEEHO Pure Swift Native iOS Diagnostics ===",
            "Version: v\(version) (build \(build))",
            "ExportedAt: \(Self.formatter.string(from: Date()))",
            "AppGroup: \(AppGroup.current())",
        ]
        if !extraSummary.isEmpty {
            lines.append(extraSummary)
        }
        lines.append("")
        lines.append("--- Host App Events (\(hostEntries.count)) ---")
        for e in hostEntries {
            lines.append("[\(Self.formatter.string(from: e.timestamp))] [\(e.level.rawValue)] [\(e.tag)] \(e.message)")
        }
        if !castRows.isEmpty {
            lines.append("")
            lines.append("--- BroadcastUpload ScreenCast Events (\(castRows.count)) ---")
            lines.append(contentsOf: castRows)
        }
        return lines.joined(separator: "\n")
    }
}
