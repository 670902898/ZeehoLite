import SwiftUI

/// 1:1 复刻 Z-Link 蓝牙钥匙 5 步向导页（专为 AE3 Pro ZEEHOK1/ZEEHOK2 双蓝牙适配）
struct BLEAndBMSView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var ble = BLEVehicleManager.shared

    @State private var showManualCreds = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                statusBannerCard
                candidatePickerCard
                stepsChecklistCard
                actionButtonsSection
                if ble.rxFrameCount > 0 {
                    telemetryCard
                }
                footnotesSection
                manualOverrideSection
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ZeehoTheme.bg.ignoresSafeArea())
        .navigationTitle("蓝牙钥匙")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - 顶部状态横幅（对齐 Z-Link 截图）

    private var statusBannerCard: some View {
        let isError = (ble.phase == .failed)
        let isReady = (ble.isAuthenticated || ble.phase == .ready)
        let dotColor: Color = isError ? ZeehoTheme.red : (isReady ? ZeehoTheme.green : ZeehoTheme.blue)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 9, height: 9)
                Text(bannerTitle)
                    .font(.headline.weight(.bold))
                    .foregroundStyle(isError ? ZeehoTheme.red : .primary)
            }
            Text(ble.hidNotice ?? ble.lastFailureMessage ?? ble.statusMessage)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardCard()
    }

    private var bannerTitle: String {
        switch ble.phase {
        case .failed: return "连接或认证失败"
        case .ready: return ble.cloudSynced ? "AE3 Pro 蓝牙钥匙已就绪" : "车机蓝牙已认证 · 遥测中"
        case .authenticated: return "认证通过（0x5D = 0）"
        case .idle: return ble.connectedDevice == nil ? "未连接 AE3 Pro 车机" : "已连接 \(ble.connectedDevice!.name)"
        default: return ble.phase.rawValue
        }
    }

    // MARK: - AE3 Pro 双蓝牙扫描与自由切换（ZEEHOK1 / ZEEHOK2）

    private var candidatePickerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("AE3 Pro 双蓝牙设备")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    if ble.isScanning { ble.stopScan() } else { ble.startScan() }
                } label: {
                    HStack(spacing: 4) {
                        if ble.isScanning { ProgressView().scaleEffect(0.75) }
                        Text(ble.isScanning ? "停止扫描" : "扫描附近车机")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(ZeehoTheme.blue)
                }
            }

            if ble.candidates.isEmpty {
                Text("点击右上角扫描，靠近 AE3 Pro 并唤醒仪表后会显示 ZEEHOK1（T-Box）与 ZEEHOK2（HMI）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(ble.candidates) { item in
                    let isSelected = (ble.connectedDevice?.id == item.id)
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(item.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                StatusPill(
                                    text: item.roleBadge,
                                    color: item.name.uppercased().hasPrefix("ZEEHOK2") ? ZeehoTheme.amber : ZeehoTheme.blue
                                )
                            }
                            HStack(spacing: 8) {
                                Text("信号 \(item.rssi) dBm")
                                if item.hasB354 { Text("B354") }
                                if item.hasFFF0 { Text("FFF0") }
                                if item.hasHID { Text("HID 1812") }
                            }
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(isSelected ? "已连接" : "连接") {
                            ble.connect(device: item, vehicle: appState.selectedVehicle)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isSelected ? ZeehoTheme.green : ZeehoTheme.blue)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(ZeehoTheme.cardElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .dashboardCard()
    }

    // MARK: - 1:1 复刻 Z-Link 5 步过程清单

    private var stepsChecklistCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("过程")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            stepRow(
                index: 1,
                title: "连接车机",
                detail: ble.connectedDevice.map { "已就绪（\($0.name)）" } ?? "等待选择 ZEEHOK1 / ZEEHOK2",
                state: ble.connectedDevice != nil ? .done : (ble.phase == .connecting ? .active : .pending)
            )
            stepRow(
                index: 2,
                title: "认证 (0x5A → 0x5D)",
                detail: ble.isAuthenticated ? "通过（Proto3 零值兼容）" : (ble.phase == .failed ? (ble.lastFailureMessage ?? "认证失败") : "连接后自动握手"),
                state: ble.isAuthenticated ? .done : (ble.phase == .authenticating ? .active : (ble.phase == .failed ? .failed : .pending))
            )
            stepRow(
                index: 3,
                title: "登记到车机 (0x77)",
                detail: ble.keyBoundOnBike ? "已写入本机身份到车机" : "将 8 字节本机身份写入车机",
                state: ble.keyBoundOnBike ? .done : (ble.phase == .bindingKey ? .active : .pending)
            )
            stepRow(
                index: 4,
                title: "切 HID 广播 (0x78)",
                detail: ble.hidNotice ?? "AE3 Pro 默认已广播 1812，无回包自动放行",
                state: ble.hidNotice != nil ? .done : (ble.phase == .switchingHID ? .active : .pending)
            )
            stepRow(
                index: 5,
                title: "云端备案（服务端 3.0 白名单）",
                detail: ble.cloudSynced ? "已同步至极核云端 3.0 白名单" : "同步本机 phoneId 至云端",
                state: ble.cloudSynced ? .done : (ble.phase == .syncingCloud ? .active : .pending)
            )
        }
        .dashboardCard()
    }

    private enum StepVisualState {
        case pending, active, done, failed
    }

    private func stepRow(index: Int, title: String, detail: String, state: StepVisualState) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(stepCircleBackground(state))
                    .frame(width: 26, height: 26)
                if state == .done {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(ZeehoTheme.blue)
                } else {
                    Text("\(index)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(stepNumberColor(state))
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(state == .failed ? ZeehoTheme.red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
    }

    private func stepCircleBackground(_ state: StepVisualState) -> Color {
        switch state {
        case .done: return ZeehoTheme.blue.opacity(0.16)
        case .active: return ZeehoTheme.blue.opacity(0.22)
        case .failed: return ZeehoTheme.red.opacity(0.16)
        case .pending: return Color.secondary.opacity(0.14)
        }
    }

    private func stepNumberColor(_ state: StepVisualState) -> Color {
        switch state {
        case .failed: return ZeehoTheme.red
        case .active: return ZeehoTheme.blue
        default: return .secondary
        }
    }

    // MARK: - 主操作按钮（1:1 复刻 Z-Link 蓝色主钮 + 描边次钮 + 断开）

    private var actionButtonsSection: some View {
        VStack(spacing: 10) {
            Button {
                if ble.connectedDevice == nil {
                    ble.startScan()
                } else {
                    ble.startKeyBindingFlow(vehicle: appState.selectedVehicle)
                }
            } label: {
                Text(ble.connectedDevice == nil ? "扫描并连接 AE3 Pro" : "绑定蓝牙钥匙")
                    .font(.headline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(ZeehoTheme.blue)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            Button {
                ble.startAuthentication(vehicle: appState.selectedVehicle)
            } label: {
                Label("重新认证（一般不用点）", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(ZeehoTheme.card)
                    .foregroundStyle(ZeehoTheme.blue)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(ZeehoTheme.border, lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .disabled(ble.connectedDevice == nil)

            if ble.connectedDevice != nil {
                Button("断开连接") {
                    ble.disconnect()
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            }
        }
    }

    // MARK: - 实时遥测（0xFD / 0xF3）

    private var telemetryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("车机蓝牙实时遥测")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("已收 \(ble.rxFrameCount) 帧")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                MetricTile(title: "蓝牙 SOC", value: ble.telemetry.socPercent.map { String(format: "%.1f", $0) } ?? "--", unit: "%", accent: ZeehoTheme.green)
                MetricTile(title: "蓝牙电压", value: ble.telemetry.voltageV.map { String(format: "%.1f", $0) } ?? "--", unit: "V", accent: ZeehoTheme.blue)
                MetricTile(title: "龙头锁态", value: ble.telemetry.headLockState.map { $0 == 1 ? "已关锁" : "已解锁" } ?? "--", unit: "")
                MetricTile(title: "车机温度", value: ble.telemetry.tempC.map { String(format: "%.1f", $0) } ?? "--", unit: "℃")
            }
        }
        .dashboardCard()
    }

    // MARK: - 底部实用说明（仿 Z-Link 小字提示）

    private var footnotesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            footnote(icon: "key", text: "钥匙存在车上，不在这个 App 里。卸载 App 不会把钥匙从车上删掉——要删请在车机上操作。")
            footnote(icon: "antenna.radiowaves.left.and.right", text: "AE3 Pro 同时广播 ZEEHOK1（T-Box）与 ZEEHOK2（HMI）；如果一路认证被拒，可以直接在上方列表切另一路重试。")
            footnote(icon: "cloud", text: "第 4 步（0x78）无回包时会自动放行，不影响车机登记与遥测；如需首次启用 3.0 靠近无感解锁，请先在官方 App 激活一次。")
        }
        .padding(.horizontal, 4)
    }

    private func footnote(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var manualOverrideSection: some View {
        DisclosureGroup("高级：手动覆盖蓝牙认证材料（可选）", isExpanded: $showManualCreds) {
            VStack(spacing: 8) {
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
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.top, 8)
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .dashboardCard()
    }
}
