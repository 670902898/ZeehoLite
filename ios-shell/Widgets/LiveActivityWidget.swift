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
    var compactLeadingValue: String {
        guard !speedDisplay else { return primaryText }
        return WidgetStatValue.resolve(context.state.compactLeading ?? .soc, vehicle: snapshot?.vehicle, date: date).value
    }
    var compactTrailingValue: String {
        guard !speedDisplay else { return elapsedText }
        return WidgetStatValue.resolve(context.state.compactTrailing ?? .range, vehicle: snapshot?.vehicle, date: date).value
    }
    var activityStats: [WidgetStatValue] {
        (context.state.stats ?? (kind == .charging ? [.voltage, .current, .power, .soc, .range, .total] : [.soc, .range]))
            .prefix(6).map { WidgetStatValue.resolve($0, vehicle: snapshot?.vehicle, date: date) }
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(presentation.name, systemImage: presentation.icon)
                    .font(.headline)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(presentation.status).font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            if presentation.speedDisplay {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(WidgetStrings.speed).font(.caption2).foregroundColor(.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(presentation.primaryText).font(.title2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.72)
                            Text(WidgetStrings.speedUnit).font(.caption).foregroundColor(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if !presentation.isGauge {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(WidgetStrings.elapsed).font(.caption2).foregroundColor(.secondary)
                            Text(presentation.elapsedText).font(.title2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.72)
                        }
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(WidgetStrings.soc).font(.caption2).foregroundColor(.secondary)
                        Text(presentation.primaryText).font(.title.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.72)
                    }
                    Spacer(minLength: 0)
                    if let elapsed = presentation.chargeElapsedText {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(WidgetStrings.chargeElapsed).font(.caption2).foregroundColor(.secondary)
                            Text(elapsed).font(.caption.monospacedDigit()).foregroundColor(.secondary)
                        }
                    }
                }
                if let progress = presentation.chargeProgress {
                    HStack(spacing: 8) {
                        Text(WidgetStrings.chargeProgress).font(.caption2).foregroundColor(.secondary)
                        ProgressView(value: progress, total: 100).tint(.accentColor)
                    }
                }
            }
            if !presentation.speedDisplay, !presentation.activityStats.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(Array(presentation.activityStats.enumerated()), id: \.offset) { _, stat in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stat.label).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                            HStack(alignment: .firstTextBaseline, spacing: 2) {
                                Text(stat.value).font(.subheadline.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.65)
                                Text(stat.unit).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
            WidgetUpdatedAt(timestamp: presentation.updatedAt, stale: presentation.isStale,
                            annotatesStale: true, relativeAge: true)
        }
        .padding(16)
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
        Text(presentation.compactLeadingValue).font(.caption2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.55)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityText)
    }
}

@available(iOS 16.1, *)
private struct LiveActivityCompactTrailing: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let presentation = LiveActivityPresentation(context: context, date: Date())
        Text(presentation.compactTrailingValue).font(.caption2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.55)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityText)
    }
}

@available(iOS 16.1, *)
private struct LiveActivityMinimal: View {
    let context: ActivityViewContext<ZeehoActivityAttributes>

    var body: some View {
        let presentation = LiveActivityPresentation(context: context, date: Date())
        Text(presentation.primaryText).font(.caption2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.55)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityText)
    }
}

@available(iOS 16.1, *)
struct ZeehoLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ZeehoActivityAttributes.self) { context in
            // 锁屏/横幅都是系统 Live Activity，不用另一种 ExtensionKit target。
            LiveActivityBanner(context: context)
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
        }
    }
}
