import ActivityKit
import Foundation
import SwiftUI
import WidgetKit
import ZeehoSystemShared

@available(iOS 16.1, *)
private struct LiveActivityPresentation {
    let context: ActivityViewContext<ZeehoActivityAttributes>
    let date: Date

    var snapshot: SystemSnapshot? {
        // Activity payload 也验证真实 shared graph 与匿名 owner；不可展示失配的另一辆车。
        try? context.state.snapshot.validated(expectedOwner: context.attributes.owner, now: date)
    }
    var kind: ZeehoActivityKind { context.attributes.kind }
    var systemIsStale: Bool {
        if #available(iOS 16.2, *) { return context.isStale }
        return false
    }
    var vehicle: WidgetVehiclePresentation {
        // 锁屏/灵动岛只展示最后一次同步到的值：界面已经写了「最后更新」时间，
        // 用户能自己判断新旧；把电量/充电状态抹成「—」反而丢掉了有用信息。
        // 时间窗与桌面小组件对齐 30 分钟口径（WidgetFreshness.maxAgeSeconds）。
        var value = WidgetVehiclePresentation(snapshot: snapshot, date: date, requiresRefresh: systemIsStale)
        value.keepsLastKnown = true
        value.freshWindow = WidgetFreshness.maxAgeSeconds
        return value
    }
    var ride: SystemRideSnapshot? { snapshot?.ride }
    var isGauge: Bool { kind == .gauge }
    var speedDisplay: Bool { kind == .ride || isGauge }
    var available: Bool { isGauge ? snapshot?.gauge != nil : kind == .ride ? ride != nil : snapshot?.vehicle != nil }
    var isStale: Bool {
        guard let snapshot = snapshot else { return false }
        if systemIsStale || snapshot.isStale(at: date) { return true }
        if isGauge { return snapshot.gauge?.visibleSpeedKph(at: date) == nil }
        if kind == .ride, let ride = ride {
            let stateFresh = SystemSnapshotFreshness.isFresh(ride.updatedAt, at: date,
                maxAgeSeconds: SystemSnapshotFreshness.rideSpeedMaxAgeSeconds)
            return !stateFresh || (ride.speedKph != nil && ride.visibleSpeedKph(at: date) == nil)
        }
        return vehicle.isStale
    }
    var name: String { snapshot?.vehicle?.name ?? WidgetStrings.vehicle }
    var updatedAt: Int64? {
        snapshot.flatMap { SystemActivityPolicy.latestSourceAt($0, kind: kind, at: date) }
    }
    var accessibilityText: Text {
        Text("\(status) \(primaryLabel) \(primaryText), ") + WidgetSyncAge.text(updatedAt)
    }
    // 车速/时长同样给最后已知的原始值：过期只由下面的「最后更新」时间体现，
    // 不再用 visibleSpeedKph 的 10 秒窗口把锁屏读数抹成「—」。
    var speed: Double? {
        isGauge ? snapshot?.gauge?.speedKph : ride?.speedKph
    }
    var elapsedText: String { WidgetValueText.elapsed(ride?.elapsedSeconds) }
    var chargeProgress: Double? { kind == .charging ? vehicle.chargeProgress : nil }
    // 固定最后一次确认的时长；停更后系统不再把未知的充电进度继续走表。
    var chargeElapsedText: String? {
        guard kind == .charging, let snapshot = snapshot,
              let seconds = SystemActivityPolicy.confirmedChargeElapsed(snapshot: snapshot,
                  startedAt: context.state.chargeStartedAt) else { return nil }
        return WidgetValueText.elapsed(seconds)
    }
    var primaryText: String {
        speedDisplay ? WidgetValueText.speed(speed) : WidgetValueText.percent(vehicle.soc)
    }
    var primaryLabel: String { speedDisplay ? WidgetStrings.speed : WidgetStrings.soc }
    /// 灵动岛专用高对比语义色（黑底灵动岛清晰醒目）
    static let islandGreen = Color(red: 0.22, green: 0.86, blue: 0.48)
    static let islandRed = Color(red: 1.00, green: 0.30, blue: 0.28)
    static let islandBlue = Color(red: 0.30, green: 0.70, blue: 1.00)

