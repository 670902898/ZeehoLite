import Foundation

/// Buttons CarWithin can press on the iPhone's behalf. Raw values are the browser message names.
enum CarPlayControl: String, CaseIterable {
    case home, back, select, knobPrevious, knobNext
    case previous, playPause, next
    case siri, hookSwitch

    var title: String {
        switch self {
        case .home: CWL("主页")
        case .back: CWL("返回")
        case .select: CWL("选择")
        case .knobPrevious: CWL("上一项")
        case .knobNext: CWL("下一项")
        case .previous: CWL("上一曲")
        case .playPause: CWL("播放/暂停")
        case .next: CWL("下一曲")
        case .siri: "Siri"
        case .hookSwitch: CWL("接听/挂断")
        }
    }

    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .back: "chevron.backward"
        case .select: "smallcircle.filled.circle"
        case .knobPrevious: "chevron.up"
        case .knobNext: "chevron.down"
        case .previous: "backward.fill"
        case .playPause: "playpause.fill"
        case .next: "forward.fill"
        case .siri: "mic.fill"
        case .hookSwitch: "phone.fill"
        }
    }
}

/// A finger in normalized display coordinates (0…1). `id` is unique per source while held.
struct TouchPoint: Equatable { let id: Int; let x: Double; let y: Double }

/// Keeps each finger in one HID slot from press to release. Several sources (this iPhone,
/// browser viewers) share the two CarPlay slots; a finger beyond the free slots is ignored.
/// A released finger is reported up at its last position, never at (0,0), which would first
/// drag it into the corner.
struct TouchSlots {
    private struct Held { let source: String; let id: Int; var x: Double; var y: Double }
    private var slots: [Held?]
    init(count: Int) { slots = Array(repeating: nil, count: count) }

    /// Replaces every finger of `source` with `points` and returns the report contents:
    /// (slot, x, y, down) for each slot that is or just was in use.
    mutating func update(source: String, points: [TouchPoint]) -> [(slot: Int, x: Double, y: Double, down: Bool)] {
        var released: [(Int, Held)] = []
        for (slot, held) in slots.enumerated() {
            guard let held, held.source == source, !points.contains(where: { $0.id == held.id }) else { continue }
            released.append((slot, held)); slots[slot] = nil
        }
        for point in points {
            if let slot = slots.firstIndex(where: { $0?.source == source && $0?.id == point.id }) {
                slots[slot]?.x = point.x; slots[slot]?.y = point.y
            } else if let free = slots.firstIndex(where: { $0 == nil }) {
                slots[free] = Held(source: source, id: point.id, x: point.x, y: point.y)
            }
        }
        var report = slots.enumerated().compactMap { slot, held in held.map { (slot, $0.x, $0.y, true) } }
        report += released.map { ($0.0, $0.1.x, $0.1.y, false) }
        return report
    }

    var isEmpty: Bool { slots.allSatisfy { $0 == nil } }
    mutating func reset() { slots = Array(repeating: nil, count: slots.count) }
}

// MARK: - 极核 AE3 Pro 左侧车把物理按键映射与手势状态机（1:1 移植 Z-Link ZeehoKeyMapping）

enum ZeehoHandlebarKeyEvent: Equatable {
    case pxcButton(code: Int, type: Int)
    case systemKey(keyValue: Int16)
    case switchFront
}

enum ZeehoHandlebarButtonAction: String, CaseIterable, Codable, Identifiable {
    case none
    case home
    case back
    case select
    case knobPrevious
    case knobNext
    case previous
    case next
    case playPause
    case siri
    case hookSwitch

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "无动作（关闭）"
        case .home: return "CarPlay 主页"
        case .back: return "返回上一级"
        case .select: return "确认 / 选择 (SET)"
        case .knobPrevious: return "上一项 / 焦点上移"
        case .knobNext: return "下一项 / 焦点下移"
        case .previous: return "上一曲"
        case .next: return "下一曲"
        case .playPause: return "播放 / 暂停音乐"
        case .siri: return "唤醒 Siri"
        case .hookSwitch: return "接听 / 挂断电话"
        }
    }

    var control: CarPlayControl? {
        switch self {
        case .none: return nil
        case .home: return .home
        case .back: return .back
        case .select: return .select
        case .knobPrevious: return .knobPrevious
        case .knobNext: return .knobNext
        case .previous: return .previous
        case .next: return .next
        case .playPause: return .playPause
        case .siri: return .siri
        case .hookSwitch: return .hookSwitch
        }
    }
}

struct ZeehoHandlebarKeyMap: Equatable, Codable {
    private static let storageKey = "zeehocoui.carplay.handlebar_keymap.v1"

