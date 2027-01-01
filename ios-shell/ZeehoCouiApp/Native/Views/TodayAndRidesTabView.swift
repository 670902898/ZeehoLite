import CoreLocation
import MapKit
import SwiftUI

// MARK: - 1. 原版几何面板 1:1 复刻「行程」主标签页（月 / 年切换 + 月度圆点热力日历 + 每日记录列表 + 年度 365 天热力图与月度趋势）

struct RidesHistoryTabView: View {
    @EnvironmentObject private var appState: NativeAppState
    @Binding var path: [NativeRoute]
    var embeddedInTab: Bool = true

    enum PeriodMode: String, CaseIterable, Identifiable {
        case month = "月"
        case year = "年"
        var id: String { rawValue }
    }

    @State private var periodMode: PeriodMode = .month
    @State private var includeZeroDays = false
    @State private var isReloadingMonth = false

    private var todayDash: String {
        ZeehoCloudClient.formatDate(Date(), "yyyy-MM-dd")
    }

    private var selectedMonthDash: String {
        ZeehoCloudClient.formatDate(appState.selectedRideMonth, "yyyy-MM")
    }

    private var selectedMonthTitle: String {
        let comps = Calendar.current.dateComponents([.year, .month], from: appState.selectedRideMonth)
        return "\(comps.year ?? 2026)年\(comps.month ?? 1)月"
    }

    private var canMoveNextMonth: Bool {
        selectedMonthDash < String(todayDash.prefix(7))
    }

    private var monthDays: [RideDayRecord] {
        let cached = appState.rideDaysByMonth[selectedMonthDash]
        let raw = (cached != nil && !(cached?.isEmpty ?? true)) ? (cached ?? []) : appState.rideSummary.monthDays
        return raw.filter { $0.dateDash.hasPrefix(selectedMonthDash) }
    }

    private var activeMonthDays: [RideDayRecord] {
        monthDays.filter { $0.mileageKm > 0 || $0.durationMinutes > 0 }
    }

