import PhotosUI
import ReplayKit
import SwiftUI
import UIKit

/// 1:1 复刻 Z-Link 0.8.24 第 4 底栏「设置」页：车辆档案 + 外观/自定义车图 + 后轮胎径修正 + 高德 Key + AE3 Pro 仪表投屏 + 诊断与账号
struct CastAndSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var cast = CastSessionManager.shared
    @ObservedObject private var navi = AmapNavigationManager.shared
    @ObservedObject private var diagnostics = DiagnosticsStore.shared

    @State private var pickedPhotoItem: PhotosPickerItem?
    @State private var showArchiveSheet = false
    @State private var showGatewaySheet = false
    @State private var showLogsSheet = false
    @State private var showLogoutConfirm = false
    @State private var amapKeyDraft = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    headerBlock
                    vehicleSection
                    appearanceSection
                    tireCorrectionSection
                    amapKeySection
                    castSection
                    toolsSection
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .onAppear {
                amapKeyDraft = navi.amapKey
                cast.startMonitoring()
            }
            .onDisappear { cast.stopMonitoring() }
            .onChange(of: pickedPhotoItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    if let raw = try? await newItem.loadTransferable(type: Data.self) {
                        let compressed = Self.compressVehiclePhoto(raw)
                        await MainActor.run {
                            appState.saveCustomVehicleImage(compressed)
                            appState.showToast("首页车辆图片已更新")
                        }
                    }
                    await MainActor.run {
                        pickedPhotoItem = nil
                    }
                }
            }
            .sheet(isPresented: $showArchiveSheet) { VehicleArchiveSheet() }
            .sheet(isPresented: $showGatewaySheet) { GatewayConfigSheet() }
            .sheet(isPresented: $showLogsSheet) { DiagnosticsLogSheet() }
            .confirmationDialog("确认退出当前极核账号？", isPresented: $showLogoutConfirm, titleVisibility: .visible) {
                Button("退出登录", role: .destructive) { appState.logout() }
                Button("取消", role: .cancel) {}
            }
        }
    }

    // MARK: - 顶部标题

    private var headerBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("设置")
                .font(.system(size: 32, weight: .bold))
                .foregroundStyle(.primary)
            Text("版本 1.0.0 · 车控与数据直连官方网关 zeehoev.com")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }

    // MARK: - 车辆区块

    private var vehicleSection: some View {
        let currentName = appState.selectedVehicle?.name ?? "AE3 Pro"
        return VStack(alignment: .leading, spacing: 12) {
            sectionTitle("车辆")

            HStack(spacing: 14) {
                Image(systemName: "scooter")
                    .font(.system(size: 19))
                    .foregroundStyle(.primary)
                    .frame(width: 26)
                Text("当前车辆")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                if appState.vehicles.count > 1 {
                    Menu {
                        ForEach(appState.vehicles) { v in
                            Button {
                                appState.selectVehicle(vin: v.vinNo)
                            } label: {
                                Label(v.name, systemImage: v.vinNo == appState.selectedVehicle?.vinNo ? "checkmark" : "scooter")
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(currentName).foregroundStyle(.secondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                } else {
                    Text(currentName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 6)

            Button {
                showArchiveSheet = true
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "barcode")
                        .font(.system(size: 19))
                        .foregroundStyle(.primary)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("车辆档案")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("车架号、车型代码、云端密钥与 App Group 状态")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                Capsule()
                    .fill(ZeehoTheme.blue)
                    .frame(width: 3, height: 14)
                Text("这台车的设置")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ZeehoTheme.blue)
                Text("· \(currentName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 6)
        }
    }

    // MARK: - 外观（自定义车辆图片 + 主题）

    private var appearanceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("外观")

            PhotosPicker(selection: $pickedPhotoItem, matching: .images) {
                HStack(spacing: 14) {
                    Image(systemName: "photo")
                        .font(.system(size: 19))
                        .foregroundStyle(.primary)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("车辆图片")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Text("从相册选择 AE3 Pro 实拍图展示在首页")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(appState.customVehicleImageData != nil ? "已上传" : "未上传")
                        .font(.subheadline)
                        .foregroundStyle(appState.customVehicleImageData != nil ? ZeehoTheme.blue : .secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if appState.customVehicleImageData != nil {
                HStack {
                    Spacer()
                    Button("恢复默认车辆图示", role: .destructive) {
                        appState.saveCustomVehicleImage(nil)
                        appState.showToast("已恢复默认车辆图示")
                    }
                    .font(.caption)
                }
            }

            HStack(spacing: 14) {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 19))
                    .foregroundStyle(.primary)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text("主题")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                    Text("默认纯黑 / 浅色 / 跟随系统")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    ForEach(AppState.AppearanceMode.allCases) { mode in
                        Button {
                            appState.appearanceMode = mode
                        } label: {
                            Label(mode.rawValue, systemImage: appState.appearanceMode == mode ? "checkmark" : "circle")
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(appState.appearanceMode.rawValue)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.vertical, 6)
        }
    }

    // MARK: - 轮胎与行程（后轮规格 + 行程与速度修正）

    private var tireCorrectionSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("轮胎与行程")

            HStack(spacing: 14) {
                Image(systemName: "circle.dashed")
                    .font(.system(size: 19))
                    .foregroundStyle(.primary)
                    .frame(width: 26)
                Text("后轮规格")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Menu {
                    ForEach(AppState.RearTireSpec.allCases) { spec in
                        Button {
                            appState.rearTireSpec = spec
                            if spec != .stock90_90_10 && !appState.tireCorrectionEnabled {
                                appState.tireCorrectionEnabled = true
                            }
                        } label: {
                            Label(spec.rawValue, systemImage: appState.rearTireSpec == spec ? "checkmark" : "circle.dashed")
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(appState.rearTireSpec.rawValue)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .padding(.vertical, 6)

            HStack(spacing: 14) {
                Image(systemName: "ruler")
                    .font(.system(size: 19))
                    .foregroundStyle(.primary)
                    .frame(width: 26)
                Text("行程与速度修正")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Toggle("", isOn: $appState.tireCorrectionEnabled)
                    .labelsHidden()
                    .tint(ZeehoTheme.blue)
            }
            .padding(.vertical, 4)

            Text(
                appState.tireCorrectionEnabled
                    ? "已开启：行程里的里程与速度按 ×\(String(format: "%.3f", appState.mileageCorrectionFactor)) 换算（后轮 \(appState.rearTireSpec.rawValue) 对比原厂 90/90-10）"
                    : "未开启：按车机原厂表显里程与速度显示；如改装大胎径后轮，选择规格并开启即可自动修正"
            )
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - 高德导航 Key 配置

    private var amapKeySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("高德自绘导航（电动自行车）")

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Web 服务 Key", systemImage: "map.fill")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    StatusPill(text: navi.hasKey ? "已配置" : "未填写", color: navi.hasKey ? ZeehoTheme.green : ZeehoTheme.amber)
                }

                HStack(spacing: 8) {
                    TextField("粘贴高德开放平台 Web 服务 Key", text: $amapKeyDraft)
                        .font(.subheadline.monospaced())
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(10)
                        .background(ZeehoTheme.cardElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    Button("保存") {
                        navi.amapKey = amapKeyDraft
                        appState.showToast("高德导航 Key 已保存")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ZeehoTheme.blue)
                }

                Toggle("导航语音播报", isOn: $navi.voiceEnabled)
                    .tint(ZeehoTheme.blue)
                    .font(.subheadline)

                Text("在 lbs.amap.com 添加「Web 服务」类型 Key，不绑定 Bundle ID，全能签改包名也能稳定使用。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .dashboardCard()
        }
    }

    // MARK: - AE3 Pro 6.2 寸仪表投屏（1024×600）

    private var castSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("AE3 Pro 6.2 寸仪表投屏")

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Wi-Fi 仪表投屏 (1024×600)", systemImage: "airplayvideo")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    StatusPill(text: cast.isRouteReady ? "热点就绪" : "待连热点", color: cast.isRouteReady ? ZeehoTheme.green : ZeehoTheme.amber)
                }

                Text(cast.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    TextField("车机热点名（ZEEHO-xxxx）", text: $cast.ssidInput)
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

                Picker("推流帧率", selection: $cast.selectedPreset) {
                    ForEach(CastSessionManager.Preset.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.segmented)

                HStack(spacing: 10) {
                    Button {
                        _ = cast.prepareBroadcastGrant()
                    } label: {
                        Label("1. 准备投屏", systemImage: "checkmark.shield.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(ZeehoTheme.blue)
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    if cast.activeGrant != nil {
                        Button("停止") { cast.stopBroadcast() }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(ZeehoTheme.red.opacity(0.14))
                            .foregroundStyle(ZeehoTheme.red)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("2. 启动系统屏幕直播")
                            .font(.subheadline.weight(.semibold))
                        Text("连好车机 Wi-Fi 后点右侧按钮选「ZeehoLite 投屏」，即可投上高德自绘导航")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    BroadcastPickerRepresentable(preferredExtension: cast.broadcastExtensionBundleID)
                        .frame(width: 44, height: 44)
                        .background(ZeehoTheme.blue.opacity(0.14))
                        .clipShape(Circle())
                }
                .padding(10)
                .background(ZeehoTheme.cardElevated)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                if let hb = cast.heartbeat, hb.isFresh {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        MetricTile(title: "状态", value: hb.phase, unit: "", accent: hb.isActive ? ZeehoTheme.green : .secondary)
                        MetricTile(title: "已推帧数", value: "\(hb.sentFrames)", unit: "帧", accent: ZeehoTheme.blue)
                        MetricTile(title: "端口", value: "\(hb.connectedPorts.count)/3", unit: "TCP")
                    }
                }
            }
            .dashboardCard()
        }
    }

    // MARK: - 高级工具与退出

    private var toolsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("高级与诊断")

            Button { showGatewaySheet = true } label: {
                HStack {
                    Label("网关签名与密钥配置", systemImage: "key.horizontal")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .foregroundStyle(.primary)
                .dashboardCard(padding: 14)
            }

            Button { showLogsSheet = true } label: {
                HStack {
                    Label("实时诊断日志中心（\(diagnostics.entries.count) 条）", systemImage: "doc.text.magnifyingglass")
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .foregroundStyle(.primary)
                .dashboardCard(padding: 14)
            }

            Button(role: .destructive) {
                showLogoutConfirm = true
            } label: {
                Text("退出当前账号")
                    .font(.headline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(ZeehoTheme.red.opacity(0.14))
                    .foregroundStyle(ZeehoTheme.red)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .padding(.top, 4)
        }
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
    }

    /// 压缩用户相册导入的车图，限制最长边 1200px 减少内存占用
    private static func compressVehiclePhoto(_ raw: Data) -> Data {
        guard let image = UIImage(data: raw) else { return raw }
        let maxSide: CGFloat = 1200
        let largest = max(image.size.width, image.size.height)
        guard largest > maxSide else {
            return image.jpegData(compressionQuality: 0.85) ?? raw
        }
        let scale = maxSide / largest
        let targetSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return resized.jpegData(compressionQuality: 0.82) ?? raw
    }
}

/// 车辆档案与会话状态弹窗
private struct VehicleArchiveSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let v = appState.selectedVehicle
        let group = AppGroupResolver.resolve()

        NavigationStack {
            List {
                Section("AE3 Pro 车辆信息") {
                    row("车辆名称", v?.name ?? "--")
                    row("车型代码", v?.modelName ?? "--")
                    row("车架号 (VIN)", v?.vinNo ?? "--")
                    row("表显总里程", v.map { String(format: "%.1f km", $0.totalMileageKm) } ?? "--")
                    row("4G 在线态", (v?.isOnline == true) ? "在线" : "离线")
                    row("蓝牙云端密钥", (v?.bleEncryptValue?.isEmpty == false) ? "已就绪 (\(v?.bleEncryptValue?.count ?? 0) 字符)" : "未下发")
                    row("三代无感标记", (v?.inductiveUnlock3Flag == true) ? "是" : "否")
                }

                Section("账号与容器") {
                    row("登录账号", ZeehoAPIClient.shared.phone ?? "Token 导入")
                    row("内部 UserID", ZeehoAPIClient.shared.userId ?? "未探测")
                    row("App Group", "\(group.identifier) (\(group.containerAvailable ? "可用" : "不可用"))")
                }
            }
            .navigationTitle("车辆档案")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline.monospaced())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

struct BroadcastPickerRepresentable: UIViewRepresentable {
    let preferredExtension: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = preferredExtension
        picker.showsMicrophoneButton = false
        for subview in picker.subviews {
            if let btn = subview as? UIButton {
                btn.imageView?.tintColor = UIColor(red: 59/255, green: 130/255, blue: 246/255, alpha: 1)
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = preferredExtension
    }
}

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
                Section("4G 远程控车加密模式") {
                    Toggle("使用官方 AES 密文开关锁", isOn: $cfg.useEncryptedUnlock)
                    if cfg.useEncryptedUnlock {
                        TextField("32 位 AES 密钥", text: $cfg.vehicleAesKey)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                }
                Section {
                    Button("恢复默认网关参数", role: .destructive) { cfg = .standard }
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

private struct DiagnosticsLogSheet: View {
    @ObservedObject private var diagnostics = DiagnosticsStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(diagnostics.entries.reversed()) { entry in
                    Text(entry.formattedLine)
                        .font(.caption2.monospaced())
                        .foregroundStyle(color(for: entry.level))
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("清空") { diagnostics.clear() } }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        ShareLink(item: diagnostics.exportText()) { Image(systemName: "square.and.arrow.up") }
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
        case .info: return .primary
        }
    }
}