    var isChargingActive: Bool {
        kind == .charging || vehicle.charging == true
    }

    var lowSocThreshold: Double {
        Double(snapshot?.vehicle?.lowSocThreshold ?? 20)
    }

    var isLowBattery: Bool {
        guard !isChargingActive, let soc = vehicle.soc else { return false }
        return soc <= lowSocThreshold
    }

    var lockState: Int? { snapshot?.vehicle?.lockState }
    var seatState: Int? { snapshot?.vehicle?.seatState }

    var rangeTextParts: (value: String, unit: String) {
        if let v = snapshot?.vehicle, let rng = v.rangeKm ?? v.visibleRange(at: date), rng.isFinite {
            return (String(format: "%.1f", rng), "km")
        }
        return ("--", "km")
    }

    var chargingPowerText: String? {
        guard isChargingActive, let v = snapshot?.vehicle else { return nil }
        let rate = v.dualDisplay == true ? 2.0 : 1.0
        if let rawPower = v.power ?? v.visiblePower(at: date), rawPower.isFinite, abs(rawPower) > 0.5 {
            return String(format: "%.0fW", abs(rawPower * rate))
        }
        if let volt = v.voltage ?? v.visibleVoltage(at: date),
           let curr = v.current ?? v.visibleCurrent(at: date),
           volt.isFinite, curr.isFinite, abs(volt * curr) > 0.5 {
            return String(format: "%.0fW", abs(volt * curr * rate))
        }
        return nil
    }

    var socTintColor: Color {
        if isChargingActive { return Self.islandGreen }
        return isLowBattery ? Self.islandRed : Self.islandGreen
    }

    var compactLeadingParts: (value: String, unit: String) {
        guard !speedDisplay else { return (primaryText, "") }
        if let soc = vehicle.soc, soc.isFinite {
            return (String(format: "%.0f", soc), "%")
        }
        let stat = WidgetStatValue.resolve(context.state.compactLeading ?? .soc, vehicle: snapshot?.vehicle, date: date)
        return (stat.value, stat.unit)
    }

    var compactTrailingParts: (value: String, unit: String) {
        guard !speedDisplay else { return (elapsedText, "") }
        if isChargingActive {
            // 充电时右边固定展示 W 数（对齐 Z-Link：如 720 W；若云端未直报 power 则用 V×I 兜底）
            if let v = snapshot?.vehicle {
                let rate = v.dualDisplay == true ? 2.0 : 1.0
                if let rawPower = v.power ?? v.visiblePower(at: date), rawPower.isFinite, abs(rawPower) > 0.5 {
                    return (String(format: "%.0f", abs(rawPower * rate)), "W")
                }
                if let volt = v.voltage ?? v.visibleVoltage(at: date),
                   let curr = v.current ?? v.visibleCurrent(at: date),
                   volt.isFinite, curr.isFinite, abs(volt * curr) > 0.5 {
                    return (String(format: "%.0f", abs(volt * curr * rate)), "W")
                }
            }
            return ("--", "W")
        }
        // 未充电时右边展示与首页同步的续航（如 48.6 km）
        if let v = snapshot?.vehicle, let rng = v.rangeKm ?? v.visibleRange(at: date), rng.isFinite {
            return (String(format: "%.1f", rng), "km")
        }
        let stat = WidgetStatValue.resolve(context.state.compactTrailing ?? .range, vehicle: snapshot?.vehicle, date: date)
        return (stat.value, stat.unit)
    }
    var activityStats: [WidgetStatValue] {
        // 锁屏卡片顶部已大号展示当前电量；默认充电统计自动过滤重复的 .soc 并优先补齐实用遥测
        let rawFields = context.state.stats ?? (kind == .charging ? [.voltage, .current, .power, .range, .total, .charged] : [.range, .voltage, .total])
        let deduped = rawFields.filter { $0 != .soc }
        let chosen = deduped.isEmpty ? rawFields : deduped
        return chosen.prefix(6).map { WidgetStatValue.resolve($0, vehicle: snapshot?.vehicle, date: date) }
    }
    var icon: String {
        guard available else { return "questionmark.circle" }
        // 过期不再换感叹号：图标只表达业务形态，时间新旧交给「最后更新」那一行。
        if isGauge { return "speedometer" }
        if kind == .ride {
            switch ride?.state {
            case .recording?: return "bicycle"
            case .paused?: return "pause.fill"
            case .interrupted?: return "exclamationmark.circle"
            case .ended?: return "checkmark.circle"
            default: return "clock"
            }
        }
        return WidgetValueText.batterySymbol(soc: vehicle.soc, charging: vehicle.charging)
    }
    var status: String {
        guard available else { return WidgetStrings.activityUnavailable }
        // 状态文案始终是真实业务状态；过期由「最后更新」行体现，不换成「数据已过期」。
        if isGauge { return WidgetStrings.nativeGauge }
        if kind == .ride {
            switch ride?.state {
            case .waiting?: return WidgetStrings.rideWaiting
            case .recording?: return WidgetStrings.rideRecording
            case .paused?: return WidgetStrings.ridePaused
            case .interrupted?: return WidgetStrings.rideInterrupted
            case .ended?: return WidgetStrings.rideEnded
            default: return WidgetStrings.unknown
            }
        }
        return WidgetValueText.charging(vehicle.charging)
    }
}

