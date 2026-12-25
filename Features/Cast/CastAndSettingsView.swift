import ReplayKit
import SwiftUI
import UIKit

/// 仪表 Wi-Fi 投屏（PXC / MotoPlay）与全局设置/诊断日志页面
struct CastAndSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var cast = CastSessionManager.shared
    @ObservedObject private var diagnostics = DiagnosticsStore.shared

    @State private var showGatewaySheet = false
    @State private var showLogsSheet = false
    @State private var showLogoutConfirm = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    castSection
                    appGroupAndAccountSection
                    toolsSection
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .navigationTitle("投屏与设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { cast.startMonitoring() }
            .onDisappear { cast.stopMonitoring() }
            .sheet(isPresented: $showGatewaySheet) {
                GatewayConfigSheet()
            }
            .sheet(isPresented: $showLogsSheet) {
                DiagnosticsLogSheet()
            }
            .confirmationDialog("确认退出当前极核账号？", isPresented: $showLogoutConfirm, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) { appState.logout() }
                Button("取消", role: .cancel) {}
            }
        }
    }

    // MARK: - 仪表 Wi-Fi 投屏

    private var castSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("仪表 Wi-Fi 投屏 (PXC / 0x70000010)", systemImage: "airplayvideo")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                StatusPill(
                    text: cast.isRouteReady ? "热点就绪" : "待连热点",
                    color: cast.isRouteReady ? ZeehoTheme.green : ZeehoTheme.amber
                )
            }

            Text(cast.statusText)
                .font(.caption)
                .foregroundStyle(ZeehoTheme.textSecondary)

            // Step 1: 车机热点连接
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    TextField("车机热点 SSID（如 ZEEHO-xxxx）", text: $cast.ssidInput)
                        .font(.subheadline)
                        .padding(10)
                        .background(ZeehoTheme.cardElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    Button {
                        cast.refreshWiFiStatus()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .padding(10)
                            .background(ZeehoTheme.cardElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }

                HStack(spacing: 8) {
                    SecureField("热点密码（默认 12345678）", text: $cast.passwordInput)
                        .font(.subheadline)
                        .padding(10)
                        .background(ZeehoTheme.cardElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    TextField("仪表 IP", text: $cast.targetIP)
                        .font(.subheadline.monospaced())
                        .frame(width: 120)
                        .padding(10)
                        .background(ZeehoTheme.cardElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                Button {
                    cast.joinVehicleWiFi()
                } label: {
                    HStack {
                        if cast.joiningWiFi { ProgressView().tint(.black) }
                        Label("步骤 1：连接车机 Wi-Fi 热点", systemImage: "wifi")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(ZeehoTheme.cyan.opacity(0.2))
                    .foregroundStyle(ZeehoTheme.cyan)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(cast.joiningWiFi)
            }

            // Step 2: 画质档位与签发投屏票据
            Picker("推流画质", selection: $cast.selectedPreset) {
                ForEach(CastSessionManager.Preset.allCases) { p in
                    Text(p.rawValue).tag(p)
                }
            }
            .pickerStyle(.menu)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ZeehoTheme.cardElevated)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 10) {
                Button {
                    _ = cast.prepareBroadcastGrant()
                } label: {
                    Label("步骤 2：准备投屏", systemImage: "checkmark.shield.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(ZeehoTheme.cyan)
                        .foregroundStyle(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }

                if cast.activeGrant != nil {
                    Button("停止") { cast.stopBroadcast() }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(ZeehoTheme.red.opacity(0.2))
                        .foregroundStyle(ZeehoTheme.red)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }

            // Step 3: 系统 ReplayKit 屏幕直播按钮
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("步骤 3：启动系统屏幕广播")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("点击右侧圆钮并选择「ZeehoLite 投屏」，即可将高德/苹果地图等画面投上仪表")
                        .font(.caption2)
                        .foregroundStyle(ZeehoTheme.textSecondary)
                }
                Spacer()
                BroadcastPickerRepresentable(preferredExtension: cast.broadcastExtensionBundleID)
                    .frame(width: 48, height: 48)
                    .background(ZeehoTheme.cyan.opacity(0.18))
                    .clipShape(Circle())
            }
            .padding(12)
            .background(ZeehoTheme.cardElevated)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // 推流实时指标
            if let hb = cast.heartbeat, hb.isFresh {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    MetricTile(title: "状态", value: hb.phase, unit: "", accent: hb.isActive ? ZeehoTheme.green : ZeehoTheme.textSecondary)
                    MetricTile(title: "已推帧数", value: "\(hb.sentFrames)", unit: "帧", accent: ZeehoTheme.cyan)
                    MetricTile(title: "端口就绪", value: "\(hb.connectedPorts.count)/3", unit: "TCP")
                }
            }
        }
        .dashboardCard()
    }

    // MARK: - 账号与共享容器诊断

    private var appGroupAndAccountSection: some View {
        let res = AppGroupResolver.resolve()
        return VStack(alignment: .leading, spacing: 10) {
            Text("账号与跨进程容器状态")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(ZeehoTheme.textSecondary)

            infoRow("登录账号", ZeehoAPIClient.shared.phone ?? "Token 导入登录")
            infoRow("内部 UserID", ZeehoAPIClient.shared.userId ?? "未探测")
            infoRow("App Group", "\(res.identifier) (\(res.containerAvailable ? "可用" : "不可用"))")
            infoRow("组来源", res.source)
        }
        .dashboardCard()
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).font(.caption).foregroundStyle(ZeehoTheme.textSecondary)
            Spacer()
            Text(value).font(.caption.monospaced()).foregroundStyle(.white).lineLimit(1)
        }
    }

    // MARK: - 工具与退出

    private var toolsSection: some View {
        VStack(spacing: 10) {
            Button { showGatewaySheet = true } label: {
                HStack {
                    Label("网关签名与密钥配置", systemImage: "key.horizontal.fill")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }
                .foregroundStyle(.white)
                .dashboardCard(padding: 14)
            }

            Button { showLogsSheet = true } label: {
                HStack {
                    Label("实时诊断日志中心（\(diagnostics.entries.count) 条）", systemImage: "doc.text.magnifyingglass")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption)
                }
                .foregroundStyle(.white)
                .dashboardCard(padding: 14)
            }

            Button(role: .destructive) {
                showLogoutConfirm = true
            } label: {
                Text("退出当前账号")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(ZeehoTheme.red.opacity(0.18))
                    .foregroundStyle(ZeehoTheme.red)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
        }
    }
}

