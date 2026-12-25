import SwiftUI
import WidgetKit

/// 桌面小组件 Timeline 数据项
struct VehicleWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: VehicleSnapshot?
}

struct VehicleWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> VehicleWidgetEntry {
        VehicleWidgetEntry(
            date: Date(),
            snapshot: VehicleSnapshot(
                vehicleName: "AE3 Pro",
                vehicleModel: "ZEEHO AE3 Pro",
                soc: 82,
                rangeKm: 68,
                voltage: 74.2,
                isOnline: true,
                isCharging: false,
                isLocked: true,
                isSeatClosed: true,
                totalMileageKm: 1280,
                todayMileageKm: 14.5,
                signedToday: true,
                continueDays: 12
            )
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (VehicleWidgetEntry) -> Void) {
        completion(VehicleWidgetEntry(date: Date(), snapshot: SharedSnapshotStore.load() ?? placeholder(in: context).snapshot))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<VehicleWidgetEntry>) -> Void) {
        let entry = VehicleWidgetEntry(date: Date(), snapshot: SharedSnapshotStore.load())
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: Date()) ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

private let wBg = Color(red: 10/255, green: 15/255, blue: 30/255)
private let wCyan = Color(red: 43/255, green: 212/255, blue: 242/255)
private let wGreen = Color(red: 61/255, green: 220/255, blue: 151/255)
private let wAmber = Color(red: 247/255, green: 185/255, blue: 85/255)
private let wRed = Color(red: 249/255, green: 112/255, blue: 106/255)
private let wSub = Color(red: 147/255, green: 160/255, blue: 184/255)

private func widgetSocColor(_ soc: Int) -> Color {
    if soc <= 20 { return wRed }
    if soc <= 50 { return wAmber }
    return wGreen
}

struct VehicleWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: VehicleWidgetEntry

    var body: some View {
        Group {
            switch family {
            case .systemMedium:
                mediumView
            case .systemLarge:
                largeView
            default:
                smallView
            }
        }
        .widgetURL(URL(string: "zeeholite://widget"))
        .containerBackground(for: .widget) { wBg }
    }

    private var snap: VehicleSnapshot {
        entry.snapshot ?? VehicleSnapshot()
    }

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(snap.vehicleName)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                Circle()
                    .fill(snap.isCharging ? wCyan : (snap.isOnline ? wGreen : wSub))
                    .frame(width: 7, height: 7)
            }
            Spacer()
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(snap.soc)")
                    .font(.system(size: 34, weight: .heavy, design: .rounded))
                    .foregroundStyle(widgetSocColor(snap.soc))
                    .monospacedDigit()
                Text("%")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(wSub)
            }
            Text("续航 \(snap.rangeKm) km")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
            Text(snap.signedToday ? "今日已签 · 连签\(snap.continueDays)天" : "今日未签到")
                .font(.caption2)
                .foregroundStyle(snap.signedToday ? wGreen : wSub)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(snap.vehicleName)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Spacer()
                if let locked = snap.isLocked {
                    pill(locked ? "已关锁" : "已开机", locked ? wSub : wAmber)
                }
                pill(snap.isCharging ? "充电中" : (snap.isOnline ? "在线" : "离线"), snap.isCharging ? wCyan : (snap.isOnline ? wGreen : wSub))
            }

            HStack(alignment: .lastTextBaseline, spacing: 10) {
                Text("\(snap.soc)%")
                    .font(.system(size: 36, weight: .heavy, design: .rounded))
                    .foregroundStyle(widgetSocColor(snap.soc))
                    .monospacedDigit()
                VStack(alignment: .leading, spacing: 2) {
                    Text("预估续航 \(snap.rangeKm) km")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                    if let v = snap.voltage, v > 0 {
                        Text(String(format: "电压 %.1fV", v) + (snap.powerW.map { String(format: " · %.0fW", abs($0)) } ?? ""))
                            .font(.caption2)
                            .foregroundStyle(wSub)
                    }
                }
                Spacer()
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.14))
                    Capsule().fill(wCyan)
                        .frame(width: max(6, geo.size.width * CGFloat(max(0, min(100, snap.soc))) / 100))
                }
            }
            .frame(height: 6)

            HStack {
                if let f = snap.frontTireBar, let r = snap.rearTireBar {
                    Text(String(format: "胎压 前%.2f / 后%.2f", f, r))
                        .font(.caption2)
                        .foregroundStyle(wSub)
                } else {
                    Text(snap.signedToday ? "✓ 今日已签 · 连签 \(snap.continueDays) 天" : "今日待签到")
                        .font(.caption2)
                        .foregroundStyle(snap.signedToday ? wGreen : wSub)
                }
                Spacer()
                Text(snap.updatedAt.formatted(date: .omitted, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(wSub.opacity(0.8))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 12) {
            mediumView
            Divider().overlay(Color.white.opacity(0.12))
            HStack(spacing: 10) {
                statBox("总里程", snap.totalMileageKm.map { String(format: "%.0f km", $0) } ?? "--")
                statBox("今日骑行", snap.todayMileageKm.map { String(format: "%.1f km", $0) } ?? "--")
                statBox("可用积分", snap.totalIntegral.map { "\($0)" } ?? "--")
            }
            if let addr = snap.address, !addr.isEmpty {
                Text("位置：\(addr)")
                    .font(.caption2)
                    .foregroundStyle(wSub)
                    .lineLimit(2)
            }
        }
    }

    private func pill(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16))
            .clipShape(Capsule())
    }

    private func statBox(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(wSub)
            Text(value).font(.subheadline.weight(.bold)).foregroundStyle(.white)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

@main
struct ZeehoLiteVehicleWidget: Widget {
    let kind = "ZeehoLiteVehicleWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: VehicleWidgetProvider()) { entry in
            VehicleWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("ZeehoLite 车况")
        .description("实时展示电量、预估续航、锁态、胎压与每日签到状态。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}
