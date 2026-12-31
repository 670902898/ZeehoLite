import CoreLocation
import MapKit
import SwiftUI

/// Tab 1：今日行程与整月全部行程页（支持今日摘要、月度分页全量轨迹、轨迹压弯/急加速/急刹运动学汇总与荧光缩略轨迹）
struct TodayAndRidesTabView: View {
    @EnvironmentObject private var appState: NativeAppState
    @Binding var path: [NativeRoute]
    let initialShowAllMonth: Bool

    enum ScopeMode: String, CaseIterable, Identifiable {
        case today = "今日行程"
        case month = "整月行程"
        var id: String { rawValue }
    }

    @State private var scopeMode: ScopeMode = .today
    @State private var isReloading = false
    @State private var selectedMonthDayDash: String? = nil
    @State private var loadingDayDash: String? = nil

    private var todayDash: String {
        ZeehoCloudClient.formatDate(Date(), "yyyy-MM-dd")
    }

    private var todayKey: String {
        ZeehoCloudClient.formatDate(Date(), "yyyy.MM.dd")
    }

    private var todayTracks: [RideTrack] {
        appState.monthRides.filter { $0.dayKey == todayKey }
    }

    private var displayedTracks: [RideTrack] {
        if scopeMode == .today { return todayTracks }
        if let dayDash = selectedMonthDayDash {
            let dot = dayDash.replacingOccurrences(of: "-", with: ".")
            return appState.monthRides.filter { $0.dayKey == dot }
        }
        return appState.monthRides
    }

    private struct DaySectionItem: Identifiable {
        let dayDot: String
        let dayDash: String
        let daySummary: RideDayRecord?
        let tracks: [RideTrack]
        var id: String { dayDot }
    }

    /// 融合 myRideInfo 返回的每日记录（monthDays）与 ridetrack_v2 分段轨迹，确保所有骑行日全部可见
    private var daySections: [DaySectionItem] {
        let tracksByDay = Dictionary(grouping: displayedTracks) { $0.dayKey }
        if scopeMode == .today {
            let todaySummary = appState.rideSummary.monthDays.first(where: { $0.dateDot == todayKey })
            let tracks = (tracksByDay[todayKey] ?? []).sorted { $0.startTimeText > $1.startTimeText }
            if tracks.isEmpty && (todaySummary?.mileageKm ?? 0) <= 0 { return [] }
            return [DaySectionItem(dayDot: todayKey, dayDash: todayDash, daySummary: todaySummary, tracks: tracks)]
        }

        var summaryByDot: [String: RideDayRecord] = [:]
        for d in appState.rideSummary.monthDays {
            if let filterDash = selectedMonthDayDash, d.dateDash != filterDash { continue }
            summaryByDot[d.dateDot] = d
        }
        var allDots = Set(tracksByDay.keys)
        allDots.formUnion(summaryByDot.keys)

        return allDots.sorted(by: >).map { dot in
            let dash = dot.replacingOccurrences(of: ".", with: "-")
            let tracks = (tracksByDay[dot] ?? []).sorted { $0.startTimeText > $1.startTimeText }
            return DaySectionItem(dayDot: dot, dayDash: dash, daySummary: summaryByDot[dot], tracks: tracks)
        }
    }