/// 包装系统 RPSystemBroadcastPickerView（隐藏麦克风按钮，直接指向 ZeehoLiteBroadcast）
struct BroadcastPickerRepresentable: UIViewRepresentable {
    let preferredExtension: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 48, height: 48))
        picker.preferredExtension = preferredExtension
        picker.showsMicrophoneButton = false
        for subview in picker.subviews {
            if let btn = subview as? UIButton {
                btn.imageView?.tintColor = UIColor(red: 43/255, green: 212/255, blue: 242/255, alpha: 1)
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = preferredExtension
    }
}

/// 网关签名参数编辑弹窗
struct GatewayConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var cfg: GatewayConfig = ZeehoAPIClient.shared.config

    var body: some View {
        NavigationStack {
            Form {
                Section("App 网关签名（tapi.zeehoev.com）") {
                    TextField("AppId", text: $cfg.appId).autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextField("AppSecret", text: $cfg.appSecret).autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextField("登录 Basic 凭据", text: $cfg.basicAuth).autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                Section("H5 签到网关签名（h5.zeehoev.com）") {
                    TextField("H5 AppId", text: $cfg.h5AppId).autocorrectionDisabled().textInputAutocapitalization(.never)
                    TextField("H5 AppSecret", text: $cfg.h5AppSecret).autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                Section("可选：AES 密文控车模式") {
                    Toggle("使用 AES 密文开关锁", isOn: $cfg.useEncryptedUnlock)
                    if cfg.useEncryptedUnlock {
                        TextField("32 位 AES 密钥", text: $cfg.vehicleAesKey)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }
                Section {
                    Button("恢复默认网关参数", role: .destructive) {
                        cfg = .standard
                    }
                }
            }
            .navigationTitle("网关与签名配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        ZeehoAPIClient.shared.config = cfg
                        dismiss()
                    }
                }
            }
        }
    }
}

/// 诊断日志查看与导出弹窗
private struct DiagnosticsLogSheet: View {
    @ObservedObject private var diagnostics = DiagnosticsStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(diagnostics.entries.reversed()) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.formattedLine)
                            .font(.caption2.monospaced())
                            .foregroundStyle(color(for: entry.level))
                            .textSelection(.enabled)
                    }
                    .listRowBackground(ZeehoTheme.card)
                }
            }
            .scrollContentBackground(.hidden)
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("清空") { diagnostics.clear() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        ShareLink(item: diagnostics.exportText()) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        Button("关闭") { dismiss() }
                    }
                }
            }
        }
    }

    private func color(for level: DiagnosticEntry.Level) -> Color {
        switch level {
        case .ok: return ZeehoTheme.green
        case .warn: return ZeehoTheme.amber
        case .error: return ZeehoTheme.red
        case .info: return .white
        }
    }
}