@available(iOS 16.1, *)
private struct LiveActivityBanner: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>
    private var presentation: LiveActivityPresentation {
        LiveActivityPresentation(context: context, date: Date())
    }

    var body: some View {
        let presentation = self.presentation
        let stats = Array(presentation.activityStats.prefix(6))
        let columnsCount = stats.count <= 3 ? max(1, stats.count) : 3
        let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: columnsCount)

        // 严格控制锁屏 Live Activity 总高度 ≤ 144pt，彻底杜绝 iOS 通知栏上下裁切
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Label(presentation.name, systemImage: presentation.icon)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                if let elapsed = presentation.chargeElapsedText {
                    Text("\(presentation.status) · \(elapsed)")
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                } else {
                    Text(presentation.status)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            if presentation.speedDisplay {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(presentation.primaryText)
                            .font(.title2.weight(.bold).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text(WidgetStrings.speedUnit)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer(minLength: 0)
                    if !presentation.isGauge {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(WidgetStrings.elapsed)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            Text(presentation.elapsedText)
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(presentation.primaryText)
                            .font(.title2.weight(.bold).monospacedDigit())
                            .foregroundStyle(presentation.socTintColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text(WidgetStrings.soc)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    if let progress = presentation.chargeProgress {
                        ProgressView(value: progress, total: 100)
                            .tint(.green)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
            }

            if !presentation.speedDisplay, !stats.isEmpty {
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 4) {
                    ForEach(Array(stats.enumerated()), id: \.offset) { _, stat in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(stat.label)
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                            HStack(alignment: .firstTextBaseline, spacing: 2) {
                                Text(stat.value)
                                    .font(.footnote.weight(.semibold).monospacedDigit())
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                if !stat.unit.isEmpty {
                                    Text(stat.unit)
                                        .font(.system(size: 10))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }

            // 底部单行紧凑更新时间，避免双行顶出卡片底边
            HStack(spacing: 6) {
                WidgetSyncAge(timestamp: presentation.updatedAt, compact: false)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if presentation.isStale {
                    Spacer(minLength: 4)
                    Label(WidgetStrings.stale, systemImage: "exclamationmark.circle")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

@available(iOS 16.1, *)
private struct LiveActivityExpandedLeading: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let presentation = LiveActivityPresentation(context: context, date: Date())
        VStack(alignment: .leading, spacing: 3) {
            Label(presentation.name, systemImage: presentation.icon)
                .font(.caption)
                .lineLimit(1)
            Text(presentation.status).font(.caption2).foregroundColor(.secondary).lineLimit(1)
        }
    }
}

@available(iOS 16.1, *)
private struct LiveActivityExpandedTrailing: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let presentation = LiveActivityPresentation(context: context, date: Date())
        VStack(alignment: .trailing, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(presentation.primaryText).font(.title2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
                if presentation.speedDisplay {
                    Text(WidgetStrings.speedUnit).font(.caption2).foregroundColor(.secondary)
                }
            }
            Text(presentation.primaryLabel).font(.caption2).foregroundColor(.secondary).lineLimit(1)
        }
    }
}

@available(iOS 16.1, *)
private struct LiveActivityExpandedBottom: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let presentation = LiveActivityPresentation(context: context, date: Date())
        VStack(alignment: .leading, spacing: 5) {
            if presentation.kind == .ride {
                HStack(alignment: .firstTextBaseline) {
                    Text(WidgetStrings.elapsed).font(.caption2).foregroundColor(.secondary)
                    Spacer(minLength: 8)
                    Text(presentation.elapsedText).font(.headline.monospacedDigit())
                }
            } else if let progress = presentation.chargeProgress {
                HStack(spacing: 8) {
                    Text(WidgetStrings.chargeProgress).font(.caption2).foregroundColor(.secondary)
                    ProgressView(value: progress, total: 100).tint(.accentColor)
                    Text(WidgetValueText.percent(progress)).font(.caption2.monospacedDigit())
                }
            }
            if let elapsed = presentation.chargeElapsedText {
                HStack(alignment: .firstTextBaseline) {
                    Text(WidgetStrings.chargeElapsed).font(.caption2).foregroundColor(.secondary)
                    Spacer(minLength: 8)
                    Text(elapsed).font(.caption.monospacedDigit())
                }
            }
            WidgetUpdatedAt(timestamp: presentation.updatedAt, stale: presentation.isStale,
                            annotatesStale: true, relativeAge: true)
        }
    }
}

@available(iOS 16.1, *)
private struct LiveActivityCompactLeading: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let presentation = LiveActivityPresentation(context: context, date: Date())
        let parts = presentation.compactLeadingParts
        let tint = presentation.speedDisplay ? Color.white : presentation.socTintColor
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            if !presentation.speedDisplay && presentation.isChargingActive {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(LiveActivityPresentation.islandGreen)
            }
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(parts.value)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(tint)
                if !parts.unit.isEmpty {
                    Text(parts.unit)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(tint.opacity(0.9))
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityText)
    }
}

@available(iOS 16.1, *)
private struct LiveActivityCompactTrailing: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let presentation = LiveActivityPresentation(context: context, date: Date())
        let parts = presentation.compactTrailingParts
        let tint = presentation.speedDisplay ? Color.white : LiveActivityPresentation.islandBlue
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text(parts.value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(tint)
            if !parts.unit.isEmpty {
                Text(parts.unit)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(tint.opacity(0.9))
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityText)
    }
}

@available(iOS 16.1, *)
private struct LiveActivityMinimal: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let presentation = LiveActivityPresentation(context: context, date: Date())
        Text(presentation.primaryText)
            .font(.caption2.weight(.bold).monospacedDigit())
            .foregroundStyle(presentation.speedDisplay ? Color.white : presentation.socTintColor)
            .lineLimit(1)
            .minimumScaleFactor(0.55)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.accessibilityText)
    }
}