    private var aggregatedKinematics: (accel: Int, brake: Int, bend: Int, anyEstimated: Bool) {
        let tracks = displayedTracks
        if tracks.isEmpty && scopeMode == .today {
            let d = appState.rideSummary.monthDays.first(where: { $0.dateDot == todayKey })
            return (
                max(appState.rideSummary.accelTimes, d?.accelTimes ?? 0),
                max(appState.rideSummary.brakeTimes, d?.brakeTimes ?? 0),
                max(appState.rideSummary.bendTimes, d?.bendTimes ?? 0),
                false
            )
        }
        var a = 0, b = 0, c = 0, est = false
        for t in tracks {
            let k = RideKinematicsAndSocEngine.cachedAnalyzeTrack(t)
            a += k.accelCount
            b += k.brakeCount
            c += k.bendCount
            if k.hasAnyEstimated { est = true }
        }
        if scopeMode == .today {
            if appState.rideSummary.accelTimes > a { a = appState.rideSummary.accelTimes }
            if appState.rideSummary.brakeTimes > b { b = appState.rideSummary.brakeTimes }
            if appState.rideSummary.bendTimes > c { c = appState.rideSummary.bendTimes }
        } else if selectedMonthDayDash == nil {
            if appState.rideSummary.accelTimes > a { a = appState.rideSummary.accelTimes }
            if appState.rideSummary.brakeTimes > b { b = appState.rideSummary.brakeTimes }
            if appState.rideSummary.bendTimes > c { c = appState.rideSummary.bendTimes }
        }
        return (a, b, c, est)
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                headerAndScopeBar
                summaryHeroCard
                kinematicsSummaryCard

                if scopeMode == .month && !appState.rideSummary.monthDays.isEmpty {
                    monthActiveDaysRibbon
                }

                if isReloading && daySections.isEmpty {
                    ProgressView("正在拉取完整行程记录…")
                        .padding(.vertical, 40)
                } else if daySections.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath")
                            .font(.system(size: 44))
                            .foregroundStyle(Color.secondary)
                        Text(scopeMode == .today ? "今日暂无骑行记录" : "该月暂无骑行记录")
                            .font(.headline)
                        if scopeMode == .today && (!appState.monthRides.isEmpty || !appState.rideSummary.monthDays.isEmpty) {
                            let cnt = max(appState.monthRides.count, appState.rideSummary.monthDays.count)
                            Button("查看本月骑行记录（共 \(cnt) 项）") {
                                withAnimation(.spring(duration: 0.25)) {
                                    scopeMode = .month
                                }
                            }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 42)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                } else {
                    ForEach(daySections) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(section.dayDot)
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(Color.secondary)
                                Spacer()
                                let tracksKm = section.tracks.reduce(0.0) { $0 + $1.mileageKm }
                                let dayKm = max(tracksKm, section.daySummary?.mileageKm ?? 0) * appState.rearTireSpec.factor
                                Text(String(format: "%d 段 · %.1f km", section.tracks.count, dayKm))
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            .padding(.horizontal, 4)

                            if section.tracks.isEmpty {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        let km = (section.daySummary?.mileageKm ?? 0) * appState.rearTireSpec.factor
                                        let mins = section.daySummary?.durationMinutes ?? 0
                                        Text(String(format: "当日骑行 %.1f km · %d 分钟", km, mins))
                                            .font(.subheadline.weight(.semibold))
                                        Text("点击右侧按日加载该天分段轨迹与压弯统计")
                                            .font(.caption2)
                                            .foregroundStyle(Color.secondary)
                                    }
                                    Spacer()
                                    if loadingDayDash == section.dayDash {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Button("加载轨迹") {
                                            Task {
                                                loadingDayDash = section.dayDash
                                                await appState.reloadDayRides(dateDash: section.dayDash)
                                                loadingDayDash = nil
                                            }
                                        }
                                        .font(.caption.weight(.semibold))
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                    }
                                }
                                .padding(14)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            } else {
                                ForEach(section.tracks) { track in
                                    Button {
                                        path.append(.rideDetail(track.id))
                                    } label: {
                                        RideTrackRowCard(track: track, tireFactor: appState.rearTireSpec.factor)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 36)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(initialShowAllMonth ? "历史骑行轨迹" : "今日行程")
        .navigationBarTitleDisplayMode(initialShowAllMonth ? .inline : .large)
        .task {
            if initialShowAllMonth {
                scopeMode = .month
            }
            if appState.monthRides.isEmpty && appState.rideSummary.monthDays.isEmpty {
                await reloadMonth(appState.selectedRideMonth)
            } else if scopeMode == .today && todayTracks.isEmpty {
                await appState.reloadDayRides(dateDash: todayDash)
            }
        }
        .refreshable {
            if scopeMode == .today {
                await appState.reloadDayRides(dateDash: todayDash)
                await reloadMonth(appState.selectedRideMonth)
            } else {
                await reloadMonth(appState.selectedRideMonth)
            }
        }
    }

    private var monthActiveDaysRibbon: some View {
        let days = appState.rideSummary.monthDays
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("本月骑行日历（共 \(days.count) 天有骑行）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if selectedMonthDayDash != nil {
                    Button("显示整月") {
                        selectedMonthDayDash = nil
                    }
                    .font(.caption.weight(.semibold))
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(days) { day in
                        let selected = selectedMonthDayDash == day.dateDash
                        let shortDay = String(day.dateDash.suffix(2))
                        Button {
                            if selected {
                                selectedMonthDayDash = nil
                            } else {
                                selectedMonthDayDash = day.dateDash
                                let dot = day.dateDot
                                if !appState.monthRides.contains(where: { $0.dayKey == dot }) {
                                    Task {
                                        loadingDayDash = day.dateDash
                                        await appState.reloadDayRides(dateDash: day.dateDash)
                                        loadingDayDash = nil
                                    }
                                }
                            }
                        } label: {
                            VStack(spacing: 3) {
                                Text("\(shortDay)日")
                                    .font(.caption.weight(.bold))
                                Text(String(format: "%.1fkm", day.mileageKm * appState.rearTireSpec.factor))
                                    .font(.system(size: 10))
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(selected ? Color.accentColor : Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(selected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var headerAndScopeBar: some View {
        HStack(spacing: 12) {
            Picker("范围", selection: $scopeMode) {
                ForEach(ScopeMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if scopeMode == .month {
                HStack(spacing: 6) {
                    Button {
                        shiftMonth(by: -1)
                    } label: {
                        Image(systemName: "chevron.left.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                    }

                    Text(ZeehoCloudClient.formatDate(appState.selectedRideMonth, "yyyy.MM"))
                        .font(.subheadline.monospacedDigit().weight(.semibold))

                    Button {
                        shiftMonth(by: 1)
                    } label: {
                        Image(systemName: "chevron.right.circle.fill")
                            .font(.title3)
                            .foregroundStyle(canMoveNextMonth ? Color.accentColor : Color.secondary.opacity(0.3))
                    }
                    .disabled(!canMoveNextMonth)
                }
            }
        }
    }

    private var canMoveNextMonth: Bool {
        let curMonth = ZeehoCloudClient.formatDate(Date(), "yyyy.MM")
        let selMonth = ZeehoCloudClient.formatDate(appState.selectedRideMonth, "yyyy.MM")
        return selMonth < curMonth
    }

    private func shiftMonth(by delta: Int) {
        guard let next = Calendar.current.date(byAdding: .month, value: delta, to: appState.selectedRideMonth) else { return }
        selectedMonthDayDash = nil
        Task { await reloadMonth(next) }
    }

    private func reloadMonth(_ target: Date) async {
        isReloading = true
        await appState.reloadMonthRides(month: target)
        isReloading = false
    }

    private var summaryHeroCard: some View {
        let factor = appState.rearTireSpec.factor
        let s = appState.rideSummary
        let tracksKm = displayedTracks.reduce(0.0) { $0 + $1.mileageKm }
        let tracksMins = displayedTracks.reduce(0) { $0 + $1.durationMinutes }
        let tracksPeak = displayedTracks.compactMap(\.maxSpeedKph).max() ?? 0

        let km: Double = scopeMode == .today
            ? max(s.todayMileageKm, tracksKm) * factor
            : max(s.monthMileageKm, tracksKm) * factor
        let mins: Int = scopeMode == .today
            ? max(s.todayMinutes, tracksMins)
            : max(s.monthMinutes, tracksMins)
        let maxSpd: Double = scopeMode == .today
            ? max(s.todayMaxSpeedKph, tracksPeak) * factor
            : max(s.monthMaxSpeedKph, tracksPeak) * factor
        let countLabel = scopeMode == .today
            ? "\(todayTracks.count) 段行程"
            : "\(max(s.monthRideDays, max(s.monthDays.count, daySections.count))) 骑行天 / \(appState.monthRides.count) 段"

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(scopeMode == .today ? "今日骑行总览" : "月度骑行总览")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text(countLabel)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .foregroundStyle(Color.accentColor)
            }

            HStack(alignment: .lastTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("累计里程").font(.caption2).foregroundStyle(Color.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(String(format: "%.1f", km))
                            .font(.system(size: 38, weight: .bold, design: .rounded))
                        Text("km").font(.subheadline).foregroundStyle(Color.secondary)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text("骑行时长").font(.caption2).foregroundStyle(Color.secondary)
                    Text(mins >= 60 ? "\(mins / 60)h \(mins % 60)m" : "\(mins) min")
                        .font(.title3.bold())
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text("最高车速").font(.caption2).foregroundStyle(Color.secondary)
                    Text(maxSpd > 0 ? String(format: "%.1f km/h", maxSpd) : "--")
                        .font(.title3.bold())
                }
            }
        }
        .padding(18)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var kinematicsSummaryCard: some View {
        let kin = aggregatedKinematics
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("驾驶动作统计")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if kin.anyEstimated {
                    Text("含轨迹运动学解析")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                }
            }

            HStack(spacing: 10) {
                kinematicsTile(title: "急加速", count: kin.accel, icon: "bolt.fill", tint: .orange)
                kinematicsTile(title: "急刹车", count: kin.brake, icon: "exclamationmark.octagon.fill", tint: .red)
                kinematicsTile(title: "压弯", count: kin.bend, icon: "arrow.turn.right.up", tint: .cyan)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func kinematicsTile(title: String, count: Int, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.caption).foregroundStyle(tint)
                Text(title).font(.caption).foregroundStyle(Color.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(count)").font(.title2.bold()).foregroundStyle(Color.primary)
                Text("次").font(.caption).foregroundStyle(Color.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

/// 列表单次骑行卡片（含荧光青色缩略轨迹 Canvas 与运动学小徽章）
private struct RideTrackRowCard: View {
    let track: RideTrack
    let tireFactor: Double

    var body: some View {
        let kin = RideKinematicsAndSocEngine.cachedAnalyzeTrack(track)
        let scaledKm = track.mileageKm * tireFactor
        let scaledMax = track.maxSpeedKph.map { $0 * tireFactor }

        HStack(spacing: 14) {
            MiniTrajectoryPreview(points: track.points)
                .frame(width: 68, height: 68)
                .background(Color.black.opacity(0.86), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .drawingGroup()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(track.timeSpanTitle)
                        .font(.headline)
                        .foregroundStyle(Color.primary)
                    Spacer()
                    Text(String(format: "%.1f km", scaledKm))
                        .font(.headline.bold())
                        .foregroundStyle(Color.accentColor)
                }

                HStack(spacing: 10) {
                    Text(track.durationText)
                    if let maxSpd = scaledMax {
                        Text(String(format: "极速 %.1f km/h", maxSpd))
                    }
                    if kin.bendCount > 0 {
                        Text("压弯 \(kin.bendCount)")
                            .foregroundStyle(.cyan)
                    }
                    if kin.accelCount > 0 {
                        Text("急加速 \(kin.accelCount)")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                .foregroundStyle(Color.secondary)

                if let sAddr = track.startAddress ?? track.endAddress {
                    let tailText: String = {
                        if let endAddr = track.endAddress, endAddr != sAddr {
                            return " → \(endAddr)"
                        }
                        return ""
                    }()
                    Text("\(sAddr)\(tailText)")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct MiniTrajectoryPreview: View {
    let points: [RideCoordinate]

    var body: some View {
        Canvas { ctx, size in
            guard points.count >= 2 else { return }
            let lats = points.map(\.latitude)
            let lons = points.map(\.longitude)
            guard let minLat = lats.min(), let maxLat = lats.max(),
                  let minLon = lons.min(), let maxLon = lons.max() else { return }
            let dLat = max(0.0004, maxLat - minLat)
            let dLon = max(0.0004, maxLon - minLon)
            let pad: CGFloat = 10
            let w = max(1, size.width - pad * 2)
            let h = max(1, size.height - pad * 2)

            func mapPt(_ c: RideCoordinate) -> CGPoint {
                let x = pad + CGFloat((c.longitude - minLon) / dLon) * w
                let y = pad + (1.0 - CGFloat((c.latitude - minLat) / dLat)) * h
                return CGPoint(x: x, y: y)
            }

            var path = Path()
            path.move(to: mapPt(points[0]))
            for pt in points.dropFirst() {
                path.addLine(to: mapPt(pt))
            }
            ctx.stroke(path, with: .color(.cyan.opacity(0.32)), style: StrokeStyle(lineWidth: 4.5, lineCap: .round, lineJoin: .round))
            ctx.stroke(path, with: .color(.cyan), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
        }
    }
}

/// 单次行程详情页（速度与实数 SOC 双平滑曲线图 + 实测 SOC 消耗 + 交互轨迹地图 + 急加速/急刹车/压弯详情）
struct RideTrackDetailView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var batteryStore = BatteryAndRangeStore.shared
    let track: RideTrack

    @State private var expandMap = true

    var body: some View {
        let factor = appState.rearTireSpec.factor
        let scaledKm = track.mileageKm * factor
        let scaledMax = (track.maxSpeedKph ?? track.points.map(\.speedKph).max() ?? 0) * factor
        let scaledAvg = (track.avgSpeedKph ?? (track.durationMinutes > 0 ? scaledKm / (Double(track.durationMinutes) / 60.0) : 0)) * factor
        let kin = RideKinematicsAndSocEngine.cachedAnalyzeTrack(track)

        let vin = appState.selectedVehicle?.vinNo ?? ""
        let ledger = batteryStore.records(for: vin, accountId: appState.activeAccount?.id ?? "", ownerAccountId: appState.selectedVehicle?.ownerAccountId ?? "")
        let curve = RideKinematicsAndSocEngine.buildDualCurve(
            track: track,
            ledgerRecords: ledger,
            currentVehicleSoc: appState.displaySocDouble,
            estimatedFullRangeKm: appState.currentRangeEstimate.fullKm,
            tireFactor: factor
        )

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
                            Text(curve.consumedSoc.map { String(format: "%.1f %%", $0) } ?? "--")
                                .font(.headline.bold())
                                .foregroundStyle(Color.green)
                        }
                    }
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                // 3. 交互式骑行轨迹地图卡
                if track.hasRoute {
                    VStack(alignment: .leading, spacing: 12) {
                        Button {
                            withAnimation(.spring(duration: 0.25)) {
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
                            let safeCoords = track.points.map(\.clCoordinate).filter {
                                $0.latitude.isFinite && $0.longitude.isFinite &&
                                (-85.0...85.0).contains($0.latitude) && (-180.0...180.0).contains($0.longitude)
                            }
                            if safeCoords.count >= 2 {
                                Map {
                                    MapPolyline(coordinates: safeCoords)
                                        .stroke(.blue, lineWidth: 4)
                                    if let first = safeCoords.first {
                                        Marker("起点", systemImage: "flag.fill", coordinate: first)
                                            .tint(.green)
                                    }
                                    if let last = safeCoords.last {
                                        Marker("终点", systemImage: "flag.checkered", coordinate: last)
                                            .tint(.red)
                                    }
                                }
                                .frame(height: 240)
                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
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

                    HStack(spacing: 12) {
                        detailBehaviorBox(title: "急加速", count: kin.accelCount, estimated: kin.accelEstimated)
                        detailBehaviorBox(title: "急刹车", count: kin.brakeCount, estimated: kin.brakeEstimated)
                        detailBehaviorBox(title: "压弯", count: kin.bendCount, estimated: kin.bendEstimated)
                    }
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
    }

    private func metricBlock(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(Color.secondary)
            Text(value).font(.title3.bold()).foregroundStyle(Color.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailBehaviorBox(title: String, count: Int, estimated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(Color.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(count)").font(.title2.bold()).foregroundStyle(Color.primary)
                Text("次").font(.caption).foregroundStyle(Color.secondary)
            }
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

            // 水平参考网格线
            for frac in [0.0, 0.5, 1.0] {
                let y = topPad + CGFloat(frac) * plotH
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: w, y: y))
                ctx.stroke(grid, with: .color(Color.secondary.opacity(0.18)), lineWidth: 1)
            }

            // 1. 速度平滑曲线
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

            // 2. 实数 SOC 平滑曲线（自适应起止区间放大展示细微斜率变化）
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
