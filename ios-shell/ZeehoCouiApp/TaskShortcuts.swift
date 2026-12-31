import AppIntents
import Foundation
import SwiftUI
import ZeehoSystemShared

// MARK: - 后台静默车辆控制与电量续航查询执行器（专供 Apple Watch 快捷指令 / Siri / 表盘按钮，无需解锁打开主 App）

private enum ShortcutVehicleError: Error {
    case noAccount
    case noVehicle
    case unauthorized
    case failed(String)

    var userMessage: String {
        switch self {
        case .noAccount:
            return "还没有已登录账号，请先在手机打开极核面板登录。"
        case .noVehicle:
            return "未找到已绑定车辆，请先在手机打开极核面板刷新车库。"
        case .unauthorized:
            return "登录状态已过期，请打开极核面板重新登录。"
        case .failed(let msg):
            return msg.isEmpty ? "网络请求失败，请稍后重试。" : msg
        }
    }
}

struct VehicleShortcutSnippetPayload: Sendable {
    let title: String
    let subtitle: String
    let badgeText: String
    let badgeTone: Tone
    let vehicleName: String
    let socPercent: Int?
    let rangeKm: Double?
    let rangeLabel: String
    let isCharging: Bool
    let powerW: Double?
    let etaText: String?
    let isLocked: Bool?
    let isSeatClosed: Bool?
    let totalMileageKm: Double?
    let lowSocThreshold: Int
    let footerNote: String

    enum Tone: String, Sendable {
        case good, info, warning, error
    }

    static func errorPayload(title: String, message: String) -> VehicleShortcutSnippetPayload {
        VehicleShortcutSnippetPayload(
            title: title,
            subtitle: message,
            badgeText: "未完成",
            badgeTone: .error,
            vehicleName: "极核面板",
            socPercent: nil,
            rangeKm: nil,
            rangeLabel: "续航",
            isCharging: false,
            powerW: nil,
            etaText: nil,
            isLocked: nil,
            isSeatClosed: nil,
            totalMileageKm: nil,
            lowSocThreshold: 20,
            footerNote: "请在 iPhone 检查网络连接与登录状态"
        )
    }
}

/// 冷启动安全执行器：不依赖主 App UI 是否在前台，直接从 Keychain 读取凭证并直连极核云端完成控车与车况拉取
final class NativeVehicleShortcutRunner {
    static let shared = NativeVehicleShortcutRunner()
    private init() {}

    private struct ResolvedTarget {
        let account: NativeAccount
        let vin: String
        let vehicleName: String
    }

    private func resolveTarget() async -> Result<ResolvedTarget, ShortcutVehicleError> {
        let (snap, _) = NativeAccountStore.shared.loadOrMigrate()
        guard !snap.accounts.isEmpty else { return .failure(.noAccount) }

        ZeehoCloudClient.shared.gatewayConfig = snap.gatewayConfig

        let ownerAcc = snap.accounts.first(where: { $0.id == snap.selectedVehicleOwnerId })
            ?? snap.accounts.first(where: { $0.id == snap.activeAccountId })
            ?? snap.accounts.first
        guard let account = ownerAcc, !account.token.isEmpty else {
            return .failure(.noAccount)
        }

        if !snap.selectedVin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cachedName = (try? SystemSnapshotStore.readCurrent())?.vehicle?.name ?? "AE3 Pro"
            return .success(ResolvedTarget(account: account, vin: snap.selectedVin, vehicleName: cachedName))
        }

