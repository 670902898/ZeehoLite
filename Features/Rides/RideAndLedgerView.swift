import MapKit
import SwiftUI

/// Z-Link 第 2 底栏「行程」页：骑行轨迹统计 + 本地充放电台账
struct RideAndLedgerView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var ledger = ChargeLedgerStore.shared

    @State private var segment = 0
    @State private var selectedTrack: RideTrack?
    @State private var showSpecSheet = false

    private static let monthFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy年MM月"
        return df
    }()

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Picker("视图", selection: $segment) {
                    Text("骑行轨迹").tag(0)
                    Text("充放电台账").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)

                ScrollView {
                    if segment == 0 {
                        rideSection
                    } else {
                        ledgerSection
                    }
                }
                .refreshable {
                    await appState.refreshRides()
                }
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .navigationTitle("行程")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $selectedTrack) { track in
                RideTrackMapSheet(track: track)
            }
            .sheet(isPresented: $showSpecSheet) {
                BatterySpecSheet()
            }
        }
    }

    private var rideSection: some View {
        VStack(spacing: 14) {
            HStack {
                Button { appState.shiftRideMonth(by: -1) } label: {
                    Image(systemName: "chevron.left.circle.fill")
                        .font(.title3)
                        .foregroundStyle(ZeehoTheme.blue)
                }
                Spacer()
                Text(Self.monthFormatter.string(from: appState.selectedRideMonth))
                    .font(.headline.weight(.bold))
                Spacer()
                Button { appState.shiftRideMonth(by: 1) } label: {
                    Image(systemName: "chevron.right.circle.fill")
                        .font(.title3)
                        .foregroundStyle(ZeehoTheme.blue)
                }
            }
            .dashboardCard(padding: 12)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                MetricTile(title: "本月里程", value: String(format: "%.1f", appState.rideSummary.monthMileageKm), unit: "km", accent: ZeehoTheme.blue)
                MetricTile(title: "今日骑行", value: String(format: "%.1f", appState.rideSummary.todayMileageKm), unit: "km · \(appState.rideSummary.todayMinutes)分", accent: ZeehoTheme.green)
                MetricTile(title: "最高极速", value: String(format: "%.0f", max(appState.rideSummary.monthMaxSpeedKph, appState.rideSummary.todayMaxSpeedKph)), unit: "km/h", accent: ZeehoTheme.amber)
                MetricTile(title: "急加 / 急刹 / 压弯", value: "\(appState.rideSummary.accelTimes)/\(appState.rideSummary.brakeTimes)/\(appState.rideSummary.bendTimes)", unit: "次")
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("单次骑行记录（\(appState.rideTracks.count) 条）")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if appState.isLoadingRides { ProgressView().scaleEffect(0.8) }
                }

                if appState.rideTracks.isEmpty {
                    Text("本月暂无骑行轨迹记录，下拉可重新同步。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 16)
                } else {
                    ForEach(appState.rideTracks) { track in
                        Button {
                            selectedTrack = track
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(track.dayKey)
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(ZeehoTheme.blue)
                                    Text(String(track.startTimeText.suffix(8)))
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    if track.hasRoute {
                                        Label("轨迹", systemImage: "map.fill")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(ZeehoTheme.green)
                                    }
                                }
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Text(String(format: "%.2f km", track.mileageKm))
                                        .font(.title3.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.primary)
                                    Text(track.durationText)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    if let maxSpd = track.maxSpeedKph {
                                        Text(String(format: "极速 %.0f km/h", maxSpd))
                                            .font(.caption)
                                            .foregroundStyle(ZeehoTheme.amber)
                                    }
                                }
                                if let s = track.startAddress, let e = track.endAddress {
                                    Text("\(s) → \(e)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(ZeehoTheme.cardElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
            }
            .dashboardCard()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }

    private var ledgerSection: some View {
        let vin = appState.selectedVehicle?.vinNo ?? ""
        let stats = ledger.consumptionStats(for: vin)
        let vehicleEntries = ledger.entries.filter { vin.isEmpty || $0.vin == vin }

        return VStack(spacing: 14) {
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
                    MetricTile(title: "实测百公里电耗", value: stats.whPerKm.map { String(format: "%.1f", $0) } ?? "--", unit: "Wh/km", accent: ZeehoTheme.amber)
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
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }
}

private struct RideTrackMapSheet: View {
    let track: RideTrack
    @Environment(\.dismiss) private var dismiss

    private var coords: [CLLocationCoordinate2D] { track.points.map(\.clCoordinate) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if coords.count >= 2 {
                    Map {
                        MapPolyline(coordinates: coords).stroke(ZeehoTheme.blue, lineWidth: 5)
                        if let first = coords.first { Marker("起点", coordinate: first).tint(.green) }
                        if let last = coords.last { Marker("终点", coordinate: last).tint(.red) }
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    ContentUnavailableView("该次行程未上报 GPS 轨迹点", systemImage: "map")
                }

                VStack(spacing: 10) {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        MetricTile(title: "里程", value: String(format: "%.2f", track.mileageKm), unit: "km", accent: ZeehoTheme.blue)
                        MetricTile(title: "时长", value: "\(track.durationMinutes)", unit: "分")
                        MetricTile(title: "极速", value: track.maxSpeedKph.map { String(format: "%.0f", $0) } ?? "--", unit: "km/h", accent: ZeehoTheme.amber)
                    }
                    if let s = track.startAddress, let e = track.endAddress {
                        Text("\(s) → \(e)").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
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
