import SwiftUI

/// Z-Link 第 3 底栏「参数」页：AE3 Pro 专属车机参数 + ANT 20S 保护板只读监控
struct ParametersHubView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var bms = AntBMSManager.shared

    @State private var segment = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Picker("参数分类", selection: $segment) {
                    Text("AE3 Pro 车机参数").tag(0)
                    Text("ANT 保护板 (20S)").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)

                if segment == 0 {
                    vehicleParamsList
                } else {
                    antBMSMonitorView
                }
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .navigationTitle("参数")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if segment == 0 {
                        Button {
                            Task { await appState.loadVehicleSettings() }
                        } label: {
                            if appState.isLoadingSettings { ProgressView() }
                            else { Image(systemName: "arrow.clockwise") }
                        }
                    }
                }
            }
            .task {
                if appState.vehicleSettingsRaw.isEmpty {
                    await appState.loadVehicleSettings()
                }
            }
        }
    }

    // MARK: - AE3 Pro 车机云端参数

    private var vehicleParamsList: some View {
        List {
            ForEach(VehicleSettingGroup.catalog) { group in
                Section(group.title) {
                    ForEach(group.items) { item in
                        settingRow(item)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func settingRow(_ item: VehicleSettingItem) -> some View {
        let current = appState.settingValue(for: item)
        let isBusy = appState.busySettingKey == item.key

        switch item.kind {
        case .toggle:
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.body)
                    if let sub = item.subtitle {
                        Text(sub).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isBusy {
                    ProgressView()
                } else {
                    Toggle("", isOn: Binding(
                        get: { current == "1" },
                        set: { newVal in
                            Task { await appState.updateSetting(item: item, value: newVal ? "1" : "0") }
                        }
                    ))
                    .labelsHidden()
                    .tint(ZeehoTheme.blue)
                }
            }

        case .select(let options):
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(.body)
                    if let sub = item.subtitle {
                        Text(sub).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isBusy {
                    ProgressView()
                } else {
                    Menu {
                        ForEach(options) { opt in
                            Button {
                                Task { await appState.updateSetting(item: item, value: opt.value) }
                            } label: {
                                if opt.value == current {
                                    Label(opt.label, systemImage: "checkmark")
                                } else {
                                    Text(opt.label)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(options.first(where: { $0.value == current })?.label ?? (current.isEmpty ? "未读取" : current))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ZeehoTheme.blue)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - ANT 20S 保护板只读监控

    private var antBMSMonitorView: some View {
        ScrollView {
            VStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(bms.connectedName ?? "蚂蚁保护板（只读模式）")
                                .font(.headline.weight(.bold))
                            Text(bms.statusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        StatusPill(text: bms.isConnected ? "在线" : "未连接", color: bms.isConnected ? ZeehoTheme.green : .secondary)
                    }

                    HStack(spacing: 10) {
                        Button {
                            if bms.isScanning { bms.stopScan() } else { bms.startScan() }
                        } label: {
                            Label(bms.isScanning ? "停止扫描" : "扫描 ANT 保护板", systemImage: "battery.100.bolt")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(ZeehoTheme.blue)
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        if bms.isConnected {
                            Button("断开") { bms.disconnect() }
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .background(ZeehoTheme.red.opacity(0.14))
                                .foregroundStyle(ZeehoTheme.red)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                .dashboardCard()

                if !bms.devices.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("发现的 ANT 保护板")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(bms.devices) { dev in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(dev.name).font(.subheadline.weight(.semibold))
                                    Text("信号 \(dev.rssi) dBm").font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("连接") { bms.connect(device: dev) }
                                    .buttonStyle(.borderedProminent)
                                    .tint(ZeehoTheme.blue)
                                    .controlSize(.small)
                            }
                            .padding(10)
                            .background(ZeehoTheme.cardElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }
                    .dashboardCard()
                }

                if let r = bms.reading {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("实时电池遥测（\(r.cellCount) 串）")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            StatusPill(text: r.hasAlarm ? "存在告警" : "状态正常", color: r.hasAlarm ? ZeehoTheme.red : ZeehoTheme.green)
                        }

                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                            MetricTile(title: "总电压", value: String(format: "%.2f", r.voltageV), unit: "V", accent: ZeehoTheme.blue)
                            MetricTile(title: "电流", value: String(format: "%.1f", r.currentA), unit: "A", accent: r.currentA > 0 ? ZeehoTheme.green : .primary)
                            MetricTile(title: "功率", value: "\(r.powerW)", unit: "W")
                            MetricTile(title: "SOC", value: "\(r.socPercent)", unit: "%", accent: ZeehoTheme.socColor(r.socPercent))
                            MetricTile(title: "压差", value: r.cellDeltaMv.map { "\($0)" } ?? "--", unit: "mV", accent: (r.cellDeltaMv ?? 0) > 50 ? ZeehoTheme.amber : ZeehoTheme.green)
                            MetricTile(title: "剩余容量", value: String(format: "%.1f", r.remainingAh), unit: "Ah")
                            MetricTile(title: "MOS 温度", value: r.mosTempC.map { String(format: "%.0f", $0) } ?? "--", unit: "℃")
                            MetricTile(title: "最高温", value: r.maxTempC.map { String(format: "%.0f", $0) } ?? "--", unit: "℃")
                            MetricTile(title: "SOH", value: r.sohPercent.map { "\($0)" } ?? "--", unit: "%")
                        }
                    }
                    .dashboardCard()

                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("单体电芯电压矩阵")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if let lo = r.minCellV, let hi = r.maxCellV {
                                Text(String(format: "低 %.3fV · 高 %.3fV", lo, hi))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 8) {
                            ForEach(Array(r.cellVoltages.enumerated()), id: \.offset) { idx, val in
                                let isMin = (val != nil && val == r.minCellV)
                                let isMax = (val != nil && val == r.maxCellV)
                                VStack(spacing: 2) {
                                    Text("S\(idx + 1)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text(val.map { String(format: "%.3f", $0) } ?? "--")
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .foregroundStyle(isMin ? ZeehoTheme.amber : (isMax ? ZeehoTheme.blue : .primary))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(ZeehoTheme.cardElevated)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .stroke(isMin ? ZeehoTheme.amber : (isMax ? ZeehoTheme.blue : Color.clear), lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                    .dashboardCard()
                } else {
                    Text("仅执行只读遥测（7E A1 01 协议），适配 20 串蚂蚁板（如 ANT~BLE24EKCB-3A8L），绝不修改任何保护板参数。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .dashboardCard()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }
}
