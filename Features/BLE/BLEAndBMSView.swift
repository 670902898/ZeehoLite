import SwiftUI

/// AE3 Pro 原车双蓝牙（ZEEHOK1 / ZEEHOK2）与 ANT BMS 只读监控页
struct BLEAndBMSView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var ble = BLEVehicleManager.shared
    @ObservedObject private var bms = AntBMSManager.shared

    @State private var segment = 0
    @State private var showManualCreds = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("模式", selection: $segment) {
                    Text("AE3 Pro 原车蓝牙").tag(0)
                    Text("ANT 保护板 (BMS)").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)

                ScrollView {
                    if segment == 0 {
                        bikeBLESection
                    } else {
                        antBMSSection
                    }
                }
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .navigationTitle("蓝牙与保护板")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    // MARK: - 原车双蓝牙（ZEEHOK1 / ZEEHOK2）

    private var bikeBLESection: some View {
        VStack(spacing: 14) {
            // 状态与主控卡片
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ble.connectedDevice?.name ?? "未连接车机")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.white)
                        Text(ble.statusMessage)
                            .font(.caption)
                            .foregroundStyle(ZeehoTheme.textSecondary)
                    }
                    Spacer()
                    StatusPill(
                        text: ble.phase.rawValue,
                        color: ble.isAuthenticated ? ZeehoTheme.green : (ble.phase == .failed ? ZeehoTheme.red : ZeehoTheme.cyan)
                    )
                }

                if let hidNotice = ble.hidNotice {
                    Text(hidNotice)
                        .font(.caption)
                        .foregroundStyle(ZeehoTheme.amber)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ZeehoTheme.amber.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                HStack(spacing: 10) {
                    Button {
                        if ble.isScanning { ble.stopScan() } else { ble.startScan() }
                    } label: {
                        Label(ble.isScanning ? "停止扫描" : "扫描车机", systemImage: ble.isScanning ? "stop.circle" : "dot.radiowaves.left.and.right")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(ZeehoTheme.cyan)
                            .foregroundStyle(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    if ble.connectedDevice != nil {
                        Button {
                            ble.disconnect()
                        } label: {
                            Text("断开")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 11)
                                .background(ZeehoTheme.red.opacity(0.2))
                                .foregroundStyle(ZeehoTheme.red)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }

                if ble.connectedDevice != nil {
                    HStack(spacing: 10) {
                        Button {
                            ble.startKeyBindingFlow(vehicle: appState.selectedVehicle)
                        } label: {
                            Label("登记蓝牙钥匙 (0x77)", systemImage: "key.radiowaves.forward.fill")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(ZeehoTheme.green.opacity(0.2))
                                .foregroundStyle(ZeehoTheme.green)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        Button {
                            ble.startAuthentication(vehicle: appState.selectedVehicle)
                        } label: {
                            Text("重新认证")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(ZeehoTheme.cardElevated)
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
            }
            .dashboardCard()

            // AE3 Pro 双蓝牙说明与候选列表
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("发现的车机蓝牙（支持自由切换 BLE1 / BLE2）")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(ZeehoTheme.textSecondary)
                    Spacer()
                    if ble.isScanning { ProgressView().scaleEffect(0.8) }
                }

                if ble.candidates.isEmpty {
                    Text("未扫描到 ZEEHOK1 / ZEEHOK2 / CFMOTO 设备。请靠近车辆，按一下车把或点亮仪表后再扫描。")
                        .font(.caption)
                        .foregroundStyle(ZeehoTheme.textSecondary)
                        .padding(.vertical, 8)
                } else {
                    ForEach(ble.candidates) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.white)
                                    StatusPill(text: item.roleBadge, color: item.name.uppercased().hasPrefix("ZEEHOK2") ? ZeehoTheme.amber : ZeehoTheme.cyan)
                                }
                                HStack(spacing: 8) {
                                    Text("信号 \(item.rssi) dBm")
                                    if item.hasB354 { Text("B354") }
                                    if item.hasFFF0 { Text("FFF0") }
                                    if item.hasHID { Text("HID 1812") }
                                }
                                .font(.caption2.monospaced())
                                .foregroundStyle(ZeehoTheme.textSecondary)
                            }
                            Spacer()
                            Button(ble.connectedDevice?.id == item.id ? "已连接" : "连接") {
                                ble.connect(device: item, vehicle: appState.selectedVehicle)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(ble.connectedDevice?.id == item.id ? ZeehoTheme.green : ZeehoTheme.cyan)
                            .controlSize(.small)
                        }
                        .padding(12)
                        .background(ZeehoTheme.cardElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }

                Text("提示：AE3 Pro 同时广播 ZEEHOK1（T-Box）与 ZEEHOK2（HMI）；本客户端内置 Proto3 0x5D 省略零值兼容与 0x78 超时放行。若需开启 3.0 靠近无感解锁，首次仍需在官方 App 完成一次激活。")
                    .font(.caption2)
                    .foregroundStyle(ZeehoTheme.textSecondary)
            }
            .dashboardCard()

            // 原车实时遥测卡片（0xFD / 0xF3）
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("车机蓝牙实时遥测 (0xFD / 0xF3)")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(ZeehoTheme.textSecondary)
                    Spacer()
                    Text("已收 \(ble.rxFrameCount) 帧")
                        .font(.caption2.monospaced())
                        .foregroundStyle(ZeehoTheme.textSecondary)
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    MetricTile(
                        title: "蓝牙上报 SOC",
                        value: ble.telemetry.socPercent.map { String(format: "%.1f", $0) } ?? "--",
                        unit: "%",
                        accent: ZeehoTheme.green
                    )
                    MetricTile(
                        title: "蓝牙上报电压",
                        value: ble.telemetry.voltageV.map { String(format: "%.1f", $0) } ?? "--",
                        unit: "V",
                        accent: ZeehoTheme.cyan
                    )
                    MetricTile(
                        title: "龙头锁态",
                        value: ble.telemetry.headLockState.map { $0 == 1 ? "已关锁" : "已解锁" } ?? "--",
                        unit: ""
                    )
                    MetricTile(
                        title: "车机温度",
                        value: ble.telemetry.tempC.map { String(format: "%.1f", $0) } ?? "--",
                        unit: "℃"
                    )
                }
            }
            .dashboardCard()

            // 可选手动认证材料覆盖（用于调试）
            DisclosureGroup("高级：手动覆盖蓝牙认证材料（可选）", isExpanded: $showManualCreds) {
                VStack(spacing: 10) {
                    TextField("encryptValue（留空自动取自云端）", text: $ble.overrideEncryptValue)
                        .font(.caption.monospaced())
                        .padding(10)
                        .background(ZeehoTheme.cardElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    TextField("AES Key（32字符，留空自动取自云端）", text: $ble.overrideAesKey)
                        .font(.caption.monospaced())
                        .padding(10)
                        .background(ZeehoTheme.cardElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    Text("本机 0x77 身份 ID：\(ble.phoneIdentityBytes.hexString)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(ZeehoTheme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.top, 8)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(ZeehoTheme.textSecondary)
            .dashboardCard()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }

    // MARK: - ANT BMS 只读监控

    private var antBMSSection: some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(bms.connectedName ?? "蚂蚁保护板（只读模式）")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.white)
                        Text(bms.statusText)
                            .font(.caption)
                            .foregroundStyle(ZeehoTheme.textSecondary)
                    }
                    Spacer()
                    StatusPill(text: bms.isConnected ? "已连接" : "未连接", color: bms.isConnected ? ZeehoTheme.green : ZeehoTheme.textSecondary)
                }

                HStack(spacing: 10) {
                    Button {
                        if bms.isScanning { bms.stopScan() } else { bms.startScan() }
                    } label: {
                        Label(bms.isScanning ? "停止扫描" : "扫描 ANT 保护板", systemImage: "battery.100.bolt")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(ZeehoTheme.cyan)
                            .foregroundStyle(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    if bms.isConnected {
                        Button("断开") { bms.disconnect() }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 11)
                            .background(ZeehoTheme.red.opacity(0.2))
                            .foregroundStyle(ZeehoTheme.red)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            .dashboardCard()

            // 发现的保护板列表
            if !bms.devices.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("候选保护板设备")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(ZeehoTheme.textSecondary)
                    ForEach(bms.devices) { dev in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dev.name).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                                Text("RSSI \(dev.rssi) dBm").font(.caption2.monospaced()).foregroundStyle(ZeehoTheme.textSecondary)
                            }
                            Spacer()
                            Button("连接") { bms.connect(device: dev) }
                                .buttonStyle(.borderedProminent)
                                .tint(ZeehoTheme.cyan)
                                .controlSize(.small)
                        }
                        .padding(10)
                        .background(ZeehoTheme.cardElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
                .dashboardCard()
            }

            // 实时 BMS 遥测面板
            if let r = bms.reading {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("保护板实时数据（\(r.cellCount) 串）")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(ZeehoTheme.textSecondary)
                        Spacer()
                        if r.hasAlarm {
                            StatusPill(text: "存在告警位", color: ZeehoTheme.red)
                        } else {
                            StatusPill(text: "状态正常", color: ZeehoTheme.green)
                        }
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        MetricTile(title: "总电压", value: String(format: "%.2f", r.voltageV), unit: "V", accent: ZeehoTheme.cyan)
                        MetricTile(title: "电流", value: String(format: "%.1f", r.currentA), unit: "A", accent: r.currentA > 0 ? ZeehoTheme.green : .white)
                        MetricTile(title: "功率", value: "\(r.powerW)", unit: "W")
                        MetricTile(title: "SOC", value: "\(r.socPercent)", unit: "%", accent: ZeehoTheme.socColor(r.socPercent))
                        MetricTile(title: "压差", value: r.cellDeltaMv.map { "\($0)" } ?? "--", unit: "mV", accent: (r.cellDeltaMv ?? 0) > 50 ? ZeehoTheme.amber : ZeehoTheme.green)
                        MetricTile(title: "剩余容量", value: String(format: "%.1f", r.remainingAh), unit: "Ah")
                        MetricTile(title: "MOS 温度", value: r.mosTempC.map { String(format: "%.0f", $0) } ?? "--", unit: "℃")
                        MetricTile(title: "最高电芯温度", value: r.maxTempC.map { String(format: "%.0f", $0) } ?? "--", unit: "℃")
                        MetricTile(title: "健康度 SOH", value: r.sohPercent.map { "\($0)" } ?? "--", unit: "%")
                    }
                }
                .dashboardCard()

                // 20S 单体电芯电压矩阵
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("各串单体电芯电压")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(ZeehoTheme.textSecondary)
                        Spacer()
                        if let lo = r.minCellV, let hi = r.maxCellV {
                            Text(String(format: "最低 %.3fV · 最高 %.3fV", lo, hi))
                                .font(.caption2.monospaced())
                                .foregroundStyle(ZeehoTheme.textSecondary)
                        }
                    }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        ForEach(Array(r.cellVoltages.enumerated()), id: \.offset) { idx, val in
                            let isMin = (val != nil && val == r.minCellV)
                            let isMax = (val != nil && val == r.maxCellV)
                            VStack(spacing: 2) {
                                Text("S\(idx + 1)")
                                    .font(.caption2)
                                    .foregroundStyle(ZeehoTheme.textSecondary)
                                Text(val.map { String(format: "%.3f", $0) } ?? "--")
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(isMin ? ZeehoTheme.amber : (isMax ? ZeehoTheme.cyan : .white))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(ZeehoTheme.cardElevated)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(isMin ? ZeehoTheme.amber.opacity(0.7) : (isMax ? ZeehoTheme.cyan.opacity(0.7) : Color.clear), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .dashboardCard()
            } else {
                VStack(spacing: 8) {
                    Text("仅支持只读遥测（7E A1 01 协议），绝不修改保护板参数或开关充放电 MOS。")
                        .font(.caption)
                        .foregroundStyle(ZeehoTheme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .dashboardCard()
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 24)
    }
}