    private var visibleDailyRows: [RideDayRecord] {
        let list = includeZeroDays ? monthDays : activeMonthDays
        return list.sorted { $0.dateDash > $1.dateDash }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                periodToolbar

                if periodMode == .month {
                    monthHeroAndHeatmapCard
                    dailyRecordsSection
                } else {
                    yearOverviewSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 36)
        }
        .scrollBounceBehavior(.always)
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle("行程")
        .navigationBarTitleDisplayMode(embeddedInTab ? .large : .inline)
        .onChange(of: periodMode) { _, _ in
            AppleHaptics.selection()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    AppleHaptics.light()
                    Task { await refreshCurrentPeriod() }
                } label: {
                    if isReloadingMonth || appState.isLoadingYearRides {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .accessibilityLabel("刷新行程")
            }
        }
        .task {
            if monthDays.isEmpty && appState.monthRides.isEmpty {
                try? await Task.sleep(nanoseconds: 220_000_000)
                await reloadMonth(appState.selectedRideMonth)
            }
        }
        .onChange(of: periodMode) { _, mode in
            if mode == .year {
                Task { await appState.reloadYearRidesIfNeeded(force: false) }
            }
        }
        .refreshable {
            AppleHaptics.light()
            await Task { await refreshCurrentPeriod() }.value
        }
    }

    // MARK: - 顶部 月/年 分段与月份切换条

    private var periodToolbar: some View {
        VStack(spacing: 10) {
            Picker("周期", selection: $periodMode) {
                ForEach(PeriodMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if periodMode == .month {
                HStack {
                    Button {
                        shiftMonth(by: -1)
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(Color(.secondarySystemGroupedBackground), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text(selectedMonthTitle)
                        .font(.headline.monospacedDigit())

                    Spacer()

                    Button {
                        shiftMonth(by: 1)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(Color(.secondarySystemGroupedBackground), in: Circle())
                            .foregroundStyle(canMoveNextMonth ? Color.primary : Color.secondary.opacity(0.35))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canMoveNextMonth)
                }
            }
        }
    }

    // MARK: - 月视图：左侧月度总览 + 右侧圆点热力日历 + 底部驾驶行为三联统计

    private var monthHeroAndHeatmapCard: some View {
        // 云端骑行统计严格采用官方车机/云端原始真实里程，不叠乘后胎规格系数（避免总行程/年行程虚高）
        let s = appState.rideSummary
        let daysKm = activeMonthDays.reduce(0.0) { $0 + $1.mileageKm }
        let daysMins = activeMonthDays.reduce(0) { $0 + $1.durationMinutes }
        let daysMaxSpd = activeMonthDays.map(\.maxSpeedKph).max() ?? 0

        let totalKm = max(s.monthMileageKm, daysKm)
        let totalMins = max(s.monthMinutes, daysMins)
        let maxSpd = max(s.monthMaxSpeedKph, daysMaxSpd)
        let rideDayCount = max(activeMonthDays.count, s.monthRideDays)

        let monthPrefixDot = selectedMonthDash.replacingOccurrences(of: "-", with: ".")
        let monthTracks = appState.monthRides.filter { $0.dayKey.hasPrefix(monthPrefixDot) }
        let kin = Self.aggregateKinematics(
            serverAccel: max(s.accelTimes, monthDays.reduce(0) { $0 + $1.accelTimes }),
            serverBrake: max(s.brakeTimes, monthDays.reduce(0) { $0 + $1.brakeTimes }),
            serverBend: max(s.bendTimes, monthDays.reduce(0) { $0 + $1.bendTimes }),
            tracks: monthTracks
        )

        return VStack(spacing: 14) {
            HStack(alignment: .center, spacing: 14) {
                // 左侧月度总计与三项指标（原版 AndroidRideHistory 左栏）
                VStack(alignment: .leading, spacing: 10) {
                    Text("本月总里程")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)

                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(String(format: "%.1f", totalKm))
                            .font(.system(size: 34, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text("km")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.secondary)
                    }

                    summaryKeyValueRow(label: "骑行天数", value: "\(rideDayCount) 天")
                    summaryKeyValueRow(label: "骑行时长", value: Self.formatMinutes(totalMins))
                    summaryKeyValueRow(label: "最高速度", value: maxSpd > 0 ? String(format: "%.1f km/h", maxSpd) : "—")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // 右侧 7 列圆点月度热力日历（原版 AndroidRideMonthDots）
                MonthHeatDotsView(
                    monthDash: selectedMonthDash,
                    todayDash: todayDash,
                    days: monthDays,
                    tireFactor: 1.0,
                    onTapDate: { dateDash in
                        path.append(.rideDay(dateDash))
                    }
                )
                .frame(maxWidth: .infinity)
            }

            Divider()

            // 底部一行：急加速 / 急刹车 / 压弯（原版 AndroidRideDrivingStatsOneRow）
            RideDrivingStatsOneRowView(
                accel: kin.accel,
                brake: kin.brake,
                bend: kin.bend,
                anyEstimated: kin.anyEstimated
            )
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func summaryKeyValueRow(label: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Color.primary)
        }
    }

    // MARK: - 月视图：每日记录列表（原版 CardListGroup 极轻原生行，120Hz 零掉帧）

    private var dailyRecordsSection: some View {
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("每日记录")
                    .font(.headline)
                Spacer()
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        includeZeroDays.toggle()
                    }
                } label: {
                    let label = includeZeroDays
                        ? "仅看骑行日 (\(activeMonthDays.count))"
                        : "显示全部 (\(monthDays.count))"
                    Text(label)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            includeZeroDays ? Color.accentColor.opacity(0.16) : Color(.secondarySystemGroupedBackground),
                            in: Capsule()
                        )
                        .foregroundStyle(includeZeroDays ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 2)

            if isReloadingMonth && visibleDailyRows.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在同步本月骑行记录…")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else if visibleDailyRows.isEmpty {
                Text("本月暂无骑行记录")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 30)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(visibleDailyRows.enumerated()), id: \.element.id) { idx, day in
                        Button {
                            path.append(.rideDay(day.dateDash))
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(Self.dayRowTitle(day.dateDash))
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(Color.primary)
                                    let spdStr = day.maxSpeedKph > 0
                                        ? String(format: "%.1f km/h", day.maxSpeedKph)
                                        : "—"
                                    Text("\(Self.formatMinutes(day.durationMinutes)) · 极速 \(spdStr)")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                                Spacer()
                                HStack(alignment: .firstTextBaseline, spacing: 2) {
                                    Text(String(format: "%.1f", day.mileageKm))
                                        .font(.headline.bold().monospacedDigit())
                                        .foregroundStyle(Color.primary)
                                    Text("km")
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.secondary.opacity(0.6))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if idx < visibleDailyRows.count - 1 {
                            Divider().padding(.leading, 16)
                        }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
    }

    // MARK: - 年视图：年度总览 + 365 天热力图 + 近 12 月趋势柱状图（原版 AndroidRideHistory 年视图）

    private var yearOverviewSection: some View {
        let startDash = Self.shiftDateDash(todayDash, byDays: -364)
        let days = appState.yearRideDays.filter { $0.dateDash >= startDash && $0.dateDash <= todayDash }
        let activeDays = days.filter { $0.mileageKm > 0 }
        let totalKm = activeDays.reduce(0.0) { $0 + $1.mileageKm }
        let avgKm = activeDays.isEmpty ? 0.0 : (totalKm / Double(activeDays.count))
        let last12Months = Self.recentYearMonthKeys(endingAt: Date())

        return VStack(spacing: 14) {
            // 年度总览主卡
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("近一年总里程")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    if appState.isLoadingYearRides {
                        ProgressView().controlSize(.small)
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.1f", totalKm))
                        .font(.system(size: 38, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("km")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                }

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("骑行天数").font(.caption).foregroundStyle(Color.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(activeDays.count)")
                                .font(.title3.bold().monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                            Text("天").font(.caption2).foregroundStyle(Color.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("日均里程").font(.caption).foregroundStyle(Color.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(activeDays.isEmpty ? "—" : String(format: "%.1f", avgKm))
                                .font(.title3.bold().monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                            Text("km").font(.caption2).foregroundStyle(Color.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Text("\(startDash) – \(todayDash)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.secondary)
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

            // 365 天年度热力图（单 Canvas 高性能渲染）
            YearRideHeatmapCard(todayDash: todayDash, days: days, tireFactor: 1.0)

            // 近 12 月里程趋势分布
            VStack(alignment: .leading, spacing: 10) {
                Text("月度趋势")
                    .font(.headline)
                    .padding(.horizontal, 2)

                let monthPairs: [(monthKey: String, km: Double)] = last12Months.map { key in
                    let sumKm = days.filter { $0.dateDash.hasPrefix(key) }.reduce(0.0) { $0 + $1.mileageKm }
                    return (key, sumKm)
                }
                let maxMonthKm = max(1.0, monthPairs.map(\.km).max() ?? 1.0)

                VStack(spacing: 10) {
                    ForEach(Array(monthPairs.reversed()), id: \.monthKey) { item in
                        Button {
                            if let d = ZeehoCloudClient.parseDate(item.monthKey + "-01", "yyyy-MM-dd") {
                                periodMode = .month
                                Task { await reloadMonth(d) }
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Text(item.monthKey.replacingOccurrences(of: "-", with: "."))
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(Color.secondary)
                                    .frame(width: 58, alignment: .leading)

                                GeometryReader { geo in
                                    let ratio = min(1.0, max(0.0, item.km / maxMonthKm))
                                    ZStack(alignment: .leading) {
                                        Capsule().fill(Color.primary.opacity(0.07))
                                        if item.km > 0 {
                                            Capsule()
                                                .fill(Color.accentColor)
                                                .frame(width: max(8, geo.size.width * CGFloat(ratio)))
                                        }
                                    }
                                }
                                .frame(height: 10)

                                Text(String(format: "%.1f km", item.km))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(item.km > 0 ? Color.primary : Color.secondary)
                                    .frame(width: 66, alignment: .trailing)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
        }
    }

    // MARK: - 辅助操作

    private func shiftMonth(by delta: Int) {
        guard let next = Calendar.current.date(byAdding: .month, value: delta, to: appState.selectedRideMonth) else { return }
        Task { await reloadMonth(next) }
    }

    private func reloadMonth(_ target: Date) async {
        isReloadingMonth = true
        await appState.reloadMonthRides(month: target)
        isReloadingMonth = false
    }

    private func refreshCurrentPeriod() async {
        if periodMode == .month {
            await reloadMonth(appState.selectedRideMonth)
        } else {
            await appState.reloadYearRidesIfNeeded(force: true)
        }
    }

    // MARK: - 公共格式化与运动学统计工具

    static func formatMinutes(_ mins: Int) -> String {
        guard mins > 0 else { return "0 min" }
        if mins >= 60 {
            let h = mins / 60
            let m = mins % 60
            return m > 0 ? "\(h)h \(m)m" : "\(h)h"
        }
        return "\(mins) min"
    }

    static func dayRowTitle(_ dateDash: String) -> String {
        let short = dateDash.count >= 10 ? String(dateDash.dropFirst(5)).replacingOccurrences(of: "-", with: ".") : dateDash
        let wd = weekdayChineseLabel(dateDash)
        return wd.isEmpty ? short : "\(short) \(wd)"
    }

    static func weekdayChineseLabel(_ dateDash: String) -> String {
        guard let d = ZeehoCloudClient.parseDate(dateDash, "yyyy-MM-dd") else { return "" }
        let wd = Calendar.current.component(.weekday, from: d) // 1=Sun ... 7=Sat
        let labels = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        return (wd >= 1 && wd <= 7) ? labels[wd] : ""
    }

    static func shiftDateDash(_ dateDash: String, byDays delta: Int) -> String {
        guard let d = ZeehoCloudClient.parseDate(dateDash, "yyyy-MM-dd"),
              let shifted = Calendar.current.date(byAdding: .day, value: delta, to: d) else { return dateDash }
        return ZeehoCloudClient.formatDate(shifted, "yyyy-MM-dd")
    }

    static func recentYearMonthKeys(endingAt end: Date) -> [String] {
        let cal = Calendar.current
        var out: [String] = []
        for offset in stride(from: 11, through: 0, by: -1) {
            if let d = cal.date(byAdding: .month, value: -offset, to: end) {
                out.append(ZeehoCloudClient.formatDate(d, "yyyy-MM"))
            }
        }
        return out
    }

    static func heatAlpha(forKm km: Double) -> Double {
        if km <= 0 { return 0 }
        if km <= 25 { return 0.32 }
        if km <= 50 { return 0.52 }
        if km <= 100 { return 0.74 }
        return 1.0
    }

    static func aggregateKinematics(
        serverAccel: Int,
        serverBrake: Int,
        serverBend: Int,
        tracks: [RideTrack]
    ) -> (accel: Int, brake: Int, bend: Int, anyEstimated: Bool) {
        var a = 0, b = 0, c = 0, est = false
        for t in tracks {
            let k = RideKinematicsAndSocEngine.cachedAnalyzeTrack(t)
            a += k.accelCount
            b += k.brakeCount
            c += k.bendCount
            if k.hasAnyEstimated { est = true }
        }
        let finalA = max(serverAccel, a)
        let finalB = max(serverBrake, b)
        let finalC = max(serverBend, c)
        let usedEst = est && (finalA > serverAccel || finalB > serverBrake || finalC > serverBend)
        return (finalA, finalB, finalC, usedEst)
    }
}

// MARK: - 原版几何面板 7 列圆点月度热力日历（AndroidRideMonthDots）

private struct MonthHeatDotsView: View {
    let monthDash: String
    let todayDash: String
    let days: [RideDayRecord]
    let tireFactor: Double
    let onTapDate: (String) -> Void

    private struct MonthGridData {
        let year: Int
        let month: Int
        let weeks: [[Int]]
        let kmByDate: [String: Double]
    }

    private func buildGrid() -> MonthGridData {
        let parts = monthDash.split(separator: "-")
        let year = parts.count == 2 ? (Int(parts[0]) ?? 2026) : 2026
        let month = parts.count == 2 ? (Int(parts[1]) ?? 1) : 1
        let cal = Calendar.current
        let firstDate = cal.date(from: DateComponents(year: year, month: month, day: 1)) ?? Date()
        let daysInMonth = cal.range(of: .day, in: .month, for: firstDate)?.count ?? 30
        let firstWeekdayZeroSun = (cal.component(.weekday, from: firstDate) - 1 + 7) % 7 // 0=周日..6=周六

        let kmByDate: [String: Double] = Dictionary(
            days.map { ($0.dateDash, $0.mileageKm * tireFactor) },
            uniquingKeysWith: { max($0, $1) }
        )
        var cells: [Int] = Array(repeating: 0, count: firstWeekdayZeroSun)
        cells.append(contentsOf: 1...daysInMonth)
        while cells.count % 7 != 0 { cells.append(0) }
        let weeks = stride(from: 0, to: cells.count, by: 7).map { Array(cells[$0..<min($0 + 7, cells.count)]) }
        return MonthGridData(year: year, month: month, weeks: weeks, kmByDate: kmByDate)
    }

    var body: some View {
        let grid = buildGrid()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text("少")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.secondary)
                ForEach([0.32, 0.52, 0.74, 1.0], id: \.self) { alpha in
                    Circle()
                        .fill(Color.accentColor.opacity(alpha))
                        .frame(width: 8, height: 8)
                }
                Text("多")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.secondary)
            }

            VStack(spacing: 5) {
                ForEach(Array(grid.weeks.enumerated()), id: \.offset) { _, week in
                    HStack(spacing: 5) {
                        ForEach(Array(week.enumerated()), id: \.offset) { _, dayNum in
                            if dayNum == 0 {
                                Color.clear
                                    .frame(maxWidth: .infinity)
                                    .aspectRatio(1, contentMode: .fit)
                            } else {
                                let dateStr = String(format: "%04d-%02d-%02d", grid.year, grid.month, dayNum)
                                let km = grid.kmByDate[dateStr] ?? 0
                                let alpha = RidesHistoryTabView.heatAlpha(forKm: km)
                                let isFuture = dateStr > todayDash
                                let fillColor: Color = (alpha > 0 && !isFuture)
                                    ? Color.accentColor.opacity(alpha)
                                    : Color.primary.opacity(0.09)

                                Circle()
                                    .fill(fillColor)
                                    .frame(maxWidth: .infinity)
                                    .aspectRatio(1, contentMode: .fit)
                                    .onTapGesture {
                                        if km > 0 && !isFuture {
                                            onTapDate(dateStr)
                                        }
                                    }
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 原版几何面板 365 天年度热力图卡（单 Canvas 极速绘制）

private struct YearRideHeatmapCard: View {
    let todayDash: String
    let days: [RideDayRecord]
    let tireFactor: Double

    var body: some View {
        let kmByDate: [String: Double] = Dictionary(
            days.map { ($0.dateDash, $0.mileageKm * tireFactor) },
            uniquingKeysWith: { max($0, $1) }
        )
        let startDash = RidesHistoryTabView.shiftDateDash(todayDash, byDays: -364)
        let startDate = ZeehoCloudClient.parseDate(startDash, "yyyy-MM-dd") ?? Date()
        let lead = (Calendar.current.component(.weekday, from: startDate) - 1 + 7) % 7
        let totalSlots = lead + 365
        let weekCount = (totalSlots + 6) / 7

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("骑行热力图")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                HStack(spacing: 4) {
                    Text("少").font(.system(size: 10)).foregroundStyle(Color.secondary)
                    ForEach([0.32, 0.52, 0.74, 1.0], id: \.self) { alpha in
                        Circle().fill(Color.accentColor.opacity(alpha)).frame(width: 8, height: 8)
                    }
                    Text("多").font(.system(size: 10)).foregroundStyle(Color.secondary)
                }
            }

            Canvas { ctx, size in
                let gap: CGFloat = 2.2
                let cols = max(1, weekCount)
                let cellW = (size.width - CGFloat(cols - 1) * gap) / CGFloat(cols)
                let cellH = (size.height - 6.0 * gap) / 7.0
                let side = max(2.0, min(cellW, cellH))
                let cal = Calendar.current

                for dayIdx in 0..<365 {
                    let slot = lead + dayIdx
                    let col = slot / 7
                    let row = slot % 7
                    let x = CGFloat(col) * (side + gap)
                    let y = CGFloat(row) * (side + gap)
                    let date = cal.date(byAdding: .day, value: dayIdx, to: startDate) ?? startDate
                    let key = ZeehoCloudClient.formatDate(date, "yyyy-MM-dd")
                    let km = kmByDate[key] ?? 0
                    let alpha = RidesHistoryTabView.heatAlpha(forKm: km)
                    let rect = CGRect(x: x, y: y, width: side, height: side)
                    let rounded = Path(roundedRect: rect, cornerRadius: side * 0.28)
                    let color: Color = alpha > 0 ? Color.accentColor.opacity(alpha) : Color.primary.opacity(0.08)
                    ctx.fill(rounded, with: .color(color))
                }
            }
            .frame(height: 82)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

// MARK: - 驾驶动作一行三列统计组件（急加速 / 急刹车 / 压弯，原版 AndroidRideDrivingStatsOneRow）

private struct RideDrivingStatsOneRowView: View {
    let accel: Int
    let brake: Int
    let bend: Int
    let anyEstimated: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                statCol(title: "急加速", count: accel, tint: .orange)
                statCol(title: "急刹车", count: brake, tint: .red)
                statCol(title: "压弯", count: bend, tint: .cyan)
            }
            if anyEstimated {
                Text("部分指标已结合 GPS 轨迹物理运动学模型补齐")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
        }
    }

    private func statCol(title: String, count: Int, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(count)")
                    .font(.title3.bold().monospacedDigit())
                    .foregroundStyle(count > 0 ? tint : Color.primary)
                Text("次")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 2. 原版几何面板 1:1 复刻「单日骑行详情页」（从首页「今日骑行」或「行程」每日列表 120Hz 顺滑推入）

struct RideDayDetailView: View {
    @EnvironmentObject private var appState: NativeAppState
    let dateDash: String
    @Binding var path: [NativeRoute]

    @State private var isLoadingDay = false
    @State private var expandHours = false
    @State private var expandMoreStats = true

    private var dateDot: String {
        dateDash.replacingOccurrences(of: "-", with: ".")
    }

    private var monthDash: String {
        String(dateDash.prefix(7))
    }

    private var navTitle: String {
        let today = ZeehoCloudClient.formatDate(Date(), "yyyy-MM-dd")
        let yesterday = RidesHistoryTabView.shiftDateDash(today, byDays: -1)
        if dateDash == today { return "今日骑行" }
        if dateDash == yesterday { return "昨日骑行" }
        return RidesHistoryTabView.dayRowTitle(dateDash)
    }

    private var daySummary: RideDayRecord? {
        if let list = appState.rideDaysByMonth[monthDash],
           let hit = list.first(where: { $0.dateDash == dateDash }) {
            return hit
        }
        return appState.rideSummary.monthDays.first(where: { $0.dateDash == dateDash })
    }

    private var dayTracks: [RideTrack] {
        appState.monthRides
            .filter { $0.dayKey == dateDot }
            .sorted { $0.startTimeText > $1.startTimeText }
    }

    var body: some View {
        let tracks = dayTracks
        let tracksKm = tracks.reduce(0.0) { $0 + $1.mileageKm }
        let tracksMins = tracks.reduce(0) { $0 + $1.durationMinutes }
        let tracksMaxSpd = tracks.compactMap(\.maxSpeedKph).max() ?? 0

        let todayDash = ZeehoCloudClient.formatDate(Date(), "yyyy-MM-dd")
        let isToday = (dateDash == todayDash)
        let rawDayKm = max(tracksKm, max(daySummary?.mileageKm ?? 0, isToday ? appState.rideSummary.todayMileageKm : 0))
        let dayKm = rawDayKm
        let dayMins = max(tracksMins, max(daySummary?.durationMinutes ?? 0, isToday ? appState.rideSummary.todayMinutes : 0))
        let dayMaxSpd = max(tracksMaxSpd, max(daySummary?.maxSpeedKph ?? 0, isToday ? appState.rideSummary.todayMaxSpeedKph : 0))

        let monthTotalKm = max(
            appState.rideSummary.monthMileageKm,
            (appState.rideDaysByMonth[monthDash] ?? appState.rideSummary.monthDays).reduce(0.0) { $0 + $1.mileageKm }
        )
        let monthSharePct: Int? = (monthTotalKm > 0 && rawDayKm > 0)
            ? min(100, Int((rawDayKm / monthTotalKm * 100.0).rounded()))
            : nil
        let carbonKg = dayKm * 0.14

        let kin = RidesHistoryTabView.aggregateKinematics(
            serverAccel: daySummary?.accelTimes ?? 0,
            serverBrake: daySummary?.brakeTimes ?? 0,
            serverBend: daySummary?.bendTimes ?? 0,
            tracks: tracks
        )

        ScrollView {
            LazyVStack(spacing: 16) {
                // 1. 六维核心指标卡（2 行 × 3 列，精确复刻原版 AndroidRideDayPage）
                VStack(spacing: 16) {
                    HStack(spacing: 12) {
                        dayMetricCell(title: "里程", value: String(format: "%.1f", dayKm), unit: "km")
                        dayMetricCell(title: "时长", value: RidesHistoryTabView.formatMinutes(dayMins), unit: "")
                        dayMetricCell(title: "最高速度", value: dayMaxSpd > 0 ? String(format: "%.1f", dayMaxSpd) : "—", unit: dayMaxSpd > 0 ? "km/h" : "")
                    }
                    HStack(spacing: 12) {
                        dayMetricCell(title: "行程段数", value: tracks.isEmpty && dayKm <= 0 ? "0" : "\(tracks.count)", unit: "段")
                        dayMetricCell(title: "本月占比", value: monthSharePct.map { "\($0)" } ?? "—", unit: monthSharePct != nil ? "%" : "")
                        dayMetricCell(title: "碳贡献", value: String(format: "%.2f", carbonKg), unit: "kg")
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                // 2. 当日行程分段列表（极轻原生行，点击 120Hz 顺滑进入单次速度与 SOC 详情页）
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("行程记录")
                            .font(.headline)
                        Spacer()
                        if isLoadingDay {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 2)

                    if tracks.isEmpty {
                        Text(isLoadingDay ? "正在拉取当日分段轨迹…" : (dayKm > 0 ? "当日总里程 \(String(format: "%.1f", dayKm)) km，下拉刷新可重试拉取分段轨迹" : "当日暂无骑行记录"))
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, track in
                                Button {
                                    path.append(.rideDetail(track.id))
                                } label: {
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(track.timeSpanTitle)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(Color.primary)
                                            let maxS = track.maxSpeedKph.map { String(format: "极速 %.1f km/h", $0) } ?? "极速 —"
                                            let socPart = track.socUsed.flatMap { $0 > 0 ? String(format: " · 耗电 %.1f%%", $0) : nil } ?? ""
                                            Text("\(track.durationText) · \(maxS)\(socPart)")
                                                .font(.caption)
                                                .foregroundStyle(Color.secondary)
                                        }
                                        Spacer()
                                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                                            Text(String(format: "%.1f", track.mileageKm))
                                                .font(.headline.bold().monospacedDigit())
                                                .foregroundStyle(Color.primary)
                                            Text("km")
                                                .font(.caption2)
                                                .foregroundStyle(Color.secondary)
                                        }
                                        Image(systemName: "chevron.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.secondary.opacity(0.6))
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 13)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if idx < tracks.count - 1 {
                                    Divider().padding(.leading, 16)
                                }
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                }

                // 3. 折叠卡：24 小时时段分布热力网格（原版 AndroidRideHourGrid）
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            expandHours.toggle()
                        }
                    } label: {
                        HStack {
                            Text("时段分布")
                                .font(.headline)
                                .foregroundStyle(Color.primary)
                            Spacer()
                            Text(expandHours ? "收起" : "展开")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            Image(systemName: expandHours ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)

                    if expandHours {
                        if tracks.isEmpty {
                            Text("暂无分时段样本")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        } else {
                            RideDayHourGridView(buckets: Self.computeHourBuckets(tracks: tracks, factor: 1.0))
                        }
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 4. 折叠卡：更多驾驶统计（默认展开，急加速 / 急刹车 / 压弯）
                VStack(alignment: .leading, spacing: 12) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            expandMoreStats.toggle()
                        }
                    } label: {
                        HStack {
                            Text("更多驾驶统计")
                                .font(.headline)
                                .foregroundStyle(Color.primary)
                            Spacer()
                            Text(expandMoreStats ? "收起" : "展开")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            Image(systemName: expandMoreStats ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .buttonStyle(.plain)

                    if expandMoreStats {
                        RideDrivingStatsOneRowView(
                            accel: kin.accel,
                            brake: kin.brake,
                            bend: kin.bend,
                            anyEstimated: kin.anyEstimated
                        )
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 36)
        }
        .scrollBounceBehavior(.always)
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle(navTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    AppleHaptics.light()
                    Task { await fetchDayTracks(includeSummary: true) }
                } label: {
                    if isLoadingDay {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(isLoadingDay)
                .accessibilityLabel("刷新当日行程")
            }
        }
        .task {
            // 先让 120Hz 推页动画完整滑入（~250ms），再按需异步补拉单日分段轨迹，彻底杜绝进页首帧卡顿
            if dayTracks.isEmpty {
                try? await Task.sleep(nanoseconds: 250_000_000)
                await fetchDayTracks(includeSummary: false)
            }
        }
        .refreshable {
            AppleHaptics.light()
            // 使用独立非取消 Task 包裹，彻底避免 SwiftUI 下拉重绘导致 URLSession 被 -999 取消
            await Task { await fetchDayTracks(includeSummary: true) }.value
        }
    }

    private func fetchDayTracks(includeSummary: Bool) async {
        guard !isLoadingDay else { return }
        isLoadingDay = true
        defer { isLoadingDay = false }
        await appState.reloadDayRides(dateDash: dateDash)
        if includeSummary {
            let todayDash = ZeehoCloudClient.formatDate(Date(), "yyyy-MM-dd")
            if dateDash == todayDash {
                await appState.refreshCurrentVehicleDetail(silent: true)
            }
        }
    }

    private func dayMetricCell(title: String, value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.headline.bold().monospacedDigit())
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func computeHourBuckets(tracks: [RideTrack], factor: Double) -> [Double] {
        var buckets = [Double](repeating: 0, count: 24)
        for t in tracks {
            let hhmm = t.timeSpanTitle.prefix(2)
            if let hour = Int(hhmm), (0..<24).contains(hour) {
                buckets[hour] += t.mileageKm * factor
            }
        }
        return buckets
    }
}

private struct RideDayHourGridView: View {
    let buckets: [Double]

    var body: some View {
        VStack(spacing: 5) {
            ForEach(0..<4, id: \.self) { row in
                HStack(spacing: 5) {
                    ForEach(0..<6, id: \.self) { col in
                        let hr = row * 6 + col
                        let km = hr < buckets.count ? buckets[hr] : 0
                        let bg: Color = {
                            if km <= 0 { return Color.primary.opacity(0.06) }
                            if km <= 8 { return Color.accentColor.opacity(0.28) }
                            if km <= 20 { return Color.accentColor.opacity(0.50) }
                            if km <= 35 { return Color.accentColor.opacity(0.74) }
                            return Color.accentColor
                        }()
                        VStack(spacing: 2) {
                            Text(String(format: "%02d", hr))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(km > 20 ? Color.white.opacity(0.85) : Color.secondary)
                            Text(km > 0 ? String(format: "%.1f", km) : "—")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(km > 20 ? Color.white : Color.primary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(bg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
            Text("单位：km（按每段行程起始小时归类）")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        }
    }
}

// MARK: - 3. 单次行程详情页（速度与实数 SOC 双平滑曲线 + 延后挂载交互地图防掉帧 + 驾驶动作详情）

struct RideTrackDetailView: View {
    @EnvironmentObject private var appState: NativeAppState
    let track: RideTrack

    @State private var expandMap = true
    @State private var isMapMounted = false
    @State private var cachedKinematics: RideKinematicsSummary?
    @State private var cachedCurve: RideSocCurveSummary?
    @State private var cachedSafeCoords: [CLLocationCoordinate2D] = []

    var body: some View {
        let scaledKm = track.mileageKm
        let scaledMax = track.maxSpeedKph ?? track.points.map(\.speedKph).max() ?? 0
        let scaledAvg = track.avgSpeedKph ?? (track.durationMinutes > 0 ? scaledKm / (Double(track.durationMinutes) / 60.0) : 0)
        let kin = cachedKinematics ?? RideKinematicsSummary(accelCount: track.accelTimes, accelEstimated: false, brakeCount: track.brakeTimes, brakeEstimated: false, bendCount: track.bendTimes, bendEstimated: false)
        let curve = cachedCurve

        ScrollView {
            VStack(spacing: 16) {
                // 1. 四维核心指标卡
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 14) {
                    metricBlock(title: "里程", value: String(format: "%.1f km", scaledKm))
                    metricBlock(title: "时长", value: track.durationText)
                    metricBlock(title: "最高速度", value: String(format: "%.1f km/h", scaledMax))
                    metricBlock(title: "平均速度", value: String(format: "%.1f km/h", scaledAvg))
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                // 2. 速度与实数 SOC 双平滑曲线卡（1 位小数实数 SOC）
                VStack(alignment: .leading, spacing: 14) {
                    Text("速度与 SOC")
                        .font(.headline)

                    if let curve {
                        HStack(spacing: 16) {
                            HStack(spacing: 5) {
                                Circle().fill(Color.blue).frame(width: 7, height: 7)
                                Text(String(format: "速度 · %.1f–%.1f km/h", curve.minSpeedKph, curve.maxSpeedKph))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.blue)
                            }
                            HStack(spacing: 5) {
                                Circle().fill(Color.green).frame(width: 7, height: 7)
                                if let s0 = curve.startSoc, let s1 = curve.endSoc {
                                    Text(String(format: "SOC 电量 · %.1f%% → %.1f%%", s0, s1))
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(Color.green)
                                } else {
                                    Text("SOC 电量 · --")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                            }
                        }

                        DualSpeedAndSocChartCanvas(summary: curve)
                            .frame(height: 195)
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                            .frame(height: 195)
                            .overlay(ProgressView().controlSize(.small))
                    }

                    HStack {
                        Text(Self.clockLabel(track.startTimeText))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Text(Self.clockLabel(track.endTimeText ?? ""))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }

                    Divider()

                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("碳贡献").font(.caption).foregroundStyle(Color.secondary)
                            Text(String(format: "%.2f kg", scaledKm * 0.14))
                                .font(.headline.bold())
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) {
                            Text("实测 SOC 消耗").font(.caption).foregroundStyle(Color.secondary)
                            Text((curve?.consumedSoc ?? track.socUsed).map { String(format: "%.1f %%", $0) } ?? "--")
                                .font(.headline.bold())
                                .foregroundStyle(Color.green)
                        }
                    }
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                // 3. 交互式骑行轨迹地图卡（推页动画完成后延后 240ms 挂载 Metal Map，彻底消除推页掉帧！）
                if track.hasRoute {
                    VStack(alignment: .leading, spacing: 12) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                expandMap.toggle()
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("骑行轨迹").font(.headline).foregroundStyle(Color.primary)
                                    Text(expandMap ? "收起轨迹地图" : "展开已记录轨迹（\(track.points.count) 个采样点）")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                                Spacer()
                                Image(systemName: expandMap ? "chevron.up.circle" : "chevron.down.circle")
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                        .buttonStyle(.plain)

                        if expandMap {
                            if isMapMounted && cachedSafeCoords.count >= 2 {
                                Map {
                                    MapPolyline(coordinates: cachedSafeCoords)
                                        .stroke(.blue, lineWidth: 4)
                                    if let first = cachedSafeCoords.first {
                                        Marker("起点", systemImage: "flag.fill", coordinate: first)
                                            .tint(.green)
                                    }
                                    if let last = cachedSafeCoords.last {
                                        Marker("终点", systemImage: "flag.checkered", coordinate: last)
                                            .tint(.red)
                                    }
                                }
                                .frame(height: 240)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .transition(.opacity)
                            } else {
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .fill(Color.primary.opacity(0.05))
                                    .frame(height: 240)
                                    .overlay(ProgressView("正在载入轨迹地图…").font(.caption))
                            }

                            if track.startAddress != nil || track.endAddress != nil {
                                VStack(alignment: .leading, spacing: 4) {
                                    if let s = track.startAddress {
                                        Label("起：\(s)", systemImage: "smallcircle.filled.circle")
                                            .font(.caption)
                                            .foregroundStyle(Color.secondary)
                                    }
                                    if let e = track.endAddress {
                                        Label("终：\(e)", systemImage: "mappin.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(Color.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .padding(18)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                }

                // 4. 更多驾驶统计（急加速 / 急刹车 / 压弯）
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("更多驾驶统计")
                            .font(.headline)
                        Spacer()
                        if kin.hasAnyEstimated {
                            Text("轨迹物理模型校准")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.cyan.opacity(0.15), in: Capsule())
                                .foregroundStyle(.cyan)
                        }
                    }

                    RideDrivingStatsOneRowView(
                        accel: kin.accelCount,
                        brake: kin.brakeCount,
                        bend: kin.bendCount,
                        anyEstimated: false
                    )
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(track.timeSpanTitle)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let vin = appState.selectedVehicle?.vinNo ?? ""
            let ledger = BatteryAndRangeStore.shared.records(
                for: vin,
                accountId: appState.activeAccount?.id ?? "",
                ownerAccountId: appState.selectedVehicle?.ownerAccountId ?? ""
            )
            cachedKinematics = RideKinematicsAndSocEngine.cachedAnalyzeTrack(track)
            cachedCurve = RideKinematicsAndSocEngine.buildDualCurve(
                track: track,
                ledgerRecords: ledger,
                currentVehicleSoc: appState.displaySocDouble,
                estimatedFullRangeKm: appState.currentRangeEstimate.fullKm,
                tireFactor: 1.0
            )
            cachedSafeCoords = track.points.map(\.clCoordinate).filter {
                $0.latitude.isFinite && $0.longitude.isFinite &&
                (-85.0...85.0).contains($0.latitude) && (-180.0...180.0).contains($0.longitude)
            }
            if !isMapMounted {
                try? await Task.sleep(nanoseconds: 240_000_000)
                withAnimation(.easeOut(duration: 0.16)) {
                    isMapMounted = true
                }
            }
        }
    }

    private func metricBlock(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(Color.secondary)
            Text(value).font(.title3.bold()).foregroundStyle(Color.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func clockLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let ts = Double(trimmed), ts > 1_000_000_000 {
            let secs = ts > 1e12 ? ts / 1000.0 : ts
            return ZeehoCloudClient.formatDate(Date(timeIntervalSince1970: secs), "HH:mm:ss")
        }
        return trimmed.split(separator: " ").last.map(String.init) ?? trimmed
    }
}

/// 平滑贝塞尔双曲线画布（蓝色速度曲线 + 翠绿色实数 SOC 电量曲线）
private struct DualSpeedAndSocChartCanvas: View {
    let summary: RideSocCurveSummary

    var body: some View {
        Canvas { ctx, size in
            let pts = summary.points
            guard pts.count >= 2 else { return }
            let w = size.width
            let h = size.height
            let topPad: CGFloat = 10
            let botPad: CGFloat = 10
            let plotH = max(10, h - topPad - botPad)

            for frac in [0.0, 0.5, 1.0] {
                let y = topPad + CGFloat(frac) * plotH
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: w, y: y))
                ctx.stroke(grid, with: .color(Color.secondary.opacity(0.18)), lineWidth: 1)
            }

            let maxSpd = max(10.0, summary.maxSpeedKph * 1.08)
            let speedPoints: [CGPoint] = pts.map { p in
                let x = CGFloat(p.progress) * w
                let norm = min(1.0, max(0.0, p.speedKph / maxSpd))
                let y = topPad + (1.0 - CGFloat(norm)) * plotH
                return CGPoint(x: x, y: y)
            }
            let speedPath = Self.smoothPath(through: speedPoints)
            var fillPath = speedPath
            fillPath.addLine(to: CGPoint(x: w, y: h - botPad))
            fillPath.addLine(to: CGPoint(x: 0, y: h - botPad))
            fillPath.closeSubpath()
            ctx.fill(
                fillPath,
                with: .linearGradient(
                    Gradient(colors: [Color.blue.opacity(0.20), Color.blue.opacity(0.01)]),
                    startPoint: CGPoint(x: 0, y: topPad),
                    endPoint: CGPoint(x: 0, y: h)
                )
            )
            ctx.stroke(speedPath, with: .color(Color.blue), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))

            let validSocs = pts.compactMap(\.socPercent)
            if validSocs.count == pts.count, let lo = validSocs.min(), let hi = validSocs.max() {
                let span = max(1.0, hi - lo)
                let padLo = max(0.0, lo - span * 0.25)
                let padHi = min(100.0, hi + span * 0.25)
                let denom = max(0.5, padHi - padLo)
                let socPoints: [CGPoint] = pts.map { p in
                    let x = CGFloat(p.progress) * w
                    let norm = ((p.socPercent ?? lo) - padLo) / denom
                    let y = topPad + (1.0 - CGFloat(min(1.0, max(0.0, norm)))) * plotH
                    return CGPoint(x: x, y: y)
                }
                let socPath = Self.smoothPath(through: socPoints)
                ctx.stroke(socPath, with: .color(Color.green), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round, dash: [6, 3]))
            }
        }
    }

    private static func smoothPath(through points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        if points.count == 2 {
            path.addLine(to: points[1])
            return path
        }
        for i in 0..<(points.count - 1) {
            let p0 = i > 0 ? points[i - 1] : points[i]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = (i + 2 < points.count) ? points[i + 2] : p2
            let cp1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6.0, y: p1.y + (p2.y - p0.y) / 6.0)
            let cp2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6.0, y: p2.y - (p3.y - p1.y) / 6.0)
            path.addCurve(to: p2, control1: cp1, control2: cp2)
        }
        return path
    }
}