/// 专为 Apple Watch 智能叠放（watchOS Smart Stack · `.small` 实时活动卡）定制的高对比紧凑视图
@available(iOS 18.0, *)
private struct AppleWatchSmartStackBanner: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let p = LiveActivityPresentation(context: context, date: Date())
        let rangeParts = p.rangeTextParts

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(p.name)
                    .font(.caption.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 2)
                if let lock = p.lockState {
                    watchMiniBadge(
                        text: lock == 1 ? "已锁" : "未锁",
                        color: lock == 1 ? LiveActivityPresentation.islandGreen : LiveActivityPresentation.islandBlue
                    )
                }
                if let seat = p.seatState {
                    watchMiniBadge(
                        text: seat == 1 ? "座锁" : "座开",
                        color: seat == 1 ? LiveActivityPresentation.islandGreen : LiveActivityPresentation.islandRed
                    )
                }
            }

            if p.speedDisplay {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(p.primaryText)
                        .font(.title2.weight(.bold).monospacedDigit())
                    Text(WidgetStrings.speedUnit)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 2)
                    Text(p.elapsedText)
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(LiveActivityPresentation.islandBlue)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        if p.isChargingActive {
                            Image(systemName: "bolt.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(LiveActivityPresentation.islandGreen)
                        }
                        Text(p.primaryText)
                            .font(.title2.weight(.bold).monospacedDigit())
                            .foregroundStyle(p.socTintColor)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }

                    Spacer(minLength: 2)

                    if let powerText = p.chargingPowerText {
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(powerText)
                                .font(.subheadline.weight(.bold).monospacedDigit())
                                .foregroundStyle(LiveActivityPresentation.islandBlue)
                                .lineLimit(1)
                            Text("\(rangeParts.value)\(rangeParts.unit)")
                                .font(.system(size: 10, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(rangeParts.value)
                                .font(.title3.weight(.bold).monospacedDigit())
                                .foregroundStyle(LiveActivityPresentation.islandBlue)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            Text(rangeParts.unit)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(LiveActivityPresentation.islandBlue.opacity(0.85))
                        }
                    }
                }
            }

            if let progress = p.chargeProgress {
                ProgressView(value: progress, total: 100)
                    .tint(LiveActivityPresentation.islandGreen)
            } else {
                WidgetSyncAge(timestamp: p.updatedAt, compact: true)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func watchMiniBadge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(color.opacity(0.20), in: Capsule())
            .lineLimit(1)
    }
}