        do {
            let list = try await ZeehoCloudClient.shared.fetchVehicles(
                token: account.token,
                userId: account.userId,
                ownerAccountId: account.id
            )
            guard let first = list.first else { return .failure(.noVehicle) }
            var updated = snap
            updated.selectedVin = first.vinNo
            updated.selectedVehicleOwnerId = first.ownerAccountId
            NativeAccountStore.shared.save(updated)
            return .success(ResolvedTarget(account: account, vin: first.vinNo, vehicleName: first.name))
        } catch ZeehoAPIError.unauthorized {
            return .failure(.unauthorized)
        } catch {
            return .failure(.failed(error.localizedDescription))
        }
    }

    /// 实时拉取电量、软件估算续航、充电功率、车锁与座垫状态（无网或超时时优雅回退本地最新缓存）
    func fetchVehicleStatus() async -> (dialog: String, payload: VehicleShortcutSnippetPayload) {
        let targetResult = await resolveTarget()
        guard case .success(let target) = targetResult else {
            let errMsg = (try? targetResult.get()) == nil ? extractError(targetResult).userMessage : "查询失败"
            return (errMsg, .errorPayload(title: "查看电量与续航", message: errMsg))
        }

        let lowThreshold = loadLowSocThreshold()
        let activeAccId = NativeAccountStore.shared.loadOrMigrate().snapshot.activeAccountId

        do {
            guard let detail = try await ZeehoCloudClient.shared.fetchVehicleDetail(
                vin: target.vin,
                token: target.account.token,
                userId: target.account.userId,
                ownerAccountId: target.account.id
            ) else {
                return fallbackCachedStatus(targetName: target.vehicleName, lowThreshold: lowThreshold, reason: "云端暂未返回详情")
            }

            let bat = try? await ZeehoCloudClient.shared.fetchBatteryInfo(
                vin: target.vin,
                token: target.account.token,
                userId: target.account.userId
            )

            let soc = bat?.soc ?? detail.soc
            let socDouble = Double(soc)
            let isCharging = detail.isCharging
            let rawPowerW: Double? = {
                if let p = bat?.powerW, abs(p) > 0.5 { return abs(p) }
                if let p = detail.powerW, abs(p) > 0.5 { return abs(p) }
                if let v = bat?.voltage ?? detail.voltage, let c = bat?.current ?? detail.current, abs(v * c) > 0.5 {
                    return abs(v * c)
                }
                return nil
            }()

            // 在 @MainActor 上使用与主 App 首页完全一致的续航引擎与充电时间校准，并同步更新灵动岛/手表智能叠放
            let computed: (displayRangeKm: Double, rangeLabel: String, etaText: String?) = await MainActor.run {
                let store = BatteryAndRangeStore.shared
                store.preload(for: detail.vinNo, accountId: activeAccId, ownerAccountId: detail.ownerAccountId)
                let prefs = store.preferences(
                    for: detail.vinNo,
                    accountId: activeAccId,
                    ownerAccountId: detail.ownerAccountId
                )
                store.recordObservation(vehicle: detail, battery: bat, liveBms: nil)
                let records = store.records(
                    for: detail.vinNo,
                    accountId: activeAccId,
                    ownerAccountId: detail.ownerAccountId
                )

                let est = ZLinkRangeAndChargeAlgorithms.estimateRange(
                    records: records,
                    cloudTracks: [],
                    currentSoc: socDouble,
                    currentOdometerKm: detail.totalMileageKm,
                    isCharging: isCharging,
                    apiReportedRangeKm: detail.rangeKm,
                    batteryTotalWh: prefs.ratedWh,
                    tireFactor: 1.0
                )

                let displayRangeKm: Double
                let rangeLabel: String
                switch prefs.rangeMode {
                case .vehicle:
                    displayRangeKm = ZLinkRangeAndChargeAlgorithms.round1(detail.rangeKm)
                    rangeLabel = "车机续航"
                case .custom:
                    let usable = ZLinkRangeAndChargeAlgorithms.usableSoc(socDouble)
                    displayRangeKm = ZLinkRangeAndChargeAlgorithms.round1(prefs.customFullRangeKm * usable / 100.0)
                    rangeLabel = "估算续航"
                case .estimated:
                    displayRangeKm = est.remainingKm ?? ZLinkRangeAndChargeAlgorithms.round1(detail.rangeKm)
                    rangeLabel = "软件估算"
                }

                let etaText: String? = {
                    guard isCharging else { return nil }
                    let cal = ZLinkRangeAndChargeAlgorithms.calibrateChargeTime(records: records, batteryTotalWh: prefs.ratedWh)
                    let eta = ZLinkRangeAndChargeAlgorithms.estimateChargeEta(
                        currentSoc: socDouble,
                        currentPowerW: rawPowerW,
                        batteryTotalWh: prefs.ratedWh,
                        calibration: cal,
                        correctionEnabled: prefs.chargeCorrectionEnabled,
                        scale: prefs.chargeTimeScale,
                        fallbackMinutes: detail.expectFullMinutes
                    )
                    return eta.map { "约 \($0.formattedRemaining) 充满 (\($0.formattedFinishClock))" }
                }()

                store.syncWidgetRangePreference(vin: detail.vinNo, prefs: prefs, estimate: est)

                let state = NativeAppState.shared
                if let existing = state.selectedVehicle, existing.vinNo.caseInsensitiveCompare(detail.vinNo) == .orderedSame {
                    state.selectedVehicle = existing.merged(with: detail)
                    if let bat { state.batteryStatus = bat }
                    state.recomputeDerivedMetrics()
                    state.synchronizeWidgetsAndLiveActivity()
                }
                return (displayRangeKm, rangeLabel, etaText)
            }

            let displayRangeKm = computed.displayRangeKm
            let rangeLabel = computed.rangeLabel
            let etaText = computed.etaText

            let lockText = detail.isLocked ? "已关锁" : "未关锁"
            let seatText = (detail.isSeatClosed == false) ? "座垫未锁" : "座垫已锁"
            let rangeSpeak = String(format: "%.1f", displayRangeKm)
            var spoken = "\(detail.name) 当前电量 \(soc)%，\(rangeLabel) \(rangeSpeak) 公里，"
            if isCharging {
                if let w = rawPowerW {
                    spoken += "正在充电 \(Int(w.rounded())) 瓦，"
                } else {
                    spoken += "正在充电，"
                }
                if let etaText {
                    spoken += "\(etaText)，"
                }
            }
            spoken += "\(lockText)，\(seatText)。"

            let timeText = Self.shortClockText(Date())
            let payload = VehicleShortcutSnippetPayload(
                title: detail.name,
                subtitle: isCharging ? (etaText ?? "正在充电") : "\(lockText) · \(seatText)",
                badgeText: isCharging ? "充电中" : (detail.isOnline ? "4G 在线" : "离线"),
                badgeTone: isCharging ? .good : (detail.isOnline ? .info : .warning),
                vehicleName: detail.name,
                socPercent: soc,
                rangeKm: displayRangeKm,
                rangeLabel: rangeLabel,
                isCharging: isCharging,
                powerW: isCharging ? rawPowerW : nil,
                etaText: etaText,
                isLocked: detail.isLocked,
                isSeatClosed: detail.isSeatClosed,
                totalMileageKm: detail.totalMileageKm > 0 ? detail.totalMileageKm : nil,
                lowSocThreshold: lowThreshold,
                footerNote: "实时更新于 \(timeText)"
            )
            return (spoken, payload)
        } catch ZeehoAPIError.unauthorized {
            let msg = ShortcutVehicleError.unauthorized.userMessage
            return (msg, .errorPayload(title: "查看电量与续航", message: msg))
        } catch {
            return fallbackCachedStatus(targetName: target.vehicleName, lowThreshold: lowThreshold, reason: error.localizedDescription)
        }
    }

    /// 后台执行远程控车动作（开座垫 / 远程开锁 / 远程关锁 / 寻车鸣笛）
    func executeControl(
        _ action: ZeehoCloudClient.RemoteControlAction,
        actionTitle: String
    ) async -> (dialog: String, payload: VehicleShortcutSnippetPayload) {
        let targetResult = await resolveTarget()
        guard case .success(let target) = targetResult else {
            let errMsg = extractError(targetResult).userMessage
            return (errMsg, .errorPayload(title: actionTitle, message: errMsg))
        }

        do {
            let cloudMsg = try await ZeehoCloudClient.shared.sendRemoteControl(
                vin: target.vin,
                action: action,
                token: target.account.token,
                userId: target.account.userId
            )
            VehicleNotificationBridge.shared.markLocalControlInitiated(vin: target.vin)

            // 同步乐观状态至主 App、小组件与 Apple Watch 智能叠放
            await MainActor.run {
                let state = NativeAppState.shared
                if var cur = state.selectedVehicle, cur.vinNo.caseInsensitiveCompare(target.vin) == .orderedSame {
                    switch action {
                    case .openSeat:
                        cur.isSeatClosed = false
                    case .unlock:
                        cur.isLocked = false
                    case .lock:
                        cur.isLocked = true
                    case .findHorn, .findFlash:
                        break
                    }
                    state.selectedVehicle = cur
                    state.synchronizeWidgetsAndLiveActivity()
                }
            }

            let cached = (try? SystemSnapshotStore.readCurrent())?.vehicle
            let lowThreshold = loadLowSocThreshold()
            let updatedLock: Bool? = {
                switch action {
                case .unlock: return false
                case .lock: return true
                default: return cached?.lockState.map { $0 == 1 }
                }
            }()
            let updatedSeatClosed: Bool? = {
                if action == .openSeat { return false }
                return cached?.seatState.map { $0 == 1 }
            }()

            let doneDialog: String = {
                switch action {
                case .openSeat: return "\(target.vehicleName) 座垫已打开。"
                case .unlock: return "\(target.vehicleName) 已远程开锁。"
                case .lock: return "\(target.vehicleName) 已远程关锁。"
                case .findHorn: return "\(target.vehicleName) 已触发寻车鸣笛。"
                case .findFlash: return "\(target.vehicleName) 已触发闪灯寻车。"
                }
            }()

            let payload = VehicleShortcutSnippetPayload(
                title: actionTitle,
                subtitle: cloudMsg.isEmpty ? doneDialog : cloudMsg,
                badgeText: "已发送",
                badgeTone: .good,
                vehicleName: target.vehicleName,
                socPercent: cached?.socPercent.map { Int($0.rounded()) },
                rangeKm: cached?.rangeKm,
                rangeLabel: "参考续航",
                isCharging: cached?.charging == true,
                powerW: (cached?.charging == true) ? cached?.power.map(abs) : nil,
                etaText: nil,
                isLocked: updatedLock,
                isSeatClosed: updatedSeatClosed,
                totalMileageKm: cached?.totalMileKm,
                lowSocThreshold: lowThreshold,
                footerNote: "4G 控车指令已送达 · \(Self.shortClockText(Date()))"
            )
            return (doneDialog, payload)
        } catch ZeehoAPIError.unauthorized {
            let msg = ShortcutVehicleError.unauthorized.userMessage
            return (msg, .errorPayload(title: actionTitle, message: msg))
        } catch {
            let msg = error.localizedDescription
            return ("\(actionTitle)失败：\(msg)", .errorPayload(title: actionTitle, message: msg))
        }
    }

    /// 自动读取当前车锁状态并执行一键切换（已锁 → 开锁；未锁 → 关锁），专供 Apple Watch 单键表盘/操作按钮
    func executeToggleLock() async -> (dialog: String, payload: VehicleShortcutSnippetPayload) {
        let targetResult = await resolveTarget()
        guard case .success(let target) = targetResult else {
            let errMsg = extractError(targetResult).userMessage
            return (errMsg, .errorPayload(title: "开关车锁", message: errMsg))
        }

        let isCurrentlyLocked: Bool
        if let detail = try? await ZeehoCloudClient.shared.fetchVehicleDetail(
            vin: target.vin,
            token: target.account.token,
            userId: target.account.userId,
            ownerAccountId: target.account.id
        ) {
            isCurrentlyLocked = detail.isLocked
        } else if let cachedLock = (try? SystemSnapshotStore.readCurrent())?.vehicle?.lockState {
            isCurrentlyLocked = (cachedLock == 1)
        } else {
            isCurrentlyLocked = true
        }

        if isCurrentlyLocked {
            return await executeControl(.unlock, actionTitle: "远程开锁")
        } else {
            return await executeControl(.lock, actionTitle: "远程关锁")
        }
    }

    private func fallbackCachedStatus(
        targetName: String,
        lowThreshold: Int,
        reason: String
    ) -> (dialog: String, payload: VehicleShortcutSnippetPayload) {
        if let snap = try? SystemSnapshotStore.readCurrent(), let v = snap.vehicle, let soc = v.socPercent {
            let socInt = Int(soc.rounded())
            let rng = v.rangeKm ?? 0
            let lockBool = v.lockState.map { $0 == 1 }
            let seatBool = v.seatState.map { $0 == 1 }
            let isChg = v.charging == true
            let lockText = lockBool == true ? "已关锁" : (lockBool == false ? "未关锁" : "锁态未知")
            let seatText = seatBool == false ? "座垫未锁" : "座垫已锁"
            let dialog = "\(v.name ?? targetName) 最近同步电量 \(socInt)%，续航 \(String(format: "%.1f", rng)) 公里，\(lockText)，\(seatText)（当前为离线缓存）。"
            let payload = VehicleShortcutSnippetPayload(
                title: v.name ?? targetName,
                subtitle: "\(lockText) · \(seatText)",
                badgeText: "缓存数据",
                badgeTone: .warning,
                vehicleName: v.name ?? targetName,
                socPercent: socInt,
                rangeKm: rng > 0 ? rng : nil,
                rangeLabel: "估算续航",
                isCharging: isChg,
                powerW: isChg ? v.power.map(abs) : nil,
                etaText: nil,
                isLocked: lockBool,
                isSeatClosed: seatBool,
                totalMileageKm: v.totalMileKm,
                lowSocThreshold: lowThreshold,
                footerNote: "实时刷新失败，展示最近同步缓存"
            )
            return (dialog, payload)
        }
        return ("查询失败：\(reason)", .errorPayload(title: "查看电量与续航", message: reason))
    }

    private func loadLowSocThreshold() -> Int {
        if let data = UserDefaults.standard.data(forKey: "zeehocoui.native.surface_prefs.v1"),
           let prefs = try? JSONDecoder().decode(SystemSurfacePreferences.self, from: data) {
            return max(5, min(50, prefs.lowSocThreshold))
        }
        return 20
    }

    private func extractError(_ res: Result<ResolvedTarget, ShortcutVehicleError>) -> ShortcutVehicleError {
        if case .failure(let err) = res { return err }
        return .failed("未知错误")
    }

    private static func shortClockText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: date)
    }
}

