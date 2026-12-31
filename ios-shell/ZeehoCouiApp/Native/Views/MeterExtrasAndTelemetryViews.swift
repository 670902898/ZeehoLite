import CoreLocation
import MapKit
import PhotosUI
import SwiftUI
import UIKit

// MARK: - 1. 胎压监控详情、24h/7d 胎压温度曲线与云端报警上下限设置页

struct TireDetailAndSettingsView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var days7 = false
    @State private var wheels: [TireWheelHistory] = []
    @State private var thresholds: [Int: TireSensorThreshold] = [:]
    @State private var isLoading = true
    @State private var isSavingThreshold = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Picker("统计区间", selection: $days7) {
                    Text("最近 24 小时").tag(false)
                    Text("最近 7 天").tag(true)
                }
                .pickerStyle(.segmented)

                if isLoading && wheels.isEmpty {
                    ProgressView("正在加载胎压实时数据与历史曲线…")
                        .padding(.vertical, 40)
                } else if wheels.isEmpty {
                    ContentUnavailableView(
                        "暂未读取到胎压传感器数据",
                        systemImage: "tirepressure",
                        description: Text("请确认车辆已选配并绑定内置/外置胎压传感器，下拉可重新刷新。")
                    )
                    .padding(.vertical, 40)
                } else {
                    ForEach(wheels) { wheel in
                        wheelCard(wheel)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("胎压监控与曲线")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: days7) { await reload() }
        .refreshable { await reload() }
    }

    private func wheelCard(_ wheel: TireWheelHistory) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: "tirepressure")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    Text(wheel.title)
                        .font(.headline)
                }
                Spacer()
                HStack(spacing: 12) {
                    Text(wheel.pressureBar.map { String(format: "%.2f bar", $0) } ?? "-- bar")
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                    Text(wheel.tempC.map { String(format: "%.1f °C", $0) } ?? "-- °C")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.orange)
                }
            }

            if !wheel.pressurePoints.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("胎压变化趋势 (bar)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        if let lo = wheel.pressurePoints.map(\.value).min(),
                           let hi = wheel.pressurePoints.map(\.value).max() {
                            Text(String(format: "%.2f – %.2f bar", lo, hi))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    SimpleLineChartCanvas(
                        values: wheel.pressurePoints.map(\.value),
                        color: .blue,
                        fixedMin: 0.0,
                        fixedMax: 3.5
                    )
                    .frame(height: 110)
                }
            }

            if !wheel.tempPoints.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("胎温变化趋势 (°C)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        if let lo = wheel.tempPoints.map(\.value).min(),
                           let hi = wheel.tempPoints.map(\.value).max() {
                            Text(String(format: "%.1f – %.1f °C", lo, hi))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    SimpleLineChartCanvas(
                        values: wheel.tempPoints.map(\.value),
                        color: .orange,
                        fixedMin: nil,
                        fixedMax: nil
                    )
                    .frame(height: 96)
                }
            }

            if let th = thresholds[wheel.position] {
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("安全胎压报警区间")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(String(format: "%.1f – %.1f bar", th.safeMin, th.safeMax))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                    HStack(spacing: 12) {
                        Stepper(
                            String(format: "下限 %.1f", th.safeMin),
                            value: Binding(
                                get: { thresholds[wheel.position]?.safeMin ?? th.safeMin },
                                set: { newVal in
                                    let clamped = min((thresholds[wheel.position]?.safeMax ?? th.safeMax) - 0.1, max(th.optionalMin, (newVal * 10).rounded() / 10))
                                    thresholds[wheel.position]?.safeMin = clamped
                                }
                            ),
                            in: th.optionalMin...max(th.optionalMin, th.safeMax - 0.1),
                            step: 0.1
                        )
                        .font(.caption)
                    }

                    HStack(spacing: 12) {
                        Stepper(
                            String(format: "上限 %.1f", th.safeMax),
                            value: Binding(
                                get: { thresholds[wheel.position]?.safeMax ?? th.safeMax },
                                set: { newVal in
                                    let clamped = max((thresholds[wheel.position]?.safeMin ?? th.safeMin) + 0.1, min(th.optionalMax, (newVal * 10).rounded() / 10))
                                    thresholds[wheel.position]?.safeMax = clamped
                                }
                            ),
                            in: min(th.optionalMax, th.safeMin + 0.1)...th.optionalMax,
                            step: 0.1
                        )
                        .font(.caption)
                    }

                    Button {
                        saveThreshold(for: wheel.position)
                    } label: {
                        Text("保存\(wheel.title)报警阈值至云端")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isSavingThreshold)
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func reload() async {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else {
            isLoading = false
            return
        }
        isLoading = true
        let list = await ZeehoCloudClient.shared.fetchTireHistory(
            vin: v.vinNo,
            days7: days7,
            builtIn: v.builtInTirePressure,
            token: acc.token,
            userId: acc.userId
        )
        wheels = list
        for w in list {
            if let sid = w.sensorId, !sid.isEmpty,
               let th = await ZeehoCloudClient.shared.fetchTireSensorThreshold(sensorId: sid, token: acc.token, userId: acc.userId) {
                thresholds[w.position] = th
            }
        }
        isLoading = false
    }

    private func saveThreshold(for position: Int) {
        guard let th = thresholds[position],
              let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isSavingThreshold = true
        Task {
            do {
                try await ZeehoCloudClient.shared.saveTireSensorThreshold(
                    sensorId: th.sensorId,
                    minBar: th.safeMin,
                    maxBar: th.safeMax,
                    token: acc.token,
                    userId: acc.userId
                )
                appState.showToast("胎压报警阈值已保存")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isSavingThreshold = false
        }
    }
}

// MARK: - 2. Z-Link 风格「充放电台账」与电压/温度/SOC 趋势曲线页

struct BatteryHistoryAndTelemetryView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var batteryStore = BatteryAndRangeStore.shared

    private enum RangeWindow: Int, CaseIterable, Identifiable {
        case currentMonth = 0
        case last7Days = 7
        case last30Days = 30

        var id: Int { rawValue }
        var label: String {
            switch self {
            case .currentMonth: return "本月"
            case .last7Days: return "近 7 天"
            case .last30Days: return "近 30 天"
            }
        }
    }

    private enum LedgerTab: String, CaseIterable, Identifiable {
        case all = "全部"
        case charge = "充电"
        case discharge = "放电"
        case curves = "趋势曲线"

        var id: String { rawValue }
    }

    private struct DayGroup: Identifiable {
        let id: String
        let title: String
        let sessions: [BatteryLedgerSession]
    }

    @State private var rangeWindow: RangeWindow = .currentMonth
    @State private var selectedTab: LedgerTab = .all
    @State private var showClearConfirm = false

    private var summary: BatteryLedgerSummary {
        guard let v = appState.selectedVehicle else { return BatteryLedgerSummary() }
        let all = batteryStore.records(
            for: v.vinNo,
            accountId: appState.activeAccount?.id ?? "",
            ownerAccountId: v.ownerAccountId
        )
        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let ratedKwh = appState.currentBatteryPrefs.ratedKwh
        let curOdo = v.totalMileageKm > 0 ? v.totalMileageKm : nil
        let whPerKm = appState.currentRangeEstimate.whPerKm

        switch rangeWindow {
        case .currentMonth:
            return ZLinkBatteryLedgerEngine.analyzeCurrentMonth(
                records: all,
                ratedKwh: ratedKwh,
                currentOdometerKm: curOdo,
                learnedWhPerKm: whPerKm,
                now: now
            )
        case .last7Days:
            return ZLinkBatteryLedgerEngine.analyze(
                records: all,
                sinceMs: nowMs - 7 * 86_400_000,
                ratedKwh: ratedKwh,
                currentOdometerKm: curOdo,
                learnedWhPerKm: whPerKm,
                nowMs: nowMs
            )
        case .last30Days:
            return ZLinkBatteryLedgerEngine.analyze(
                records: all,
                sinceMs: nowMs - 30 * 86_400_000,
                ratedKwh: ratedKwh,
                currentOdometerKm: curOdo,
                learnedWhPerKm: whPerKm,
                nowMs: nowMs
            )
        }
    }

    private func filteredSessions(from ledger: BatteryLedgerSummary) -> [BatteryLedgerSession] {
        switch selectedTab {
        case .all:
            return ledger.sessions
        case .charge:
            return ledger.sessions.filter { $0.kind == .charge }
        case .discharge:
            return ledger.sessions.filter { $0.kind == .discharge }
        case .curves:
            return []
        }
    }

    private func groupedByDay(_ sessions: [BatteryLedgerSession]) -> [DayGroup] {
        var order: [String] = []
        var buckets: [String: [BatteryLedgerSession]] = [:]
        for s in sessions {
            let key = Self.formatDayKey(s.startMs)
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = []
            }
            buckets[key]?.append(s)
        }
        return order.map { key in
            DayGroup(id: key, title: Self.formatDayHeader(key), sessions: buckets[key] ?? [])
        }
    }

    var body: some View {
        let ledger = summary
        let visibleSessions = filteredSessions(from: ledger)
        let dayGroups = groupedByDay(visibleSessions)
        let recs = ledger.cleanedRecords
        let socValues = recs.map(\.soc)
        let voltValues = recs.compactMap(\.v).filter { $0 > 10 && $0 < 200 }
        let tempValues = recs.compactMap(\.temp).filter { $0 != 0 && (-40...120).contains($0) }
        let avgWhPerKm: Double? = {
            guard ledger.totalDischargeKm >= 0.5, ledger.dischargedKwh > 0 else { return nil }
            let val = (ledger.dischargedKwh * 1000.0) / ledger.totalDischargeKm
            return (10.0...250.0).contains(val) ? val : nil
        }()
        let greenAccent = Color(red: 0.22, green: 0.86, blue: 0.52)

        ScrollView {
            VStack(spacing: 16) {
                // 1. 时间范围切换（默认「本月」，与电池详情页 1:1 同源一致）
                Picker("统计区间", selection: $rangeWindow) {
                    ForEach(RangeWindow.allCases) { w in
                        Text(w.label).tag(w)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: rangeWindow) { _, _ in
                    AppleHaptics.selection()
                }

                // 2. Z-Link 风格充放电总览卡
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("\(rangeWindow.label)充放电统计")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Text("共 \(ledger.sessions.count) 笔记录")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }

                    HStack(spacing: 12) {
                        ledgerMetricBox(
                            title: "充电 \(ledger.chargeSessions) 次",
                            value: String(format: "+%.2f", ledger.chargedKwh),
                            unit: "kWh",
                            tint: greenAccent
                        )
                        ledgerMetricBox(
                            title: "放电 \(ledger.dischargeTrips) 趟",
                            value: String(format: "-%.2f", ledger.dischargedKwh),
                            unit: "kWh",
                            tint: .blue
                        )
                    }

                    if ledger.totalDischargeKm >= 0.3 || avgWhPerKm != nil {
                        Divider().opacity(0.35)
                        HStack {
                            Label(String(format: "台账记录里程 %.1f km", ledger.totalDischargeKm), systemImage: "road.lanes")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Color.secondary)
                            Spacer()
                            if let wh = avgWhPerKm {
                                Text(String(format: "实测 %.1f Wh/km", wh))
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 3. 分类筛选（全部 / 充电 / 放电 / 趋势曲线）
                Picker("视图筛选", selection: $selectedTab) {
                    ForEach(LedgerTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: selectedTab) { _, _ in
                    AppleHaptics.selection()
                }

                if selectedTab == .curves {
                    if recs.isEmpty {
                        ContentUnavailableView(
                            "暂无趋势采样",
                            systemImage: "chart.xyaxis.line",
                            description: Text("App 前台刷新、连接蓝牙 BMS 或后台采集后，会自动生成去噪后的电量/电压/温度曲线。")
                        )
                        .padding(.vertical, 36)
                    } else {
                        chartCard(
                            title: "电量 (SOC %) 趋势",
                            subtitle: String(format: "共 %d 个点 · %.0f%% – %.0f%%", recs.count, socValues.min() ?? 0, socValues.max() ?? 0),
                            values: socValues,
                            color: .green,
                            fixedMin: 0,
                            fixedMax: 100
                        )

                        if voltValues.count >= 2 {
                            chartCard(
                                title: "电池总压 (V) 趋势",
                                subtitle: String(format: "%.2f V – %.2f V", voltValues.min() ?? 0, voltValues.max() ?? 0),
                                values: voltValues,
                                color: .blue,
                                fixedMin: nil,
                                fixedMax: nil
                            )
                        }

                        if tempValues.count >= 2 {
                            chartCard(
                                title: "电池温度 (°C) 趋势",
                                subtitle: String(format: "%.1f °C – %.1f °C", tempValues.min() ?? 0, tempValues.max() ?? 0),
                                values: tempValues,
                                color: .orange,
                                fixedMin: nil,
                                fixedMax: nil
                            )
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            Text("最新遥测采样（近 20 条）")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                let recent = Array(recs.suffix(20).reversed())
                                ForEach(Array(recent.enumerated()), id: \.element.t) { idx, rec in
                                    HStack(spacing: 10) {
                                        Text(Self.formatClock(rec.t))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(Color.secondary)
                                        Spacer()
                                        Text(String(format: "%.1f%%", rec.soc))
                                            .font(.caption.bold().monospacedDigit())
                                            .foregroundStyle(rec.chg == 1 ? greenAccent : .primary)
                                        if let v = rec.v {
                                            Text(String(format: "%.1fV", v))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(Color.secondary)
                                        }
                                        if let w = rec.w, abs(w) >= 10 {
                                            Text(String(format: "%.0fW", abs(w)))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(rec.chg == 1 ? greenAccent : .orange)
                                        }
                                        if rec.odo > 1 {
                                            Text(String(format: "%.1fkm", rec.odo))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(Color.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    if idx < recent.count - 1 {
                                        Divider().padding(.leading, 14)
                                    }
                                }
                            }
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
                } else if dayGroups.isEmpty {
                    ContentUnavailableView(
                        selectedTab == .charge ? "暂无充电记录" : (selectedTab == .discharge ? "暂无放电趟次" : "暂无充放电台账"),
                        systemImage: selectedTab == .charge ? "bolt.batteryblock" : "scooter",
                        description: Text("充电或骑行（≥0.3 km）产生有效电量变化后，台账会自动按单次充电与单趟骑行精准归并。")
                    )
                    .padding(.vertical, 36)
                } else {
                    ForEach(dayGroups) { group in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(group.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                ForEach(Array(group.sessions.enumerated()), id: \.element.id) { idx, session in
                                    sessionRow(session, greenAccent: greenAccent)
                                    if idx < group.sessions.count - 1 {
                                        Divider().padding(.leading, 56)
                                    }
                                }
                            }
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle("充放电台账")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !recs.isEmpty {
                    Button("清空") {
                        AppleHaptics.light()
                        showClearConfirm = true
                    }
                    .foregroundStyle(.red)
                }
            }
        }
        .alert("清空本地充放电台账？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("确认清空", role: .destructive) {
                if let vin = appState.selectedVehicle?.vinNo {
                    batteryStore.clearRecords(for: vin)
                    appState.recomputeDerivedMetrics()
                    AppleHaptics.success()
                    appState.showToast("已清空本地充放电台账，将重新精准累计")
                }
            }
        } message: {
            Text("仅清空本机保存的电池采样与充放电台账，不影响极核云端行程记录与已锁定的电池铭牌参数。")
        }
    }

    private func ledgerMetricBox(title: String, value: String, unit: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.title2.bold().monospacedDigit())
                    .foregroundStyle(tint)
                Text(unit)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.tertiarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func sessionRow(_ s: BatteryLedgerSession, greenAccent: Color) -> some View {
        let isCharge = s.kind == .charge
        let tint: Color = isCharge ? greenAccent : .blue
        let socRangeText = String(format: "%.0f%% → %.0f%%", s.startSoc, s.endSoc)
        let deltaText = isCharge
            ? String(format: "+%.0f%%", s.deltaSoc)
            : String(format: "-%.0f%%", s.deltaSoc)
        let energyText = isCharge
            ? String(format: "+%.2f kWh", s.energyKwh)
            : String(format: "-%.2f kWh", s.energyKwh)

        return HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(tint.opacity(0.16))
                    .frame(width: 36, height: 36)
                Image(systemName: isCharge ? "bolt.fill" : "scooter")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(Self.formatSpanShort(startMs: s.startMs, endMs: s.endMs))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                    if s.isOngoing {
                        Text("进行中")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(greenAccent.opacity(0.18), in: Capsule())
                            .foregroundStyle(greenAccent)
                    }
                }
                HStack(spacing: 6) {
                    Text("\(socRangeText) (\(deltaText))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                    Text("·")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    Text(s.formattedDuration)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    if !isCharge && s.distanceKm >= 0.3 {
                        Text(String(format: "· %.1f km", s.distanceKm))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }
                }
            }

            Spacer(minLength: 6)

            VStack(alignment: .trailing, spacing: 3) {
                Text(energyText)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(isCharge ? greenAccent : .primary)
                if isCharge, let p = s.peakPowerW, p >= 20 {
                    Text(String(format: "峰值 %.0f W", p))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                } else if !isCharge, let wh = s.whPerKm {
                    Text(String(format: "%.1f Wh/km", wh))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.orange)
                } else if let vEnd = s.endVoltageV {
                    Text(String(format: "%.1f V", vEnd))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func chartCard(title: String, subtitle: String, values: [Double], color: Color, fixedMin: Double?, fixedMax: Double?) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold))
                Spacer()
                Text(subtitle).font(.caption2).foregroundStyle(Color.secondary)
            }
            SimpleLineChartCanvas(values: values, color: color, fixedMin: fixedMin, fixedMax: fixedMax)
                .frame(height: 120)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private static func formatClock(_ ms: Int64) -> String {
        ZeehoCloudClient.formatDate(Date(timeIntervalSince1970: Double(ms) / 1000.0), "MM-dd HH:mm")
    }

    private static func formatSpanShort(startMs: Int64, endMs: Int64) -> String {
        let sDate = Date(timeIntervalSince1970: Double(startMs) / 1000.0)
        let eDate = Date(timeIntervalSince1970: Double(endMs) / 1000.0)
        let sDay = ZeehoCloudClient.formatDate(sDate, "yyyy-MM-dd")
        let eDay = ZeehoCloudClient.formatDate(eDate, "yyyy-MM-dd")
        let sTime = ZeehoCloudClient.formatDate(sDate, "HH:mm")
        let eTime = ZeehoCloudClient.formatDate(eDate, "HH:mm")
        return sDay == eDay ? "\(sTime) – \(eTime)" : "\(sTime) – 次日 \(eTime)"
    }

    private static func formatDayKey(_ ms: Int64) -> String {
        ZeehoCloudClient.formatDate(Date(timeIntervalSince1970: Double(ms) / 1000.0), "yyyy-MM-dd")
    }

    private static func formatDayHeader(_ dayKey: String) -> String {
        let today = ZeehoCloudClient.formatDate(Date(), "yyyy-MM-dd")
        if dayKey == today { return "今天 (\(dayKey))" }
        if let yesterdayDate = Calendar.current.date(byAdding: .day, value: -1, to: Date()),
           dayKey == ZeehoCloudClient.formatDate(yesterdayDate, "yyyy-MM-dd") {
            return "昨天 (\(dayKey))"
        }
        let parts = dayKey.split(separator: "-")
        if parts.count == 3, let m = Int(parts[1]), let d = Int(parts[2]) {
            return "\(m) 月 \(d) 日"
        }
        return dayKey
    }
}

/// 轻量折线趋势图 Canvas（零第三方图表依赖）
struct SimpleLineChartCanvas: View {
    let values: [Double]
    let color: Color
    let fixedMin: Double?
    let fixedMax: Double?

    var body: some View {
        Canvas { ctx, size in
            guard values.count >= 2 else { return }
            let rawLo = fixedMin ?? (values.min() ?? 0)
            let rawHi = fixedMax ?? (values.max() ?? 1)
            let span = max(0.01, rawHi - rawLo)
            let padX: CGFloat = 6
            let padY: CGFloat = 10
            let w = max(1, size.width - padX * 2)
            let h = max(1, size.height - padY * 2)

            for g in [0.0, 0.5, 1.0] {
                let y = padY + h * CGFloat(g)
                var line = Path()
                line.move(to: CGPoint(x: padX, y: y))
                line.addLine(to: CGPoint(x: padX + w, y: y))
                ctx.stroke(line, with: .color(Color.secondary.opacity(0.18)), lineWidth: 0.6)
            }

            var strokePath = Path()
            var fillPath = Path()
            for (i, v) in values.enumerated() {
                let x = padX + w * CGFloat(i) / CGFloat(values.count - 1)
                let norm = min(1.0, max(0.0, (v - rawLo) / span))
                let y = padY + h * CGFloat(1.0 - norm)
                if i == 0 {
                    strokePath.move(to: CGPoint(x: x, y: y))
                    fillPath.move(to: CGPoint(x: x, y: padY + h))
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                } else {
                    strokePath.addLine(to: CGPoint(x: x, y: y))
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                }
            }
            fillPath.addLine(to: CGPoint(x: padX + w, y: padY + h))
            fillPath.closeSubpath()

            ctx.fill(fillPath, with: .color(color.opacity(0.14)))
            ctx.stroke(strokePath, with: .color(color), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
        }
    }
}

// MARK: - 3. 仪表壁纸库（查看云端壁纸、相册选图压缩上传、一键下发仪表并轮询进度、删除）

struct MeterWallpaperGalleryView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var wallpapers: [MeterWallpaperItem] = []
    @State private var isLoading = true
    @State private var isBusy = false
    @State private var applyProgressText = ""
    @State private var pickedItem: PhotosPickerItem?
    @State private var pendingUploadData: Data?
    @State private var uploadName = ""
    @State private var showUploadNameAlert = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("上传新壁纸至极核云端")
                            .font(.headline)
                        Spacer()
                        PhotosPicker(selection: $pickedItem, matching: .images) {
                            Label("选择相册图片", systemImage: "photo.badge.plus")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isBusy)
                    }
                    Text("自动按 16:9 仪表分辨率压缩为 JPG 上传（主页面 2 号槽），审核通过后即可通过 4G 网络下发至车机仪表。")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)

                    if !applyProgressText.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(applyProgressText)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                if isLoading && wallpapers.isEmpty {
                    ProgressView("正在读取车辆云端壁纸库…")
                        .padding(.vertical, 36)
                } else if wallpapers.isEmpty {
                    ContentUnavailableView("暂无云端仪表壁纸", systemImage: "photo.on.rectangle", description: Text("点击上方「选择相册图片」上传您的第一张自定义仪表壁纸。"))
                        .padding(.vertical, 36)
                } else {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        ForEach(wallpapers) { wp in
                            VStack(alignment: .leading, spacing: 8) {
                                AsyncImage(url: URL(string: wp.thumbUrl)) { phase in
                                    switch phase {
                                    case .success(let img):
                                        img.resizable().scaledToFill()
                                    default:
                                        Rectangle().fill(Color(.tertiarySystemFill))
                                            .overlay(Image(systemName: "photo").foregroundStyle(Color.secondary))
                                    }
                                }
                                .frame(height: 100)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                                HStack {
                                    Text(wp.name).font(.caption.weight(.semibold)).lineLimit(1)
                                    Spacer()
                                    if wp.isCurrent {
                                        Text("使用中")
                                            .font(.system(size: 9, weight: .bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.green.opacity(0.18), in: Capsule())
                                            .foregroundStyle(.green)
                                    }
                                }

                                Text(wp.statusText)
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)

                                HStack(spacing: 6) {
                                    Button("应用到仪表") {
                                        applyWallpaper(wp)
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                    .disabled(!wp.canApply || isBusy)

                                    Spacer()

                                    Button(role: .destructive) {
                                        deleteWallpaper(wp)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                    }
                                    .disabled(isBusy)
                                }
                            }
                            .padding(10)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("仪表壁纸库")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            try? await Task.sleep(nanoseconds: 220_000_000)
            await reload()
        }
        .refreshable { await reload() }
        .onChange(of: pickedItem) { _, item in
            guard let item else { return }
            Task {
                if let raw = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: raw),
                   let resized = Self.prepareMeterJPEG(img) {
                    pendingUploadData = resized
                    uploadName = "自定义壁纸"
                    showUploadNameAlert = true
                }
                pickedItem = nil
            }
        }
        .alert("上传壁纸命名", isPresented: $showUploadNameAlert) {
            TextField("壁纸名称（1~15 字）", text: $uploadName)
            Button("取消", role: .cancel) { pendingUploadData = nil }
            Button("立即上传") {
                if let data = pendingUploadData {
                    pendingUploadData = nil
                    uploadWallpaper(data: data, name: uploadName)
                }
            }
        }
    }

    private func reload() async {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else {
            isLoading = false
            return
        }
        isLoading = true
        wallpapers = await ZeehoCloudClient.shared.fetchMeterWallpapers(vin: v.vinNo, token: acc.token, userId: acc.userId)
        isLoading = false
    }

    private func uploadWallpaper(data: Data, name: String) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isBusy = true
        applyProgressText = "正在上传壁纸至云端…"
        Task {
            do {
                try await ZeehoCloudClient.shared.uploadMeterWallpaper(vin: v.vinNo, name: name, jpegData: data, token: acc.token, userId: acc.userId)
                appState.showToast("壁纸已上传至云端，审核通过后可下发")
                await reload()
            } catch {
                appState.showToast(error.localizedDescription)
            }
            applyProgressText = ""
            isBusy = false
        }
    }

    private func applyWallpaper(_ wp: MeterWallpaperItem) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isBusy = true
        applyProgressText = "正在下发「\(wp.name)」至车机仪表…"
        Task {
            do {
                let recId = try await ZeehoCloudClient.shared.applyMeterWallpaper(vin: v.vinNo, wallpaperId: wp.id, token: acc.token, userId: acc.userId)
                if let recId, !recId.isEmpty {
                    for _ in 0..<20 {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        let (pct, st) = await ZeehoCloudClient.shared.pollWallpaperProgress(recordId: recId, token: acc.token, userId: acc.userId)
                        applyProgressText = "下发进度 \(pct)%（状态 \(st.isEmpty ? "同步中" : st)）"
                        if pct >= 100 || st == "2" || st.lowercased().contains("success") { break }
                    }
                }
                appState.showToast("仪表壁纸下发指令已送达")
                await reload()
            } catch {
                appState.showToast(error.localizedDescription)
            }
            applyProgressText = ""
            isBusy = false
        }
    }

    private func deleteWallpaper(_ wp: MeterWallpaperItem) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isBusy = true
        Task {
            do {
                try await ZeehoCloudClient.shared.deleteMeterWallpaper(wallpaperId: wp.id, token: acc.token, userId: acc.userId)
                appState.showToast("已删除壁纸「\(wp.name)」")
                await reload()
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }

    private static func prepareMeterJPEG(_ image: UIImage) -> Data? {
        let targetSize = CGSize(width: 1280, height: 720)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let rendered = renderer.image { _ in
            let scale = max(targetSize.width / max(1, image.size.width), targetSize.height / max(1, image.size.height))
            let drawW = image.size.width * scale
            let drawH = image.size.height * scale
            let origin = CGPoint(x: (targetSize.width - drawW) / 2, y: (targetSize.height - drawH) / 2)
            image.draw(in: CGRect(origin: origin, size: CGSize(width: drawW, height: drawH)))
        }
        return rendered.jpegData(compressionQuality: 0.82)
    }
}

// MARK: - 4. 官方仪表主题商城页（分页预览、我的已购主题、一键下发仪表 useScope=1 与恢复默认主题）

struct MeterThemeShopView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var onlyPurchased = false
    @State private var themes: [MeterThemeItem] = []
    @State private var isLoading = true
    @State private var isApplying = false
    @State private var progressText = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Picker("分类", selection: $onlyPurchased) {
                    Text("官方仪表主题商城").tag(false)
                    Text("我的已购主题").tag(true)
                }
                .pickerStyle(.segmented)

                if !progressText.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(progressText).font(.caption).foregroundStyle(Color.accentColor)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                }

                if isLoading && themes.isEmpty {
                    ProgressView("正在加载官方仪表主题…")
                        .padding(.vertical, 40)
                } else if themes.isEmpty {
                    ContentUnavailableView(
                        onlyPurchased ? "暂无已购仪表主题" : "当前车型暂未返回仪表主题列表",
                        systemImage: "paintbrush.pointed",
                        description: Text("仅 3.0 新仪表（C-link OS）支持在线下发仪表主题。")
                    )
                    .padding(.vertical, 40)
                } else {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        ForEach(themes) { theme in
                            VStack(alignment: .leading, spacing: 8) {
                                AsyncImage(url: URL(string: theme.coverUrl)) { phase in
                                    switch phase {
                                    case .success(let img):
                                        img.resizable().scaledToFill()
                                    default:
                                        Rectangle().fill(Color(.tertiarySystemFill))
                                            .overlay(Image(systemName: "paintbrush").foregroundStyle(Color.secondary))
                                    }
                                }
                                .frame(height: 105)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                                Text(theme.name)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)

                                HStack {
                                    Text(theme.isInUse ? "使用中" : (theme.isPurchased ? "已拥有" : theme.priceText))
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(theme.isInUse ? .green : (theme.canApply ? Color.accentColor : .orange))
                                    Spacer()
                                    if theme.canApply {
                                        Button("应用") {
                                            applyTheme(id: theme.id, name: theme.name)
                                        }
                                        .font(.caption2.weight(.semibold))
                                        .buttonStyle(.borderedProminent)
                                        .controlSize(.mini)
                                        .disabled(isApplying || theme.isInUse)
                                    } else {
                                        Text("仅预览")
                                            .font(.caption2)
                                            .foregroundStyle(Color.secondary)
                                    }
                                }
                            }
                            .padding(10)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("仪表主题商城")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("恢复默认") {
                    applyTheme(id: 0, name: "默认仪表主题")
                }
                .font(.caption)
                .disabled(isApplying)
            }
        }
        .task(id: onlyPurchased) { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else {
            isLoading = false
            return
        }
        isLoading = true
        themes = await ZeehoCloudClient.shared.fetchMeterThemeShop(
            vin: v.vinNo,
            pageNum: 1,
            onlyPurchased: onlyPurchased,
            token: acc.token,
            userId: acc.userId
        )
        isLoading = false
    }

    private func applyTheme(id: Int64, name: String) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isApplying = true
        progressText = "正在下发「\(name)」至仪表…"
        Task {
            do {
                let recId = try await ZeehoCloudClient.shared.applyMeterTheme(vin: v.vinNo, themeId: id, token: acc.token, userId: acc.userId)
                if let recId, !recId.isEmpty {
                    for _ in 0..<25 {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        let (pct, st) = await ZeehoCloudClient.shared.pollThemeProgress(recordId: recId, token: acc.token, userId: acc.userId)
                        progressText = "仪表同步进度 \(pct)%（\(st.isEmpty ? "下发中" : st)）"
                        if pct >= 100 || st == "2" || st.lowercased().contains("success") { break }
                    }
                }
                appState.showToast("已下发「\(name)」至仪表")
                await reload()
            } catch {
                appState.showToast(error.localizedDescription)
            }
            progressText = ""
            isApplying = false
        }
    }
}

