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

// MARK: - 极核 AE3 Pro 左车把物理按键映射与手势状态机（OK + BACK + 四向独立方向键 ▲▼◀▶，非滚轮）

enum ZeehoHandlebarKeyEvent: Equatable {
    case pxcButton(code: Int, type: Int)
    case systemKey(keyValue: Int16)
    case switchFront
}

enum ZeehoHandlebarButtonAction: String, CaseIterable, Codable, Identifiable {
    case none
    case select
    case back
    case home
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
        case .select: return "确认 / 选择"
        case .back: return "返回上一级"
        case .home: return "CarPlay 主页"
        case .knobPrevious: return "上一项 / 焦点上移"
        case .knobNext: return "下一项 / 焦点下移"
        case .previous: return "上一曲"
        case .next: return "下一曲"
        case .playPause: return "播放 / 暂停音乐"
        case .siri: return "唤醒 Siri"
        case .hookSwitch: return "接听 / 挂断电话"
        }
    }

    var shortLabel: String {
        switch self {
        case .none: return "关闭"
        case .select: return "确认"
        case .back: return "返回"
        case .home: return "主页"
        case .knobPrevious: return "上一项"
        case .knobNext: return "下一项"
        case .previous: return "上一曲"
        case .next: return "下一曲"
        case .playPause: return "播放/暂停"
        case .siri: return "Siri"
        case .hookSwitch: return "通话"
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

/// 极核 AE3 Pro 左车把 6 键可调映射（左上 OK、左下 BACK、中间四向独立方向键 ▲ ▼ ◀ ▶）
struct ZeehoHandlebarKeyMap: Equatable, Codable {
    private static let storageKey = "zeehocoui.carplay.ae3pro_handlebar_keymap.v2"

    var okShort: ZeehoHandlebarButtonAction = .select
    var okDouble: ZeehoHandlebarButtonAction = .playPause
    var okLong: ZeehoHandlebarButtonAction = .home
    var backShort: ZeehoHandlebarButtonAction = .back
    var backLong: ZeehoHandlebarButtonAction = .siri
    var upAction: ZeehoHandlebarButtonAction = .knobPrevious
    var downAction: ZeehoHandlebarButtonAction = .knobNext
    var leftAction: ZeehoHandlebarButtonAction = .previous
    var rightAction: ZeehoHandlebarButtonAction = .next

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

/// 极核 AE3 Pro（PXC / CarbitLink）左车把物理按键翻译器：
/// - `OK` 键 (`0x1070` / `0x1060`)：独立支持短按 / 双击(0.28s) / 长按(0.45s)
/// - `BACK` 键 (`0x0414` / `0x1020` / `0x2012`)：短按 / 长按(0.50s)，带 0.55s 系统键回声抑制
/// - `▲` 上键 (`0x1050`) / `▼` 下键 (`0x1051`) / `◀` 左键 (`0x1052` / `0x1042`) / `▶` 右键 (`0x1053` / `0x1041`)：独立四向按压，映射到焦点切换时支持 0.40s 长按连发
final class ZeehoHandlebarKeyTranslator {
    private let queue = DispatchQueue(label: "io.github.Tam.zeehocoui.handlebar-keys")
    private var keyMap: ZeehoHandlebarKeyMap
    private let echoWindow: TimeInterval = 0.55
    private let onControl: ((CarPlayControl) -> Void)?
    private let onLog: ((String) -> Void)?

    private var pendingSystemKeyEcho: (key: Int16, at: TimeInterval)?
    private var pendingSwitchFrontEcho: TimeInterval?

    private var heldRepeatCode: Int?
    private var repeatTimer: DispatchSourceTimer?
    private var repeatCount = 0

    // OK 键短按 / 双击 / 长按状态机
    private var okDown = false
    private var okLongFired = false
    private var okLongWork: DispatchWorkItem?
    private var okSingleTapWork: DispatchWorkItem?

    // BACK 键短按 / 长按状态机
    private var backDown = false
    private var backLongFired = false
    private var backLongWork: DispatchWorkItem?

    // 兼容部分固件上报的 0x1030 快捷按键状态机
    private var auxDown = false
    private var auxLongFired = false
    private var auxLongWork: DispatchWorkItem?

    private static let repeatDelay: TimeInterval = 0.40
    private static let repeatInterval: TimeInterval = 0.15
    private static let maximumRepeatCount = 30
    private static let okLongDelay: TimeInterval = 0.45
    private static let backLongDelay: TimeInterval = 0.50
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
        okLongWork?.cancel()
        okLongWork = nil
        okSingleTapWork?.cancel()
        okSingleTapWork = nil
        backLongWork?.cancel()
        backLongWork = nil
        auxLongWork?.cancel()
        auxLongWork = nil
    }

    private func resetState() {
        stopRepeatTimer()
        okDown = false
        okLongFired = false
        okLongWork?.cancel()
        okLongWork = nil
        okSingleTapWork?.cancel()
        okSingleTapWork = nil
        backDown = false
        backLongFired = false
        backLongWork?.cancel()
        backLongWork = nil
        auxDown = false
        auxLongFired = false
        auxLongWork?.cancel()
        auxLongWork = nil
        pendingSystemKeyEcho = nil
        pendingSwitchFrontEcho = nil
    }

    private func process(_ event: ZeehoHandlebarKeyEvent, now: TimeInterval) {
        switch event {
        case let .pxcButton(code, type):
            handlePXCButton(code: code, type: type)

        case let .systemKey(keyValue):
            let hexValue = String(format: "0x%04X", UInt16(bitPattern: keyValue))
            if keyValue == 0x0414 && backDown {
                return
            }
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
        // 1. OK 确认键（支持短按 / 双击 / 长按）
        if code == 0x1070 || code == 0x1060 {
            handleOkButton(code: code, type: type)
            return
        }

        // 2. BACK 返回键（支持短按 / 长按）
        if code == 0x0414 || code == 0x1020 || code == 0x2012 {
            handleBackButton(code: code, type: type)
            return
        }

        // 3. 兼容部分固件上报的 0x1030 快捷按键
        if code == 0x1030 {
            handleAuxButton(type: type)
            return
        }

        let hexCode = String(format: "0x%04X", code)
        if type == 0 {
            if heldRepeatCode == code { stopRepeatTimer() }
            return
        }

        guard type == 2 || type == 1 else { return }

        // 4. 四向独立方向键（▲ ▼ ◀ ▶）
        if let dirName = dpadName(for: code) {
            guard let mapped = mapPXCButton(code) else {
                onLog?("车把\(dirName) (\(hexCode)) → 无动作")
                return
            }
            onLog?("车把\(dirName) (\(hexCode)) → \(mapped.title)")
            onControl?(mapped)
            if mapped == .knobPrevious || mapped == .knobNext {
                startRepeatTimer(code: code, control: mapped)
            }
            return
        }

        if let mapped = mapPXCButton(code) {
            onLog?("车把按键 \(hexCode) → \(mapped.title)")
            onControl?(mapped)
        } else {
            onLog?("车把按键 \(hexCode)（未映射）")
        }
    }

    private func dpadName(for code: Int) -> String? {
        switch code {
        case 0x1050, 0x1090: return "▲ 上键"
        case 0x1051, 0x1091: return "▼ 下键"
        case 0x1052, 0x1042: return "◀ 左键"
        case 0x1053, 0x1041: return "▶ 右键"
        default: return nil
        }
    }

    private func handleOkButton(code: Int, type: Int) {
        let hexCode = String(format: "0x%04X", code)
        if type == 0 {
            okLongWork?.cancel()
            okLongWork = nil
            guard okDown else { return }
            okDown = false
            if okLongFired {
                okLongFired = false
                return
            }

            guard keyMap.okDouble.control != nil else {
                if let shortControl = keyMap.okShort.control {
                    onLog?("车把 OK 键短按 (\(hexCode)) → \(shortControl.title)")
                    onControl?(shortControl)
                }
                return
            }

            okSingleTapWork?.cancel()
            let singleTap = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.okSingleTapWork = nil
                if let shortControl = self.keyMap.okShort.control {
                    self.onLog?("车把 OK 键短按 (\(hexCode)) → \(shortControl.title)")
                    self.onControl?(shortControl)
                }
            }
            okSingleTapWork = singleTap
            queue.asyncAfter(deadline: .now() + Self.doubleTapWindow, execute: singleTap)
            return
        }

        guard type == 2 || type == 1 else { return }
        guard !okDown else { return }
        okDown = true

        if let pendingSingleTap = okSingleTapWork,
           let doubleControl = keyMap.okDouble.control {
            pendingSingleTap.cancel()
            okSingleTapWork = nil
            okLongFired = true
            onLog?("车把 OK 键双击 (\(hexCode)) → \(doubleControl.title)")
            onControl?(doubleControl)
            return
        }

        okLongFired = false
        okLongWork?.cancel()
        if keyMap.okLong.control != nil {
            let longPress = DispatchWorkItem { [weak self] in
                guard let self, self.okDown else { return }
                self.okLongFired = true
                self.okLongWork = nil
                if let longControl = self.keyMap.okLong.control {
                    self.onLog?("车把 OK 键长按 (\(hexCode)) → \(longControl.title)")
                    self.onControl?(longControl)
                }
            }
            okLongWork = longPress
            queue.asyncAfter(deadline: .now() + Self.okLongDelay, execute: longPress)
        }
    }

    private func handleBackButton(code: Int, type: Int) {
        let hexCode = String(format: "0x%04X", code)
        if type == 0 {
            backLongWork?.cancel()
            backLongWork = nil
            guard backDown else { return }
            backDown = false
            if backLongFired {
                backLongFired = false
                return
            }
            if let shortControl = keyMap.backShort.control {
                onLog?("车把 BACK 键短按 (\(hexCode)) → \(shortControl.title)")
                onControl?(shortControl)
            }
            return
        }

        guard type == 2 || type == 1 else { return }
        guard !backDown else { return }
        backDown = true
        backLongFired = false
        backLongWork?.cancel()

        if keyMap.backLong.control != nil {
            let longPress = DispatchWorkItem { [weak self] in
                guard let self, self.backDown else { return }
                self.backLongFired = true
                self.backLongWork = nil
                if let longControl = self.keyMap.backLong.control {
                    self.onLog?("车把 BACK 键长按 (\(hexCode)) → \(longControl.title)")
                    self.onControl?(longControl)
                }
            }
            backLongWork = longPress
            queue.asyncAfter(deadline: .now() + Self.backLongDelay, execute: longPress)
        }
    }

    private func handleAuxButton(type: Int) {
        if type == 0 {
            auxLongWork?.cancel()
            auxLongWork = nil
            guard auxDown else { return }
            auxDown = false
            if auxLongFired {
                auxLongFired = false
                return
            }
            let target = keyMap.okLong.control ?? .home
            onLog?("车把快捷键 (0x1030) 短按 → \(target.title)")
            onControl?(target)
            return
        }

        guard type == 2 || type == 1 else { return }
        guard !auxDown else { return }
        auxDown = true
        auxLongFired = false
        auxLongWork?.cancel()
        let longPress = DispatchWorkItem { [weak self] in
            guard let self, self.auxDown else { return }
            self.auxLongFired = true
            self.auxLongWork = nil
            let target = self.keyMap.backLong.control ?? .siri
            self.onLog?("车把快捷键 (0x1030) 长按 → \(target.title)")
            self.onControl?(target)
        }
        auxLongWork = longPress
        queue.asyncAfter(deadline: .now() + Self.okLongDelay, execute: longPress)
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
        case 0x1050, 0x1090: return keyMap.upAction.control
        case 0x1051, 0x1091: return keyMap.downAction.control
        case 0x1052, 0x1042: return keyMap.leftAction.control
        case 0x1053, 0x1041: return keyMap.rightAction.control
        case 0x1070, 0x1060: return keyMap.okShort.control
        case 0x0414, 0x1020, 0x2012: return keyMap.backShort.control
        case 0x0412, 0x1010, 0x1040, 0x1080: return .home
        case 0x1043, 0x1047: return .playPause
        case 0x1092, 0x10A2: return .hookSwitch
        default: return nil
        }
    }

    private func mapSystemKey(_ keyValue: Int16) -> CarPlayControl? {
        switch keyValue {
        case 0x0412: return .home
        case 0x0414: return keyMap.backShort.control
        default: return nil
        }
    }
}
