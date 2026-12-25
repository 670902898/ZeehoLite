import MapKit
import SwiftUI

/// 1:1 复刻 Z-Link 0.8.24 第 2 底栏「行程」页：月度统计 + 按日分组明细 + 青色发光轨迹缩略图 + 充放电台账入口
struct RideAndLedgerView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showLedgerSheet = false

    private static let monthTitleFmt: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy 年 M 月"
        return df
    }()

    private var groupedDays: [DailyRideGroup] {
        let grouped = Dictionary(grouping: appState.rideTracks) { track -> String in
            let normalized = track.dayKey.trimmingCharacters(in: .whitespacesAndNewlines)
            return normalized.isEmpty ? "未知日期" : normalized
        }
        return grouped
            .map { key, list in
                let sorted = list.sorted { $0.startTimeText > $1.startTimeText }
                return DailyRideGroup(dayKey: key, tracks: sorted)
            }
            .sorted { $0.dayKey > $1.dayKey }
    }

    private var rawMonthKm: Double {
        let tracksKm = appState.rideTracks.reduce(0) { $0 + $1.mileageKm }
        return max(appState.rideSummary.monthMileageKm, tracksKm)
    }

    private var monthMinutes: Int {
        let tracksMins = appState.rideTracks.reduce(0) { $0 + $1.durationMinutes }
        return max(appState.rideSummary.monthMinutes, tracksMins)
    }

    private var activeRideDays: Int {
        max(appState.rideSummary.monthRideDays, groupedDays.count)
    }

    private var isCurrentMonth: Bool {
        Calendar.current.isDate(appState.selectedRideMonth, equalTo: Date(), toGranularity: .month)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    monthSwitcher
                    monthlyHeroCard
                    dailyListSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .refreshable {
                await appState.refreshRides()
            }
            .navigationTitle("行程")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showLedgerSheet = true
                    } label: {
                        if #available(iOS 26.0, *) {
                            Image(systemName: "chart.bar.fill")
                        } else {
                            Image(systemName: "chart.bar.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 34, height: 34)
                                .background(Circle().fill(ZeehoTheme.cardElevated))
                        }
                    }
                    .accessibilityLabel("充放电台账与电耗统计")
                }
            }
            .sheet(isPresented: $showLedgerSheet) {
                ChargeLedgerSheet()
            }
        }
    }

    // MARK: - 1. 月份切换行

    private var monthSwitcher: some View {
        HStack(spacing: 20) {
            Button {
                appState.shiftRideMonth(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(ZeehoTheme.card))
            }

            VStack(spacing: 3) {
                Text(Self.monthTitleFmt.string(from: appState.selectedRideMonth))
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.primary)
                Text("共 \(activeRideDays) 天有骑行")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 140)

            Button {
                appState.shiftRideMonth(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isCurrentMonth ? Color.secondary.opacity(0.4) : Color.primary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(ZeehoTheme.card))
            }
            .disabled(isCurrentMonth)
        }
        .padding(.top, 2)
    }

    // MARK: - 2. 月度总览卡片（1:1 Z-Link 0.8.24）

    private var monthlyHeroCard: some View {
        let displayMonthKm = appState.corrected(rawMonthKm)
        let avgSpeed = monthMinutes > 0 ? displayMonthKm / (Double(monthMinutes) / 60.0) : 0
        let odoInt = Int((appState.selectedVehicle?.totalMileageKm ?? 0).rounded())

        return VStack(spacing: 20) {
            HStack(alignment: .bottom) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(String(format: "%.1f", displayMonthKm))
                        .font(.system(size: 46, weight: .bold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Text("km")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 5) {
                    Image(systemName: "road.lanes")
                        .font(.title3)
                        .foregroundStyle(ZeehoTheme.blue)
                    Text("表显总 \(odoInt) km")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if appState.tireCorrectionEnabled {
                        Text("已修正 ×\(String(format: "%.3f", appState.mileageCorrectionFactor))")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(ZeehoTheme.cyan)
                    }
                }
            }

            HStack(spacing: 8) {
                summaryColumn(value: Self.formatDuration(minutes: monthMinutes), label: "骑行时长")
                summaryColumn(value: "\(activeRideDays) 天", label: "骑行天数")
                summaryColumn(value: String(format: "%.1f km/h", avgSpeed), label: "平均时速")
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(ZeehoTheme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(ZeehoTheme.border, lineWidth: 0.5)
                )
        )
    }

    private func summaryColumn(value: String, label: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 3. 每日明细按日分组列表

    private var dailyListSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("每日明细")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if appState.isLoadingRides {
                    ProgressView().scaleEffect(0.75)
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 4)

            if groupedDays.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "road.lanes")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(appState.isLoadingRides ? "正在拉取本月行程…" : "本月暂无骑行记录，下拉可重新同步")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(groupedDays) { day in
                        NavigationLink {
                            DayRidesDetailView(group: day)
                        } label: {
                            dailyRow(day)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func dailyRow(_ day: DailyRideGroup) -> some View {
        let km = appState.corrected(day.rawMileageKm)
        let peak = appState.corrected(day.rawMaxSpeedKph)

        return HStack(spacing: 14) {
            VStack(spacing: 2) {
                Text(day.dayNumberText)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(.primary)
                Text(day.weekdayText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 34)

            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "%.1f km", km))
                    .font(.body.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                Text("\(day.totalMinutes) 分钟 · 最高 \(Int(peak.rounded())) km/h")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    Image(systemName: "bolt.fill")
                        .font(.caption2)
                        .foregroundStyle(ZeehoTheme.blue)
                    Text("\(day.accelTotal)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 3) {
                    Image(systemName: "exclamationmark.square.fill")
                        .font(.caption2)
                        .foregroundStyle(ZeehoTheme.red)
                    Text("\(day.brakeTotal)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
    }

    static func formatDuration(minutes: Int) -> String {
        guard minutes > 0 else { return "0 分钟" }
        if minutes < 60 { return "\(minutes) 分钟" }
        let h = minutes / 60
        let m = minutes % 60
        return m > 0 ? "\(h) 小时 \(m) 分" : "\(h) 小时"
    }
}

// MARK: - 按日聚合模型

private struct DailyRideGroup: Identifiable {
    let dayKey: String
    let tracks: [RideTrack]

    var id: String { dayKey }

    var rawMileageKm: Double {
        tracks.reduce(0) { $0 + $1.mileageKm }
    }

    var totalMinutes: Int {
        tracks.reduce(0) { $0 + $1.durationMinutes }
    }

    var rawMaxSpeedKph: Double {
        tracks.compactMap(\.maxSpeedKph).max() ?? 0
    }

    var accelTotal: Int {
        tracks.reduce(0) { $0 + $1.accelTimes }
    }

    var brakeTotal: Int {
        tracks.reduce(0) { $0 + $1.brakeTimes }
    }

    private var parsedDate: Date? {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy.MM.dd"
        if let d = df.date(from: dayKey) { return d }
        df.dateFormat = "yyyy-MM-dd"
        return df.date(from: dayKey)
    }

    var dayNumberText: String {
        if let d = parsedDate {
            let day = Calendar.current.component(.day, from: d)
            return String(format: "%02d", day)
        }
        return String(dayKey.suffix(2))
    }

    var weekdayText: String {
        guard let d = parsedDate else { return "" }
        let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let idx = Calendar.current.component(.weekday, from: d) - 1
        return (0..<names.count).contains(idx) ? names[idx] : ""
    }

    var monthDayTitle: String {
        guard let d = parsedDate else { return dayKey }
        let comps = Calendar.current.dateComponents([.month, .day], from: d)
        return "\(comps.month ?? 0)月\(comps.day ?? 0)日"
    }
}

// MARK: - 1:1 复刻 Z-Link 0.8.24 单日行程详情页（含青色发光迷你轨迹）

private struct DayRidesDetailView: View {
    let group: DailyRideGroup
    @EnvironmentObject private var appState: AppState
    @State private var selectedTrack: RideTrack?

    var body: some View {
        let dayKm = appState.corrected(group.rawMileageKm)
        let dayPeak = appState.corrected(group.rawMaxSpeedKph)

        ScrollView {
            VStack(spacing: 14) {
                // 顶部四格汇总条
                HStack(spacing: 4) {
                    topStat(value: String(format: "%.1f km", dayKm), label: "里程")
                    topStat(value: "\(group.totalMinutes) 分钟", label: "时长")
                    topStat(value: "\(Int(dayPeak.rounded())) km/h", label: "最高")
                    topStat(value: "\(group.tracks.count) 段", label: "行程")
                }
                .padding(.vertical, 14)
                .padding(.horizontal, 8)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(ZeehoTheme.card)
                )

                // 单段行程卡片列表
                ForEach(group.tracks) { track in
                    Button {
                        selectedTrack = track
                    } label: {
                        tripCard(track)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ZeehoTheme.bg.ignoresSafeArea())
        .navigationTitle(group.monthDayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selectedTrack) { track in
            RideTrackMapSheet(track: track)
        }
    }

    private func topStat(value: String, label: String) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func tripCard(_ track: RideTrack) -> some View {
        let km = appState.corrected(track.mileageKm)
        let rawAvg = track.avgSpeedKph ?? (track.durationMinutes > 0 ? track.mileageKm / (Double(track.durationMinutes) / 60.0) : 0)
        let avgSpd = appState.corrected(rawAvg)
        let peakSpd = appState.corrected(track.maxSpeedKph ?? 0)

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(Self.timeRange(start: track.startTimeText, end: track.endTimeText))
                    .font(.headline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                Spacer()
                Text(String(format: "%.1f km", km))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(ZeehoTheme.blue)
            }

            TripMiniCanvasView(points: track.points)
                .frame(height: 108)

            HStack(spacing: 8) {
                tripMetric(value: String(format: "%.1f", avgSpd), unit: "km/h", label: "均速")
                tripMetric(value: peakSpd > 0 ? String(format: "%.0f", peakSpd) : "--", unit: "km/h", label: "最高")
                tripMetric(value: track.durationText, unit: "", label: "时长")
            }

            if track.startAddress != nil || track.endAddress != nil {
                VStack(alignment: .leading, spacing: 6) {
                    if let startAddr = track.startAddress {
                        HStack(spacing: 7) {
                            Circle().fill(ZeehoTheme.green).frame(width: 6, height: 6)
                            Text(startAddr)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    if let endAddr = track.endAddress {
                        HStack(spacing: 7) {
                            Circle().fill(ZeehoTheme.amber).frame(width: 6, height: 6)
                            Text(endAddr)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(ZeehoTheme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(ZeehoTheme.border, lineWidth: 0.5)
                )
        )
    }

    private func tripMetric(value: String, unit: String, label: String) -> some View {
        VStack(spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private static func timeRange(start: String, end: String?) -> String {
        let s = extractHHmm(start)
        if let end, !end.isEmpty {
            let e = extractHHmm(end)
            if !s.isEmpty && !e.isEmpty {
                return "\(s) – \(e)"
            }
        }
        return s.isEmpty ? start : s
    }

    private static func extractHHmm(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // 处理时间戳（秒或毫秒）
        if let ts = Double(trimmed), ts > 1_000_000_000 {
            let secs = ts > 1e12 ? ts / 1000.0 : ts
            let df = DateFormatter()
            df.dateFormat = "HH:mm"
            return df.string(from: Date(timeIntervalSince1970: secs))
        }
        // 处理 "yyyy-MM-dd HH:mm:ss" 或 "HH:mm:ss"
        if let spaceIdx = trimmed.lastIndex(of: " ") {
            let timePart = trimmed[trimmed.index(after: spaceIdx)...]
            return String(timePart.prefix(5))
        }
        return String(trimmed.prefix(5))
    }
}

// MARK: - 青色发光迷你轨迹缩略图（SwiftUI Canvas）

private struct TripMiniCanvasView: View {
    let points: [RideCoordinate]

    var body: some View {
        Canvas { context, size in
            guard points.count >= 2 else {
                // 无 GPS 轨迹点时绘制柔和虚线占位
                let y = size.height * 0.5
                let left = CGPoint(x: size.width * 0.28, y: y)
                let right = CGPoint(x: size.width * 0.72, y: y)
                var line = Path()
                line.move(to: left)
                line.addLine(to: right)
                context.stroke(
                    line,
                    with: .color(ZeehoTheme.cyan.opacity(0.35)),
                    style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 5])
                )
                drawDot(in: context, at: left, color: ZeehoTheme.green)
                drawDot(in: context, at: right, color: ZeehoTheme.amber)
                return
            }

            let lats = points.map(\.latitude)
            let lons = points.map(\.longitude)
            guard let minLat = lats.min(), let maxLat = lats.max(),
                  let minLon = lons.min(), let maxLon = lons.max() else { return }

            // 按纬度余弦修正经度比例，保持真实轨迹形状不变形
            let midLatRad = ((minLat + maxLat) * 0.5) * .pi / 180.0
            let cosLat = max(0.2, cos(midLatRad))
            let spanX = max((maxLon - minLon) * cosLat, 1e-6)
            let spanY = max(maxLat - minLat, 1e-6)

            let pad: CGFloat = 18
            let availW = max(12, size.width - pad * 2)
            let availH = max(12, size.height - pad * 2)
            let scale = min(availW / CGFloat(spanX), availH / CGFloat(spanY))

            let drawW = CGFloat(spanX) * scale
            let drawH = CGFloat(spanY) * scale
            let offsetX = (size.width - drawW) * 0.5
            let offsetY = (size.height - drawH) * 0.5

            let mapped: [CGPoint] = points.map { pt in
                let x = offsetX + CGFloat((pt.longitude - minLon) * cosLat) * scale
                let y = offsetY + (drawH - CGFloat(pt.latitude - minLat) * scale)
                return CGPoint(x: x, y: y)
            }

            var path = Path()
            if let first = mapped.first {
                path.move(to: first)
                for p in mapped.dropFirst() {
                    path.addLine(to: p)
                }
            }

            // 外层青色柔光
            context.stroke(
                path,
                with: .color(ZeehoTheme.cyan.opacity(0.28)),
                style: StrokeStyle(lineWidth: 8, lineCap: .round, lineJoin: .round)
            )
            // 核心锐利青色轨迹
            context.stroke(
                path,
                with: .color(ZeehoTheme.cyan),
                style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round)
            )

            // 绿色起点与橙色终点
            if let first = mapped.first {
                drawDot(in: context, at: first, color: ZeehoTheme.green)
            }
            if let last = mapped.last {
                drawDot(in: context, at: last, color: ZeehoTheme.amber)
            }
        }
    }

    private func drawDot(in context: GraphicsContext, at point: CGPoint, color: Color) {
        let r: CGFloat = 3.5
        let rect = CGRect(x: point.x - r, y: point.y - r, width: r * 2, height: r * 2)
        context.fill(Path(ellipseIn: rect), with: .color(color))
    }
}

// MARK: - 单次行程完整地图弹窗

private struct RideTrackMapSheet: View {
    let track: RideTrack
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    private var coords: [CLLocationCoordinate2D] { track.points.map(\.clCoordinate) }

    var body: some View {
        let km = appState.corrected(track.mileageKm)
        let peak = track.maxSpeedKph.map { appState.corrected($0) }

        NavigationStack {
            VStack(spacing: 0) {
                if coords.count >= 2 {
                    Map {
                        MapPolyline(coordinates: coords).stroke(ZeehoTheme.cyan, lineWidth: 5)
                        if let first = coords.first { Marker("起点", coordinate: first).tint(.green) }
                        if let last = coords.last { Marker("终点", coordinate: last).tint(.orange) }
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ContentUnavailableView("该次行程未上报 GPS 轨迹点", systemImage: "map")
                }

                VStack(spacing: 10) {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        MetricTile(title: "里程", value: String(format: "%.2f", km), unit: "km", accent: ZeehoTheme.blue)
                        MetricTile(title: "时长", value: "\(track.durationMinutes)", unit: "分")
                        MetricTile(title: "极速", value: peak.map { String(format: "%.0f", $0) } ?? "--", unit: "km/h", accent: ZeehoTheme.amber)
                    }
                    if let s = track.startAddress, let e = track.endAddress {
                        Text("\(s) → \(e)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(16)
                .background(ZeehoTheme.card)
            }
            .navigationTitle("\(track.dayKey) 轨迹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("关闭") { dismiss() } }
            }
        }
    }
}

// MARK: - 充放电台账与实测电耗弹窗（点击行程页右上角统计按钮打开）

private struct ChargeLedgerSheet: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var ledger = ChargeLedgerStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showSpecSheet = false

    var body: some View {
        let vin = appState.selectedVehicle?.vinNo ?? ""
        let stats = ledger.consumptionStats(for: vin)
        let vehicleEntries = ledger.entries.filter { vin.isEmpty || $0.vin == vin }

        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("AE3 Pro 电池规格与实测电耗")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("配置规格") { showSpecSheet = true }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ZeehoTheme.blue)
                        }

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                            MetricTile(title: "标称能量", value: String(format: "%.0f", ledger.batterySpec.totalWh), unit: String(format: "Wh (%.0fV/%.0fAh)", ledger.batterySpec.nominalVoltageV, ledger.batterySpec.capacityAh), accent: ZeehoTheme.blue)
                            MetricTile(title: "实测电耗", value: stats.whPerKm.map { String(format: "%.1f", $0) } ?? "--", unit: "Wh/km", accent: ZeehoTheme.amber)
                            MetricTile(title: "折算满电续航", value: stats.estimatedFullRangeKm.map { String(format: "%.0f", $0) } ?? "--", unit: "km", accent: ZeehoTheme.green)
                            MetricTile(title: "估算充满还需", value: appState.estimatedChargeRemainMinutes.map { "\($0)" } ?? "--", unit: "分钟")
                        }

                        if let v = appState.selectedVehicle {
                            Button {
                                ledger.add(ChargeLedgerEntry(
                                    vin: v.vinNo,
                                    kind: v.isCharging ? .charge : .snapshot,
                                    soc: v.soc,
                                    voltage: v.voltage,
                                    powerW: v.powerW,
                                    totalMileageKm: v.totalMileageKm,
                                    note: "手动打点记录"
                                ))
                                appState.showToast("已记录当前电量与里程快照")
                            } label: {
                                Label("手动记录当前快照", systemImage: "plus.circle.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(ZeehoTheme.blue.opacity(0.14))
                                    .foregroundStyle(ZeehoTheme.blue)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                    .dashboardCard()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("充放电台账（\(vehicleEntries.count) 条）")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if !vehicleEntries.isEmpty {
                                Button("清空") { ledger.clearAll() }
                                    .font(.caption)
                                    .foregroundStyle(ZeehoTheme.red)
                            }
                        }

                        if vehicleEntries.isEmpty {
                            Text("每次刷新车况时会自动去重记录电量与里程，累计 2 条以上放电采样后自动计算真实续航。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 12)
                        } else {
                            ForEach(vehicleEntries) { item in
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            StatusPill(text: item.kind.rawValue, color: item.kind == .charge ? ZeehoTheme.blue : ZeehoTheme.green)
                                            Text("\(item.soc)%").font(.subheadline.weight(.bold).monospacedDigit())
                                            if let v = item.voltage {
                                                Text(String(format: "%.1fV", v)).font(.caption.monospaced()).foregroundStyle(.secondary)
                                            }
                                        }
                                        Text("\(item.timestamp.formatted(date: .abbreviated, time: .shortened)) · \(item.note)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(String(format: "%.1f km", item.totalMileageKm))
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                }
                                .padding(10)
                                .background(ZeehoTheme.cardElevated)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                        }
                    }
                    .dashboardCard()
                }
                .padding(16)
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .navigationTitle("充放电台账与电耗")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
            .sheet(isPresented: $showSpecSheet) {
                BatterySpecSheet()
            }
        }
    }
}

private struct BatterySpecSheet: View {
    @ObservedObject private var ledger = ChargeLedgerStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var voltageText = ""
    @State private var capacityText = ""
    @State private var chargerText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("AE3 Pro 电池与充电器参数") {
                    HStack { Text("标称电压 (V)"); Spacer(); TextField("72", text: $voltageText).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
                    HStack { Text("标称容量 (Ah)"); Spacer(); TextField("32", text: $capacityText).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
                    HStack { Text("充电器功率 (W)"); Spacer(); TextField("600", text: $chargerText).keyboardType(.decimalPad).multilineTextAlignment(.trailing) }
                }
            }
            .navigationTitle("电池规格")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        var spec = ledger.batterySpec
                        if let v = Double(voltageText), v > 10 { spec.nominalVoltageV = v }
                        if let ah = Double(capacityText), ah > 5 { spec.capacityAh = ah }
                        if let w = Double(chargerText), w > 50 { spec.chargerPowerW = w }
                        ledger.saveSpec(spec)
                        dismiss()
                    }
                }
            }
            .onAppear {
                voltageText = String(format: "%.0f", ledger.batterySpec.nominalVoltageV)
                capacityText = String(format: "%.0f", ledger.batterySpec.capacityAh)
                chargerText = String(format: "%.0f", ledger.batterySpec.chargerPowerW)
            }
        }
    }
}
