import SwiftUI
import WidgetKit

#if canImport(ActivityKit)
import ActivityKit

private let laBg = Color(red: 10/255, green: 15/255, blue: 30/255)
private let laCyan = Color(red: 43/255, green: 212/255, blue: 242/255)
private let laSub = Color(red: 147/255, green: 160/255, blue: 184/255)

/// 独立充电实时活动扩展（锁屏卡片 + 灵动岛）
@available(iOS 16.1, *)
struct ZeehoLiteChargeLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ChargeActivityAttributes.self) { context in
            LockScreenChargeView(
                vehicleName: context.attributes.vehicleName,
                state: context.state
            )
            .activityBackgroundTint(laBg)
            .activitySystemActionForegroundColor(.white)
            .widgetURL(URL(string: "zeeholite://liveactivity"))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: context.state.symbolName)
                            .foregroundStyle(laCyan)
                        Text(context.attributes.vehicleName)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.socText)
                        .font(.title3.weight(.heavy).monospacedDigit())
                        .foregroundStyle(.white)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        ChargeProgressBar(soc: context.state.soc)
                            .frame(height: 6)
                        HStack {
                            Text(context.state.powerText)
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(laCyan)
                            if !context.state.voltageText.isEmpty {
                                Text(context.state.voltageText)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(laSub)
                            }
                            Spacer()
                            Text(context.state.remainText)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(laSub)
                        }
                    }
                    .padding(.horizontal, 4)
                }
            } compactLeading: {
                Image(systemName: context.state.symbolName)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(laCyan)
            } compactTrailing: {
                Text(context.state.socText)
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(.white)
            } minimal: {
                Image(systemName: context.state.symbolName)
                    .foregroundStyle(laCyan)
            }
            .widgetURL(URL(string: "zeeholite://liveactivity"))
            .keylineTint(laCyan)
        }
    }
}

@available(iOS 16.1, *)
private struct ChargeProgressBar: View {
    let soc: Int

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18))
                Capsule().fill(laCyan)
                    .frame(width: max(6, geo.size.width * CGFloat(max(0, min(100, soc))) / 100.0))
            }
        }
    }
}

@available(iOS 16.1, *)
private struct LockScreenChargeView: View {
    let vehicleName: String
    let state: ChargeActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: state.symbolName)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(laCyan)
                    Text("\(vehicleName) · \(state.title)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Text(state.socText)
                    .font(.system(size: 32, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                ChargeProgressBar(soc: state.soc)
                    .frame(height: 6)
            }
            VStack(alignment: .trailing, spacing: 4) {
                Text(state.powerText)
                    .font(.subheadline.weight(.heavy).monospacedDigit())
                    .foregroundStyle(laCyan)
                Text(state.remainText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(laSub)
                if !state.voltageText.isEmpty {
                    Text(state.voltageText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(laSub.opacity(0.85))
                }
            }
            .frame(minWidth: 82, alignment: .trailing)
        }
        .padding(14)
    }
}

@main
struct ZeehoLiteLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        ZeehoLiteChargeLiveActivity()
    }
}
#endif