// MARK: - Apple Watch & Siri 通用结果卡片（适配手表窄屏与 iPhone 顶部横幅）

@available(iOS 16.0, *)
struct VehicleShortcutSnippetView: View {
    let payload: VehicleShortcutSnippetPayload

    private var badgeColor: Color {
        switch payload.badgeTone {
        case .good: return .green
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    private var socColor: Color {
        guard let soc = payload.socPercent else { return .primary }
        if payload.isCharging { return .green }
        return soc <= payload.lowSocThreshold ? .red : .green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(payload.title)
                    .font(.headline.weight(.bold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(payload.badgeText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(badgeColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(badgeColor.opacity(0.16), in: Capsule())
            }

            if payload.socPercent != nil || payload.rangeKm != nil {
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    if let soc = payload.socPercent {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 2) {
                                if payload.isCharging {
                                    Image(systemName: "bolt.fill")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(.green)
                                }
                                Text("\(soc)")
                                    .font(.system(size: 30, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(socColor)
                                Text("%")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(socColor.opacity(0.85))
                            }
                            Text(payload.isCharging ? "充电中" : "当前电量")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 4)

                    if let rng = payload.rangeKm {
                        VStack(alignment: .trailing, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 2) {
                                Text(String(format: "%.1f", rng))
                                    .font(.system(size: 26, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.blue)
                                Text("km")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.blue.opacity(0.85))
                            }
                            Text(payload.rangeLabel)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if payload.isCharging, let w = payload.powerW {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.circle.fill")
                        .foregroundStyle(.blue)
                    Text("实时功率 \(Int(w.rounded())) W")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.blue)
                    if let eta = payload.etaText {
                        Text("· \(eta)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } else if !payload.subtitle.isEmpty {
                Text(payload.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if payload.isLocked != nil || payload.isSeatClosed != nil {
                HStack(spacing: 6) {
                    if let locked = payload.isLocked {
                        statusPill(
                            text: locked ? "已关锁" : "未关锁",
                            color: locked ? .green : .blue
                        )
                    }
                    if let seatClosed = payload.isSeatClosed {
                        statusPill(
                            text: seatClosed ? "座垫已锁" : "座垫未锁",
                            color: seatClosed ? .green : .red
                        )
                    }
                    Spacer(minLength: 0)
                }
            }

            Text(payload.footerNote)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(14)
    }

    private func statusPill(text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
    }
}

// MARK: - 1. 查看电量与续航（Apple Watch / Siri / 快捷指令）

@available(iOS 16.0, *)
struct CheckVehicleBatteryIntent: AppIntent {
    static var title: LocalizedStringResource = "查看电量与续航"
    static var description: IntentDescription = IntentDescription("实时查询极核车辆当前电量百分比、估算续航、充电功率及车锁和座垫状态，支持在 Apple Watch 和 Siri 中直接运行。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let outcome = await NativeVehicleShortcutRunner.shared.fetchVehicleStatus()
        return .result(
            dialog: IntentDialog(stringLiteral: outcome.dialog),
            view: VehicleShortcutSnippetView(payload: outcome.payload)
        )
    }
}

// MARK: - 2. 打开座垫 / 座桶

@available(iOS 16.0, *)
struct OpenVehicleSeatIntent: AppIntent {
    static var title: LocalizedStringResource = "打开座垫"
    static var description: IntentDescription = IntentDescription("通过 4G 云端远程打开极核车辆座垫（座桶），无需掏出手机，支持 Apple Watch 一键操作。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let outcome = await NativeVehicleShortcutRunner.shared.executeControl(.openSeat, actionTitle: "打开座垫")
        return .result(
            dialog: IntentDialog(stringLiteral: outcome.dialog),
            view: VehicleShortcutSnippetView(payload: outcome.payload)
        )
    }
}

// MARK: - 3. 一键切换开关锁（推荐放 Apple Watch 表盘按钮或 Ultra 操作按钮）

@available(iOS 16.0, *)
struct ToggleVehicleLockIntent: AppIntent {
    static var title: LocalizedStringResource = "开关车锁"
    static var description: IntentDescription = IntentDescription("自动判断车辆当前锁车状态并切换开锁或关锁，适合绑在 Apple Watch 表盘或操作按钮上。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let outcome = await NativeVehicleShortcutRunner.shared.executeToggleLock()
        return .result(
            dialog: IntentDialog(stringLiteral: outcome.dialog),
            view: VehicleShortcutSnippetView(payload: outcome.payload)
        )
    }
}

// MARK: - 4. 远程开锁

@available(iOS 16.0, *)
struct UnlockVehicleIntent: AppIntent {
    static var title: LocalizedStringResource = "远程开锁"
    static var description: IntentDescription = IntentDescription("通过 4G 云端远程解锁极核车辆，支持 Apple Watch 和 Siri 直接调用。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let outcome = await NativeVehicleShortcutRunner.shared.executeControl(.unlock, actionTitle: "远程开锁")
        return .result(
            dialog: IntentDialog(stringLiteral: outcome.dialog),
            view: VehicleShortcutSnippetView(payload: outcome.payload)
        )
    }
}

// MARK: - 5. 远程关锁

@available(iOS 16.0, *)
struct LockVehicleIntent: AppIntent {
    static var title: LocalizedStringResource = "远程关锁"
    static var description: IntentDescription = IntentDescription("通过 4G 云端远程给极核车辆上锁，支持 Apple Watch 和 Siri 直接调用。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let outcome = await NativeVehicleShortcutRunner.shared.executeControl(.lock, actionTitle: "远程关锁")
        return .result(
            dialog: IntentDialog(stringLiteral: outcome.dialog),
            view: VehicleShortcutSnippetView(payload: outcome.payload)
        )
    }
}

// MARK: - 6. 寻车鸣笛

@available(iOS 16.0, *)
struct FindVehicleHornIntent: AppIntent {
    static var title: LocalizedStringResource = "寻车鸣笛"
    static var description: IntentDescription = IntentDescription("通过 4G 云端触发极核车辆鸣笛寻车，支持 Apple Watch 和 Siri 直接调用。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog & ShowsSnippetView {
        let outcome = await NativeVehicleShortcutRunner.shared.executeControl(.findHorn, actionTitle: "寻车鸣笛")
        return .result(
            dialog: IntentDialog(stringLiteral: outcome.dialog),
            view: VehicleShortcutSnippetView(payload: outcome.payload)
        )
    }
}

// MARK: - 7. 每日签到与盲盒任务

/// 快捷指令：一键跑今日任务（签到 + 可领取的 30 天盲盒）。
/// 复用应用内同一套「准备写入 → 确认」票据，不绕过身份/车辆校验。
@available(iOS 16.0, *)
struct RunDailyTasksIntent: AppIntent {
    static var title: LocalizedStringResource = "运行今日任务"
    static var description: IntentDescription = IntentDescription("签到，并在服务端判定可领取时领取 30 天盲盒。")
    static var openAppWhenRun: Bool = false

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let code: String
        do {
            code = try await NativeDailyTaskRunner.shared.runDaily()
        } catch {
            code = "SHORTCUT_FAILED"
        }
        return .result(dialog: IntentDialog(stringLiteral: Self.message(for: code)))
    }

    static func message(for code: String) -> String {
        let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        if code.hasPrefix("SIGNED") {
            if code.contains("PRIZE") {
                return zh ? "已签到，并领取了本期盲盒。" : "Checked in and claimed this period's reward."
            }
            return zh ? "今日已签到。" : "Checked in for today."
        }
        switch code {
        case "ALREADY": return zh ? "今日已经签过到了。" : "Already checked in today."
        case "NO_ACCOUNT": return zh ? "还没有可用账号，请先打开应用登录。" : "No account available. Open the app and sign in first."
        case "AUTH": return zh ? "登录已过期，请打开应用重新登录。" : "Session expired. Open the app to sign in again."
        default: return zh ? "任务未完成（\(code)），请打开应用查看。" : "Tasks did not finish (\(code)). Open the app for details."
        }
    }
}

/// 应用内唯一的 `AppShortcutsProvider`（装完即自动同步到 iPhone 与 Apple Watch「快捷指令」App 及 Siri）。
/// iOS 每个 App 只允许一个 provider（多个会报
/// "Only 1 'AppIntents.AppShortcutsProvider' conformance is allowed per app"）。
@available(iOS 16.0, *)
struct CouiAppShortcuts: AppShortcutsProvider {
    // appShortcuts 使用 AppShortcutsBuilder 结果构建器：每行一个 AppShortcut 表达式，
    // 不能写成数组字面量（否则报 cannot convert '[AppShortcut]' to 'AppShortcut'）。
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CheckVehicleBatteryIntent(),
            phrases: [
                "用 \(.applicationName) 查电量",
                "用 \(.applicationName) 看续航",
                "用 \(.applicationName) 查车况",
            ],
            shortTitle: "电量续航",
            systemImageName: "battery.100percent.bolt"
        )
        AppShortcut(
            intent: OpenVehicleSeatIntent(),
            phrases: [
                "用 \(.applicationName) 开座垫",
                "用 \(.applicationName) 开座桶",
                "用 \(.applicationName) 打开座垫",
            ],
            shortTitle: "开座垫",
            systemImageName: "archivebox.fill"
        )
        AppShortcut(
            intent: ToggleVehicleLockIntent(),
            phrases: [
                "用 \(.applicationName) 开关锁",
                "用 \(.applicationName) 切换车锁",
            ],
            shortTitle: "开关锁",
            systemImageName: "lock.open.fill"
        )
        AppShortcut(
            intent: UnlockVehicleIntent(),
            phrases: [
                "用 \(.applicationName) 开锁",
                "用 \(.applicationName) 解锁车辆",
            ],
            shortTitle: "远程开锁",
            systemImageName: "lock.open"
        )
        AppShortcut(
            intent: LockVehicleIntent(),
            phrases: [
                "用 \(.applicationName) 关锁",
                "用 \(.applicationName) 锁车",
            ],
            shortTitle: "远程关锁",
            systemImageName: "lock.fill"
        )
        AppShortcut(
            intent: FindVehicleHornIntent(),
            phrases: [
                "用 \(.applicationName) 寻车",
                "用 \(.applicationName) 鸣笛寻车",
            ],
            shortTitle: "寻车鸣笛",
            systemImageName: "speaker.wave.3.fill"
        )
        AppShortcut(
            intent: RunDailyTasksIntent(),
            phrases: [
                "用 \(.applicationName) 跑今日任务",
                "用 \(.applicationName) 签到",
                "Run daily tasks in \(.applicationName)",
            ],
            shortTitle: "今日任务",
            systemImageName: "checkmark.circle"
        )
    }
}