// MARK: - 5. 全屏交互式车辆大地图页（支持双指自由缩放/拖拽、+/- 快捷缩放、标准/卫星切换、全览/车辆/我的位置、人车距离与已安装地图导航）

struct VehicleLocationFullMapView: View {
    @EnvironmentObject private var appState: NativeAppState
    @StateObject private var locHelper = FullMapLocationHelper()

    enum CameraFocus: String, CaseIterable, Identifiable {
        case vehicle = "车辆位置"
        case me = "我的位置"
        case both = "人车全览"
        var id: String { rawValue }
    }

    @State private var cameraPosition: MapCameraPosition = .automatic
    @State private var focus: CameraFocus = .vehicle
    @State private var useSatellite = false
    @State private var currentSpanDelta: Double = 0.008
    @State private var isRefreshingLoc = false
    @State private var isMapMounted = false
    @State private var installedMapApps: [InstalledMapNavigator.MapAppOption] = []

    private var vehicleCoordinate: CLLocationCoordinate2D? {
        guard let v = appState.selectedVehicle,
              let lat = v.latitude, let lon = v.longitude,
              lat.isFinite, lon.isFinite,
              (-85.0...85.0).contains(lat),
              (-180.0...180.0).contains(lon),
              (abs(lat) > 0.001 || abs(lon) > 0.001) else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private var distanceText: String? {
        guard let vc = vehicleCoordinate, let mc = locHelper.coordinate else { return nil }
        let d = CLLocation(latitude: vc.latitude, longitude: vc.longitude)
            .distance(from: CLLocation(latitude: mc.latitude, longitude: mc.longitude))
        if d >= 1000 {
            return String(format: "人车直线距离 %.2f km", d / 1000.0)
        }
        return String(format: "人车直线距离 %.0f m", d)
    }

    private var cameraTriggerKey: String {
        let vLat = vehicleCoordinate?.latitude ?? 0
        let vLon = vehicleCoordinate?.longitude ?? 0
        let mLat = locHelper.coordinate?.latitude ?? 0
        let mLon = locHelper.coordinate?.longitude ?? 0
        return "\(focus.rawValue)|\(String(format: "%.5f,%.5f", vLat, vLon))|\(String(format: "%.4f,%.4f", mLat, mLon))"
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if isMapMounted {
                Map(position: $cameraPosition, interactionModes: .all) {
                    UserAnnotation {
                        UserBluePersonMapBadgeView(label: "我的位置")
                    }
                    if let vc = vehicleCoordinate {
                        Annotation("", coordinate: vc) {
                            VehicleMapBadgeView(title: appState.selectedVehicle?.name ?? "车辆")
                        }
                        .annotationTitles(.hidden)
                    }
                }
                .mapStyle(useSatellite ? .hybrid(elevation: .realistic) : .standard(elevation: .realistic))
                .ignoresSafeArea(edges: .bottom)
                .transition(.opacity)
            } else {
                Color(.systemGroupedBackground)
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(ProgressView("正在载入高清地图…").font(.caption))
            }

            // 右上角浮动缩放与图层控制条
            VStack {
                HStack {
                    Picker("视角", selection: $focus) {
                        ForEach(CameraFocus.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .frame(maxWidth: 250)

                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)

                HStack {
                    Spacer()
                    VStack(spacing: 10) {
                        mapToolButton(icon: useSatellite ? "map.fill" : "globe.asia.australia.fill") {
                            useSatellite.toggle()
                        }
                        mapToolButton(icon: "plus") {
                            zoom(factor: 0.5)
                        }
                        mapToolButton(icon: "minus") {
                            zoom(factor: 2.0)
                        }
                        mapToolButton(icon: "location.fill") {
                            locHelper.requestOnce()
                            recenterCamera(animated: true)
                        }
                        mapToolButton(icon: isRefreshingLoc ? "hourglass" : "arrow.clockwise") {
                            Task {
                                isRefreshingLoc = true
                                await appState.refreshCurrentVehicleDetail(silent: false)
                                isRefreshingLoc = false
                                recenterCamera(animated: true)
                            }
                        }
                    }
                    .padding(.trailing, 14)
                }
                Spacer()
            }

            // 底部车辆定位详情与导航动作条
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "mappin.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.blue)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(appState.selectedVehicle?.address ?? (vehicleCoordinate != nil ? "已获取车辆 GPS 坐标" : "暂未读取到车辆定位"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(2)

                        HStack(spacing: 10) {
                            if let vc = vehicleCoordinate {
                                Text(String(format: "%.5f, %.5f", vc.latitude, vc.longitude))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(Color.secondary)
                            }
                            if let t = appState.selectedVehicle?.locationTimeText, !t.isEmpty {
                                Text("更新：\(t)")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                            }
                        }

                        if let distanceText {
                            Text(distanceText)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.green)
                        }
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 10) {
                    Menu {
                        if let vc = vehicleCoordinate {
                            let destName = appState.selectedVehicle?.address ?? appState.selectedVehicle?.name ?? "车辆位置"
                            ForEach(installedMapApps) { app in
                                Button {
                                    AppleHaptics.light()
                                    InstalledMapNavigator.openNavigation(appId: app.id, coordinate: vc, destinationName: destName)
                                } label: {
                                    Label(app.title, systemImage: app.icon)
                                }
                            }
                        }
                    } label: {
                        Label("导航到车辆位置", systemImage: "arrow.triangle.turn.up.right.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(vehicleCoordinate == nil)

                    Button {
                        AppleHaptics.light()
                        Task {
                            isRefreshingLoc = true
                            await appState.refreshCurrentVehicleDetail(silent: false)
                            locHelper.requestOnce()
                            isRefreshingLoc = false
                            recenterCamera(animated: true)
                        }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .disabled(isRefreshingLoc)
                }
            }
            .padding(16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
            .padding(.horizontal, 14)
            .padding(.bottom, 16)
        }
        .navigationTitle("车辆位置大地图")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if installedMapApps.isEmpty {
                installedMapApps = InstalledMapNavigator.installedApps()
            }
            recenterCamera(animated: false)
        }
        .task {
            if !isMapMounted {
                try? await Task.sleep(nanoseconds: 220_000_000)
                withAnimation(.easeOut(duration: 0.16)) {
                    isMapMounted = true
                }
                locHelper.requestOnce()
            }
        }
        .onChange(of: cameraTriggerKey) { _, _ in
            recenterCamera(animated: true)
        }
    }

    private func mapToolButton(icon: String, action: @escaping () -> Void) -> some View {
        Button {
            AppleHaptics.light()
            action()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 40, height: 40)
                .background(.regularMaterial, in: Circle())
                .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
        }
        .buttonStyle(.plain)
    }

    private func zoom(factor: Double) {
        currentSpanDelta = min(1.8, max(0.0008, currentSpanDelta * factor))
        recenterCamera(animated: true)
    }

    private func recenterCamera(animated: Bool) {
        let apply = {
            switch focus {
            case .vehicle:
                if let vc = vehicleCoordinate {
                    cameraPosition = .region(MKCoordinateRegion(
                        center: vc,
                        span: MKCoordinateSpan(latitudeDelta: currentSpanDelta, longitudeDelta: currentSpanDelta)
                    ))
                } else if let mc = locHelper.coordinate {
                    cameraPosition = .region(MKCoordinateRegion(
                        center: mc,
                        span: MKCoordinateSpan(latitudeDelta: currentSpanDelta, longitudeDelta: currentSpanDelta)
                    ))
                }
            case .me:
                if let mc = locHelper.coordinate {
                    cameraPosition = .region(MKCoordinateRegion(
                        center: mc,
                        span: MKCoordinateSpan(latitudeDelta: currentSpanDelta, longitudeDelta: currentSpanDelta)
                    ))
                } else {
                    locHelper.requestOnce()
                }
            case .both:
                if let vc = vehicleCoordinate, let mc = locHelper.coordinate {
                    let center = CLLocationCoordinate2D(
                        latitude: (vc.latitude + mc.latitude) / 2.0,
                        longitude: (vc.longitude + mc.longitude) / 2.0
                    )
                    let latDelta = max(0.006, abs(vc.latitude - mc.latitude) * 1.65)
                    let lonDelta = max(0.006, abs(vc.longitude - mc.longitude) * 1.65)
                    cameraPosition = .region(MKCoordinateRegion(
                        center: center,
                        span: MKCoordinateSpan(latitudeDelta: min(4.0, latDelta), longitudeDelta: min(4.0, lonDelta))
                    ))
                } else if let vc = vehicleCoordinate {
                    cameraPosition = .region(MKCoordinateRegion(
                        center: vc,
                        span: MKCoordinateSpan(latitudeDelta: currentSpanDelta, longitudeDelta: currentSpanDelta)
                    ))
                }
            }
        }
        if animated {
            withAnimation(.easeInOut(duration: 0.25)) { apply() }
        } else {
            apply()
        }
    }
}

@MainActor
private final class FullMapLocationHelper: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var coordinate: CLLocationCoordinate2D?
    private var manager: CLLocationManager?

