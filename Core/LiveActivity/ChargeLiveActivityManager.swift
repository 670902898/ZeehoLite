import Foundation

#if canImport(ActivityKit)
import ActivityKit
#endif

/// 充电实时活动（锁屏卡片 + 灵动岛）生命周期管理器
@MainActor
final class ChargeLiveActivityManager: ObservableObject {
    static let shared = ChargeLiveActivityManager()

    @Published private(set) var isRunning = false
    @Published private(set) var lastStatus: String = "未开启"

    private var chargeStartDate: Date?

    private init() {
        syncRunningState()
    }

    func syncRunningState() {
        #if canImport(ActivityKit)
        if #available(iOS 16.2, *) {
            isRunning = !Activity<ChargeActivityAttributes>.activities.isEmpty
            lastStatus = isRunning ? "灵动岛实时活动中" : "未开启"
        }
        #endif
    }

    /// 按当前车辆状态自动开启或刷新充电实时活动
    func sync(with vehicle: Vehicle, estimatedRemainMinutes: Int?, forceStart: Bool = false) async {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else {
            lastStatus = "系统版本低于 iOS 16.2"
            return
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            lastStatus = "请在系统设置中允许 ZeehoLite 开启实时活动"
            return
        }

        let existing = Activity<ChargeActivityAttributes>.activities
        if !vehicle.isCharging && !forceStart {
            if !existing.isEmpty {
                await endAll(finalSoc: vehicle.soc, rangeKm: vehicle.rangeKm)
            }
            chargeStartDate = nil
            return
        }

        if chargeStartDate == nil { chargeStartDate = Date() }

        let state = ChargeActivityAttributes.ContentState(
            title: vehicle.isCharging ? "充电中" : "车况监控",
            symbolName: vehicle.isCharging ? "bolt.fill" : "scooter",
            soc: vehicle.soc,
            powerW: vehicle.powerW,
            voltageV: vehicle.voltage,
            remainMinutes: estimatedRemainMinutes ?? vehicle.expectFullMinutes,
            rangeKm: vehicle.rangeKm,
            startedAt: chargeStartDate
        )
        let content = ActivityContent(state: state, staleDate: Date().addingTimeInterval(900))

        if let active = existing.first {
            await active.update(content)
            isRunning = true
            lastStatus = "已更新实时活动（\(vehicle.soc)%）"
        } else {
            let attrs = ChargeActivityAttributes(vehicleName: vehicle.name, vinSuffix: vehicle.vinSuffix)
            do {
                _ = try Activity.request(attributes: attrs, content: content, pushType: nil)
                isRunning = true
                lastStatus = "已开启灵动岛实时活动"
                DiagnosticsStore.log("LIVE", "充电实时活动已启动（\(vehicle.name) \(vehicle.soc)%）", level: .ok)
            } catch {
                isRunning = false
                lastStatus = "开启实时活动失败：\(error.localizedDescription)"
                DiagnosticsStore.log("LIVE", lastStatus, level: .warn)
            }
        }
        #endif
    }

    func endAll(finalSoc: Int = 100, rangeKm: Int? = nil) async {
        #if canImport(ActivityKit)
        guard #available(iOS 16.2, *) else { return }
        let finalState = ChargeActivityAttributes.ContentState(
            title: "已结束",
            symbolName: "checkmark.circle.fill",
            soc: finalSoc,
            rangeKm: rangeKm
        )
        let content = ActivityContent(state: finalState, staleDate: nil)
        for activity in Activity<ChargeActivityAttributes>.activities {
            await activity.end(content, dismissalPolicy: .default)
        }
        isRunning = false
        lastStatus = "实时活动已结束"
        #endif
    }
}