@available(iOS 18.0, *)
private struct LiveActivityWatchAwareBanner: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>
    @Environment(\.activityFamily) private var activityFamily

    var body: some View {
        if activityFamily == .small {
            AppleWatchSmartStackBanner(context: context)
        } else {
            LiveActivityBanner(context: context)
        }
    }
}

@available(iOS 18.0, *)
struct ZeehoWatchAwareLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ZeehoActivityAttributes.self) { context in
            LiveActivityWatchAwareBanner(context: context)
                .widgetURL(URL(string: "zeehocoui://open"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LiveActivityExpandedLeading(context: context)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LiveActivityExpandedTrailing(context: context)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    LiveActivityExpandedBottom(context: context)
                }
            } compactLeading: {
                LiveActivityCompactLeading(context: context)
            } compactTrailing: {
                LiveActivityCompactTrailing(context: context)
            } minimal: {
                LiveActivityMinimal(context: context)
            }
            .widgetURL(URL(string: "zeehocoui://open"))
        }
        .supplementalActivityFamilies([.small])
    }
}

@available(iOS 16.1, *)
struct ZeehoLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ZeehoActivityAttributes.self) { context in
            // 锁屏/横幅都是系统 Live Activity，不用另一种 ExtensionKit target。
            LiveActivityBanner(context: context)
                .widgetURL(URL(string: "zeehocoui://open"))
        } dynamicIsland: { context in
            // 仅支持 Dynamic Island 的设备由系统展示这些标准区域；其他设备仍有锁屏布局。
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LiveActivityExpandedLeading(context: context)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LiveActivityExpandedTrailing(context: context)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    LiveActivityExpandedBottom(context: context)
                }
            } compactLeading: {
                LiveActivityCompactLeading(context: context)
            } compactTrailing: {
                LiveActivityCompactTrailing(context: context)
            } minimal: {
                LiveActivityMinimal(context: context)
            }
            .widgetURL(URL(string: "zeehocoui://open"))
        }
    }
}