    func requestOnce() {
        if manager == nil {
            let mgr = CLLocationManager()
            mgr.delegate = self
            mgr.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            manager = mgr
        }
        if manager?.authorizationStatus == .notDetermined {
            manager?.requestWhenInUseAuthorization()
        }
        manager?.requestLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        // 将手机 GPS 的 WGS-84 坐标精准转换为中国底图 GCJ-02 坐标，对齐极核车机 GCJ-02 定位与距离计算
        let gcjCoord = ChinaCoordinateTransform.wgs84ToGcj02(loc.coordinate)
        Task { @MainActor in
            self.coordinate = gcjCoord
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

/// 地图统一车辆蓝圆徽章（首页小图与全屏大地图共用）
struct VehicleMapBadgeView: View {
    let title: String

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: "scooter")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Color.blue, in: Circle())
                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                .shadow(color: .black.opacity(0.28), radius: 5, y: 2)
            Text(title)
                .font(.caption2.weight(.bold))
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.ultraThinMaterial, in: Capsule())
        }
    }
}

/// 地图统一「我的位置」小蓝人徽章（替代默认蓝点，带淡蓝定位光晕与同款白边圆标）
struct UserBluePersonMapBadgeView: View {
    var label: String = "我的位置"

    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                Circle()
                    .fill(Color.blue.opacity(0.20))
                    .frame(width: 44, height: 44)
                Image(systemName: "figure.stand")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(
                        LinearGradient(
                            colors: [Color(red: 0.14, green: 0.62, blue: 1.0), Color.blue],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: Circle()
                    )
                    .overlay(Circle().stroke(Color.white, lineWidth: 2))
                    .shadow(color: .black.opacity(0.28), radius: 5, y: 2)
            }
            if !label.isEmpty {
                Text(label)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
    }
}
