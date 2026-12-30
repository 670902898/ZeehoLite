import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Tab 3：设置与车机互联总控页（聚合车机互联、电池 BMS、个性化涂装/音效、OTA、单实例灵动岛/小组件、每日签到盲盒、多账号与诊断日志导出）
struct SettingsTabView: View {
    @EnvironmentObject private var appState: NativeAppState
    @EnvironmentObject private var bmsManager: ExternalBmsManager
    @Binding var path: [NativeRoute]

    var body: some View {
        ScrollView {
            RootScrollCollapseTracker()

            VStack(spacing: 16) {
                accountSummaryHeader

                settingsGroup("车机互联与蓝牙硬件") {
                    settingsNavRow("离屏地图投屏导航", subtitle: "锁屏后台持续推流 H.264 导航画面", icon: "map.fill", tint: .blue, route: .offscreenNavCast)
                    Divider().padding(.leading, 48)
                    settingsNavRow("蓝牙孪生仪表", subtitle: "实时功率 · 极光 HUD · GPS 真实车速", icon: "gauge.with.dots.needle.67percent", tint: .purple, route: .bluetoothGauge)
                    Divider().padding(.leading, 48)
                    settingsNavRow("感应解锁 3.0 双蓝牙向导", subtitle: "ZEEHOK1 + ZEEHOK2 系统级 HID 配对", icon: "wave.3.forward.circle.fill", tint: .green, route: .inductiveUnlock3)
                    Divider().padding(.leading, 48)
                    settingsNavRow(
                        "蓝牙电池 BMS",
                        subtitle: bmsManager.isConnected ? "已连接 \(bmsManager.connectedDeviceName ?? "保护板")" : "20S 单体压差监控与容量自动同步",
                        icon: "bolt.batteryblock.fill",
                        tint: .mint,
                        route: .bmsDetail
                    )
                    Divider().padding(.leading, 48)
                    settingsNavRow("ReplayKit 屏幕镜像", subtitle: "将高德或全屏画面投射至 6.2 寸仪表", icon: "airplayvideo", tint: .cyan, route: .screenMirrorCast)
                    Divider().padding(.leading, 48)
                    settingsNavRow("Apple CarPlay 桥接", subtitle: "MFi 虚拟配件会话与预览", icon: "car.circle.fill", tint: .indigo, route: .carPlayHost)
                }

                settingsGroup("电池校准、外观与音效") {
                    settingsNavRow("电池参数与续航自学习", subtitle: "Z-Link 额定能量 kWh 与充电时间校准", icon: "slider.horizontal.below.square.and.square.filled", tint: .orange, route: .batteryParameters)
                    Divider().padding(.leading, 48)
                    settingsNavRow("3D 车模与车身烤漆涂装", subtitle: "离线 GLB 渲染 · 全系车模库 · 自由改色", icon: "cube.transparent.fill", tint: .pink, route: .artworkSettings)
                    Divider().padding(.leading, 48)
                    settingsNavRow("自定义锁车/开机音效市场", subtitle: "内置粤语/热门铃声试听与 BLE2 下发", icon: "music.quarternote.3", tint: .red, route: .audioMarket)
                    Divider().padding(.leading, 48)
                    settingsNavRow("车机 OTA 固件版本", subtitle: "查询仪表与 T-Box 固件更新", icon: "arrow.down.circle.fill", tint: .teal, route: .otaInfo)
                }

                settingsGroup("系统能力、积分与诊断") {
                    settingsNavRow("桌面小组件、灵动岛与后台保活", subtitle: "单实例防重实时活动 · 充电定位保活", icon: "platter.filled.top.iphone", tint: .blue, route: .systemSurfaces)
                    Divider().padding(.leading, 48)
                    settingsNavRow("每日签到、连签盲盒与积分", subtitle: "支持 Siri 快捷指令一键签到", icon: "gift.fill", tint: .orange, route: .pointsAndSignIn)
                    Divider().padding(.leading, 48)
                    settingsNavRow("车辆消息通知中心", subtitle: "震动告警与系统通知记录", icon: "bell.badge.fill", tint: .yellow, route: .messages)
                    Divider().padding(.leading, 48)
                    settingsNavRow("多账号与车库管理", subtitle: "切换账号、改车牌、绑定与解绑", icon: "person.2.badge.key.fill", tint: .cyan, route: .garageAndAccounts)
                    Divider().padding(.leading, 48)
                    settingsNavRow("诊断日志查看与导出", subtitle: "一键导出完整运行与蓝牙/投屏日志", icon: "doc.text.magnifyingglass", tint: .gray, route: .diagnosticsLog)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 112)
        }
        .coordinateSpace(name: "rootTabScroll")
        .background(Color(.systemGroupedBackground))
        .navigationTitle("设置")
    }

    private var accountSummaryHeader: some View {
        Button {
            path.append(.garageAndAccounts)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(appState.activeAccount?.displayTitle ?? "极核车主")
                        .font(.headline)
                        .foregroundStyle(Color.primary)
                    Text("已聚合 \(appState.accountSnapshot.accounts.count) 个账号 · \(appState.vehicles.count) 台车辆 · 当前 \(appState.selectedVehicle?.name ?? "—")")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func settingsGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                content()
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func settingsNavRow(_ title: String, subtitle: String, icon: String, tint: Color, route: NativeRoute) -> some View {
        Button {
            path.append(route)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(tint, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body).foregroundStyle(Color.primary)
                    Text(subtitle).font(.caption2).foregroundStyle(Color.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 1. 桌面小组件、单实例灵动岛与后台定位保活设置页

struct SystemSurfacesSettingsView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var pickedWallpaper: PhotosPickerItem?

    var body: some View {
        Form {
            Section("桌面小组件与灵动岛实时活动") {
                Toggle("启用桌面小组件与灵动岛同步", isOn: $appState.surfacePrefs.enabled)
                Toggle("驻车/骑行灵动岛实时活动", isOn: $appState.surfacePrefs.liveVehicleActivity)
                    .disabled(!appState.surfacePrefs.enabled)
                Toggle("充电进度灵动岛实时活动", isOn: $appState.surfacePrefs.liveChargingActivity)
                    .disabled(!appState.surfacePrefs.enabled)
                Toggle("允许小组件后台独立刷新车况", isOn: $appState.surfacePrefs.independentRefreshEnabled)
                    .disabled(!appState.surfacePrefs.enabled)
                Text("灵动岛采用单实例串行门闩去重队列，彻底杜绝并发跳出多个重复实时活动，并自动同步主页面「软件估算续航」口径。")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            Section("后台低功耗定位保活（充电持续采样）") {
                Picker("后台保活策略", selection: $appState.surfacePrefs.keepAliveMode) {
                    Text("关闭").tag("off")
                    Text("仅充电期间保活（推荐）").tag("charging")
                    Text("始终后台保活").tag("always")
                }
                Text("开启「仅充电期间保活」后，车辆充电时将自动维持后台采样以精确学习 85% 恒压段充电曲线并实时刷新灵动岛。")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            Section("首页自定义壁纸") {
                PhotosPicker(selection: $pickedWallpaper, matching: .images) {
                    Label("从相册选择首页毛玻璃背景图", systemImage: "photo.fill")
                }
                if !appState.homeWallpaperFilename.isEmpty {
                    Button("清除首页自定义背景", role: .destructive) {
                        appState.homeWallpaperFilename = ""
                        UserDefaults.standard.removeObject(forKey: "zeehocoui.native.home_wallpaper.v1")
                    }
                }
            }
        }
        .navigationTitle("小组件与灵动岛")
        .onChange(of: pickedWallpaper) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data),
                   let jpg = img.jpegData(compressionQuality: 0.85),
                   let dir = try? Vehicle3DAssetManager.customArtDirectory() {
                    let name = "wallpaper-\(Int(Date().timeIntervalSince1970)).jpg"
                    try? jpg.write(to: dir.appendingPathComponent(name), options: .atomic)
                    appState.homeWallpaperFilename = name
                    UserDefaults.standard.set(name, forKey: "zeehocoui.native.home_wallpaper.v1")
                    appState.showToast("首页背景已更新")
                }
            }
        }
    }
}

// MARK: - 2. 自定义音效市场与 BLE2 下发页（加载内置 coui_audio_market.json）

struct AudioMarketAndPushView: View {
    @EnvironmentObject private var appState: NativeAppState
    @EnvironmentObject private var bleManager: ZeehoBleVehicleManager

    @State private var items: [AudioMarketItem] = []
    @State private var selectedCategory = "全部"
    @State private var playingId: String?
    @State private var player: AVPlayer?
    @State private var showFileImporter = false
    @State private var isPushing = false

    private var categories: [String] {
        let cats = Array(Set(items.map(\.category))).sorted()
        return ["全部"] + cats
    }

    private var filteredItems: [AudioMarketItem] {
        selectedCategory == "全部" ? items : items.filter { $0.category == selectedCategory }
    }

    var body: some View {
        List {
            if let prog = bleManager.audioTransferProgress {
                Section("正在通过 BLE2 向仪表传输音效") {
                    ProgressView(value: prog)
                    Text("已完成 \(Int((prog * 100).rounded()))%，请保持仪表常亮…")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }

            Section {
                Button {
                    showFileImporter = true
                } label: {
                    Label("从「文件」选择本地 MP3 音效下发至车机", systemImage: "folder.badge.plus")
                }
                .disabled(isPushing)
            }

            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories, id: \.self) { cat in
                            Button {
                                selectedCategory = cat
                            } label: {
                                Text(cat)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(selectedCategory == cat ? Color.accentColor : Color(.tertiarySystemFill), in: Capsule())
                                    .foregroundStyle(selectedCategory == cat ? Color.white : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

                ForEach(filteredItems) { item in
                    HStack(spacing: 12) {
                        Button {
                            togglePreview(item)
                        } label: {
                            Image(systemName: playingId == item.id ? "stop.circle.fill" : "play.circle.fill")
                                .font(.title2)
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)

                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.subheadline.weight(.semibold))
                            Text("\(item.category) · \(item.author) · \(item.durationText)")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        Button("下发") {
                            downloadAndPush(item)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isPushing)
                    }
                }
            } header: {
                Text("精选车机音效市场（共 \(filteredItems.count) 首）")
            }
        }
        .navigationTitle("自定义音效")
        .onAppear { loadBundledMarket() }
        .onDisappear {
            player?.pause()
            playingId = nil
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.mp3, .audio], allowsMultipleSelection: false) { res in
            guard case .success(let urls) = res, let url = urls.first, let v = appState.selectedVehicle else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                isPushing = true
                Task {
                    do {
                        try await bleManager.pushCustomAudioMp3Data(data, to: v)
                        appState.showToast("音效已下发至车机仪表")
                    } catch {
                        appState.showToast(error.localizedDescription)
                    }
                    isPushing = false
                }
            }
        }
    }

    private func loadBundledMarket() {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "coui_audio_market", withExtension: "json"),
            Bundle.main.resourceURL?.appendingPathComponent("Resources/coui_audio_market.json"),
        ]
        guard let url = candidates.compactMap({ $0 }).first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = root["items"] as? [[String: Any]] else { return }
        items = arr.compactMap { row in
            guard let id = JSONValue.string(row["id"]),
                  let name = JSONValue.string(row["name"]),
                  let link = JSONValue.string(row["url"]) else { return nil }
            let cat = JSONValue.string(row["category"]) ?? "精选"
            let author = JSONValue.string(row["author"]) ?? "极核社区"
            let ms = JSONValue.int(row["duration_ms"]) ?? 0
            let sec = max(1, ms / 1000)
            return AudioMarketItem(id: id, title: name, category: cat, author: author, url: link, durationText: "\(sec)s")
        }
    }

    private func togglePreview(_ item: AudioMarketItem) {
        if playingId == item.id {
            player?.pause()
            playingId = nil
            return
        }
        guard let url = URL(string: item.url) else { return }
        player = AVPlayer(url: url)
        player?.play()
        playingId = item.id
    }

    private func downloadAndPush(_ item: AudioMarketItem) {
        guard let v = appState.selectedVehicle, let url = URL(string: item.url) else { return }
        isPushing = true
        Task {
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                try await bleManager.pushCustomAudioMp3Data(data, to: v)
                appState.showToast("「\(item.title)」已传输至仪表")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isPushing = false
        }
    }
}

// MARK: - 3. OTA 固件版本信息页

struct OtaFirmwareInfoView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var info = OtaVersionInfo()
    @State private var isLoading = true

    var body: some View {
        List {
            if isLoading {
                ProgressView("正在检查车机固件版本…")
            } else {
                Section("当前车机固件") {
                    LabeledContent("当前版本", value: info.currentVersion)
                    if let target = info.targetVersion {
                        LabeledContent("最新可用版本", value: target)
                    }
                    LabeledContent("状态", value: info.hasUpdate ? "发现新固件（请在车机仪表确认升级）" : "已是最新稳定版本")
                }
                if !info.releaseNotes.isEmpty {
                    Section("版本说明") {
                        Text(info.releaseNotes).font(.footnote).foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        .navigationTitle("OTA 固件版本")
        .task {
            guard let v = appState.selectedVehicle,
                  let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else {
                isLoading = false
                return
            }
            info = await ZeehoCloudClient.shared.fetchOtaInfo(vin: v.vinNo, token: acc.token, userId: acc.userId)
            isLoading = false
        }
    }
}

// MARK: - 4. 每日签到、30 天连签盲盒与积分明细页

struct PointsAndSignInView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var isBusy = false

    var body: some View {
        let board = appState.pointsDashboard

        List {
            Section {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("当前可用积分").font(.caption).foregroundStyle(Color.secondary)
                            Text("\(board.totalPoints)")
                                .font(.system(size: 38, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.accentColor)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 4) {
                            Text("本月已签 \(board.signIn.signCount) 天")
                                .font(.subheadline.weight(.semibold))
                            if board.signIn.continueDays > 0 {
                                Text("连续签到 \(board.signIn.continueDays) 天")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            performSignIn()
                        } label: {
                            Label(board.signIn.signedToday ? "今日已签到" : "立即每日签到", systemImage: "checkmark.seal.fill")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isBusy || board.signIn.signedToday)

                        Button {
                            openBlindBox()
                        } label: {
                            Label("开连签盲盒", systemImage: "gift.fill")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .disabled(isBusy)
                    }
                }
                .padding(.vertical, 6)
            }

            Section("近期积分流水") {
                if board.records.isEmpty {
                    Text("暂无积分变动记录").font(.footnote).foregroundStyle(Color.secondary)
                } else {
                    ForEach(board.records) { rec in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.title).font(.subheadline)
                                Text(rec.timeText).font(.caption2).foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            Text(rec.delta >= 0 ? "+\(rec.delta)" : "\(rec.delta)")
                                .font(.subheadline.bold().monospacedDigit())
                                .foregroundStyle(rec.delta >= 0 ? Color.green : Color.primary)
                        }
                    }
                }
            }
        }
        .navigationTitle("每日签到与积分")
        .task { await reload() }
        .refreshable { await reload() }
    }

    private func reload() async {
        guard let acc = appState.activeAccount else { return }
        appState.pointsDashboard = await ZeehoCloudClient.shared.fetchPointsDashboard(token: acc.token, userId: acc.userId)
    }

    private func performSignIn() {
        guard let acc = appState.activeAccount else { return }
        isBusy = true
        Task {
            do {
                let (msg, _) = try await ZeehoCloudClient.shared.performDailySignIn(token: acc.token, userId: acc.userId)
                appState.showToast(msg)
                await reload()
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }

    private func openBlindBox() {
        guard let acc = appState.activeAccount else { return }
        isBusy = true
        Task {
            do {
                let (msg, _) = try await ZeehoCloudClient.shared.openSignInBlindBox(token: acc.token, userId: acc.userId)
                appState.showToast(msg)
                await reload()
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isBusy = false
        }
    }
}

// MARK: - 5. 消息通知中心页

struct MessageCenterView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var isLoading = true

    var body: some View {
        List {
            if isLoading && appState.messages.isEmpty {
                ProgressView("正在同步车辆消息…")
            } else if appState.messages.isEmpty {
                ContentUnavailableView("暂无车辆消息", systemImage: "bell.slash")
            } else {
                ForEach(appState.messages) { msg in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            if !msg.isRead {
                                Circle().fill(Color.red).frame(width: 7, height: 7)
                            }
                            Text(msg.title).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(msg.timeText).font(.caption2).foregroundStyle(Color.secondary)
                        }
                        Text(msg.content).font(.footnote).foregroundStyle(Color.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("消息中心")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("全部已读") {
                    guard let acc = appState.activeAccount else { return }
                    Task {
                        await ZeehoCloudClient.shared.markAllMessagesRead(token: acc.token, userId: acc.userId)
                        await reload()
                    }
                }
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        guard let acc = appState.activeAccount else {
            isLoading = false
            return
        }
        isLoading = true
        appState.messages = await ZeehoCloudClient.shared.fetchMessages(token: acc.token, userId: acc.userId)
        isLoading = false
    }
}

// MARK: - 6. 实时诊断日志查看与一键导出 .txt 页

struct DiagnosticsLogView: View {
    @ObservedObject private var logger = DiagnosticsStore.shared
    @EnvironmentObject private var appState: NativeAppState

    var body: some View {
        let exportContent = logger.exportText(
            extraSummary: "SelectedVehicle: \(appState.selectedVehicle?.name ?? "none") (VIN suffix: \(appState.selectedVehicle?.vinSuffix ?? "-"))"
        )

        List {
            Section {
                ShareLink(
                    item: exportContent,
                    preview: SharePreview("zeeho-native-ios-log.txt")
                ) {
                    Label("分享 / 导出完整诊断日志 (.txt)", systemImage: "square.and.arrow.up")
                }

                Button("清空本地缓存日志", role: .destructive) {
                    logger.clear()
                }
            }

            Section("最新运行事件（共 \(logger.entries.count) 条）") {
                ForEach(logger.entries.prefix(150)) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(entry.tag)
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(badgeColor(entry.level).opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(badgeColor(entry.level))
                            Spacer()
                            Text(entry.timestamp, style: .time)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.secondary)
                        }
                        Text(entry.message)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(Color.primary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .navigationTitle("诊断日志")
    }

    private func badgeColor(_ level: DiagnosticsStore.Level) -> Color {
        switch level {
        case .info: return .blue
        case .ok: return .green
        case .warn: return .orange
        case .error: return .red
        }
    }
}