    var customShort: ZeehoHandlebarButtonAction = .home
    var customDouble: ZeehoHandlebarButtonAction = .playPause
    var customLong: ZeehoHandlebarButtonAction = .siri
    var upAction: ZeehoHandlebarButtonAction = .knobPrevious
    var downAction: ZeehoHandlebarButtonAction = .knobNext
    var setAction: ZeehoHandlebarButtonAction = .select
    var backAction: ZeehoHandlebarButtonAction = .back

    static let defaults = ZeehoHandlebarKeyMap()

    static func load(defaults: UserDefaults = .standard) -> ZeehoHandlebarKeyMap {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(ZeehoHandlebarKeyMap.self, from: data) else {
            return .defaults
        }
        return decoded
    }

    func save(defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

/// 极核（PXC / CarbitLink）左车把物理按键翻译器：
/// - `0x1050` (▲) / `0x1051` (▼)：焦点上/下移，长按 0.40s 自动连发
/// - `0x1070` (SET)：确认选择
/// - `0x0414` (BACK)：返回（带 0.55s 系统键松开回声抑制）
/// - `0x1030` (* 自定义键)：独立支持短按 / 双击(0.28s) / 长按(0.45s)
final class ZeehoHandlebarKeyTranslator {
    private let queue = DispatchQueue(label: "io.github.lswlc33.zeehocoui.handlebar-keys")
    private var keyMap: ZeehoHandlebarKeyMap
    private let echoWindow: TimeInterval = 0.55
    private let onControl: ((CarPlayControl) -> Void)?
    private let onLog: ((String) -> Void)?

    private var pendingSystemKeyEcho: (key: Int16, at: TimeInterval)?
    private var pendingSwitchFrontEcho: TimeInterval?

    private var heldRepeatCode: Int?
    private var repeatTimer: DispatchSourceTimer?
    private var repeatCount = 0

    private var customLeftDown = false
    private var customLeftLongFired = false
    private var customLeftLongWork: DispatchWorkItem?
    private var customLeftSingleTapWork: DispatchWorkItem?

    private static let repeatDelay: TimeInterval = 0.40
    private static let repeatInterval: TimeInterval = 0.15
    private static let maximumRepeatCount = 30
    private static let customLeftLongDelay: TimeInterval = 0.45
    private static let doubleTapWindow: TimeInterval = 0.28

    init(
        keyMap: ZeehoHandlebarKeyMap = .load(),
        onControl: ((CarPlayControl) -> Void)? = nil,
        onLog: ((String) -> Void)? = nil
    ) {
        self.keyMap = keyMap
        self.onControl = onControl
        self.onLog = onLog
    }

    func updateKeyMap(_ newMap: ZeehoHandlebarKeyMap) {
        queue.async { [weak self] in
            self?.keyMap = newMap
        }
    }

    func handle(_ event: ZeehoHandlebarKeyEvent, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        queue.async { [weak self] in
            self?.process(event, now: now)
        }
    }

    func reset() {
        queue.async { [weak self] in
            self?.resetState()
        }
    }

    deinit {
        repeatTimer?.cancel()
        repeatTimer = nil
        customLeftLongWork?.cancel()
        customLeftLongWork = nil
        customLeftSingleTapWork?.cancel()
        customLeftSingleTapWork = nil
    }

    private func resetState() {
        stopRepeatTimer()
        customLeftDown = false
        customLeftLongFired = false
        customLeftLongWork?.cancel()
        customLeftLongWork = nil
        customLeftSingleTapWork?.cancel()
        customLeftSingleTapWork = nil
        pendingSystemKeyEcho = nil
        pendingSwitchFrontEcho = nil
    }

    private func process(_ event: ZeehoHandlebarKeyEvent, now: TimeInterval) {
        switch event {
        case let .pxcButton(code, type):
            handlePXCButton(code: code, type: type)

        case let .systemKey(keyValue):
            let hexValue = String(format: "0x%04X", UInt16(bitPattern: keyValue))
            if let pending = pendingSystemKeyEcho,
               pending.key == keyValue,
               now - pending.at <= echoWindow {
                pendingSystemKeyEcho = nil
                return
            }
            pendingSystemKeyEcho = (keyValue, now)
            if let mapped = mapSystemKey(keyValue) {
                onLog?("车把系统键 \(hexValue) → \(mapped.title)")
                onControl?(mapped)
            } else {
                onLog?("车把系统键 \(hexValue)（无映射）")
            }

        case .switchFront:
            if let pendingAt = pendingSwitchFrontEcho, now - pendingAt <= echoWindow {
                pendingSwitchFrontEcho = nil
                return
            }
            pendingSwitchFrontEcho = now
            onLog?("车把切回前台 (0x10490) → \(CarPlayControl.home.title)")
            onControl?(.home)
        }
    }

    private func handlePXCButton(code: Int, type: Int) {
        if code == 0x1030 {
            handleCustomLeftButton(type: type)
            return
        }

        let hexCode = String(format: "0x%04X", code)
        if type == 0 {
            if heldRepeatCode == code { stopRepeatTimer() }
            return
        }

        guard type == 2 || type == 1 else { return }

        if code == 0x1050 || code == 0x1051 {
            guard let mapped = mapPXCButton(code) else {
                onLog?("车把方向键 \(hexCode) → 无动作")
                return
            }
            onLog?("车把方向键 \(hexCode) → \(mapped.title)")
            onControl?(mapped)
            if mapped == .knobPrevious || mapped == .knobNext {
                startRepeatTimer(code: code, control: mapped)
            }
            return
        }

        if code == 0x1090 || code == 0x1091 {
            let dir: CarPlayControl = (code == 0x1090) ? .knobPrevious : .knobNext
            onLog?("车把旋钮 \(hexCode) → \(dir.title)")
            onControl?(dir)
            startRepeatTimer(code: code, control: dir)
            return
        }

        if let mapped = mapPXCButton(code) {
            onLog?("车把按键 \(hexCode) → \(mapped.title)")
            onControl?(mapped)
        } else {
            onLog?("车把按键 \(hexCode)（未映射）")
        }
    }

    private func handleCustomLeftButton(type: Int) {
        if type == 0 {
            customLeftLongWork?.cancel()
            customLeftLongWork = nil
            guard customLeftDown else { return }
            customLeftDown = false
            if customLeftLongFired {
                customLeftLongFired = false
                return
            }

            guard keyMap.customDouble.control != nil else {
                if let shortControl = keyMap.customShort.control {
                    onLog?("车把 * 键短按 → \(shortControl.title)")
                    onControl?(shortControl)
                }
                return
            }

            customLeftSingleTapWork?.cancel()
            let singleTap = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.customLeftSingleTapWork = nil
                if let shortControl = self.keyMap.customShort.control {
                    self.onLog?("车把 * 键短按 → \(shortControl.title)")
                    self.onControl?(shortControl)
                }
            }
            customLeftSingleTapWork = singleTap
            queue.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: singleTap)
            return
        }

        guard type == 2 || type == 1 else { return }
        guard !customLeftDown else { return }
        customLeftDown = true

        if let pendingSingleTap = customLeftSingleTapWork,
           let doubleControl = keyMap.customDouble.control {
            pendingSingleTap.cancel()
            customLeftSingleTapWork = nil
            customLeftLongFired = true
            onLog?("车把 * 键双击 → \(doubleControl.title)")
            onControl?(doubleControl)
            return
        }

        customLeftLongFired = false
        customLeftLongWork?.cancel()
        let longPress = DispatchWorkItem { [weak self] in
            guard let self, self.customLeftDown else { return }
            self.customLeftLongFired = true
            self.customLeftLongWork = nil
            if let longControl = self.keyMap.customLong.control {
                self.onLog?("车把 * 键长按 → \(longControl.title)")
                self.onControl?(longControl)
            }
        }
        customLeftLongWork = longPress
        queue.asyncAfter(deadline: .now() + Self.customLeftLongDelay, execute: longPress)
    }

    private func startRepeatTimer(code: Int, control: CarPlayControl) {
        stopRepeatTimer()
        heldRepeatCode = code
        repeatCount = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.repeatDelay, repeating: Self.repeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self, self.heldRepeatCode == code else { return }
            self.repeatCount += 1
            if self.repeatCount > Self.maximumRepeatCount {
                self.stopRepeatTimer()
                return
            }
            self.onControl?(control)
        }
        repeatTimer = timer
        timer.resume()
    }

    private func stopRepeatTimer() {
        repeatTimer?.cancel()
        repeatTimer = nil
        heldRepeatCode = nil
        repeatCount = 0
    }

    private func mapPXCButton(_ code: Int) -> CarPlayControl? {
        switch code {
        case 0x1050: return keyMap.upAction.control
        case 0x1051: return keyMap.downAction.control
        case 0x1070: return keyMap.setAction.control
        case 0x1060: return .select
        case 0x1010, 0x1040, 0x1080: return .home
        case 0x1020: return .back
        case 0x0414: return keyMap.backAction.control
        case 0x0412: return .home
        case 0x1041: return .next
        case 0x1042: return .previous
        case 0x1043, 0x1047: return .playPause
        case 0x1092, 0x10A2: return .hookSwitch
        default: return nil
        }
    }

    private func mapSystemKey(_ keyValue: Int16) -> CarPlayControl? {
        switch keyValue {
        case 0x0412: return .home
        case 0x0414: return keyMap.backAction.control
        default: return nil
        }
    }
}
