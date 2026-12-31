import SwiftUI

/// Tab 2：车辆参数全量页（100% 对齐原版 0.26.8 协议目录、能力表过滤、滑块/双写/动态功率档位、自定义模式 M1/M2 10 段曲线、胎压/壁纸/主题/音效/NFC/共享入口）
struct ParametersTabView: View {
    @EnvironmentObject private var appState: NativeAppState
    @Binding var path: [NativeRoute]

    @State private var searchText = ""
    @State private var showUnsupported = false
    @State private var pendingValues: [String: String] = [:]
    @State private var sliderDrafts: [String: Double] = [:]

    private var catalogGroups: [VehicleSettingGroup] {
        VehicleSettingGroup.catalog(
            inductiveGen: appState.selectedVehicle?.inductiveGeneration ?? 3,
            chargePowerOptions: appState.chargePowerOptions
        )
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                // 搜索框 + 能力表过滤开关
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Color.secondary)
                    TextField("搜索全部车辆参数项…", text: $searchText)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(Color.secondary)
                        }
                    }
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                if searchText.isEmpty {
                    advancedFeatureGrid
                }

                if appState.vehicleCapabilities.hasLoaded {
                    HStack {
                        Text("已根据当前车辆能力表自动匹配可写项")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Button(showUnsupported ? "仅看本车支持" : "显示全部协议项") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showUnsupported.toggle()
                            }
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .padding(.horizontal, 4)
                }

                ForEach(filteredGroups) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(group.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .padding(.horizontal, 4)

                        VStack(spacing: 0) {
                            ForEach(Array(group.items.enumerated()), id: \.element.id) { idx, item in
                                let supported = appState.vehicleCapabilities.isSupported(item.capabilityCodes)
                                settingRow(item, isSupported: supported != false)
                                if idx < group.items.count - 1 {
                                    Divider().padding(.leading, 48)
                                }
                            }
                        }
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                }

                if searchText.isEmpty {
                    rearTireSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 36)
        }
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle("车辆参数")
        .task {
            if appState.vehicleSettingsMap.isEmpty || !appState.vehicleCapabilities.hasLoaded {
                try? await Task.sleep(nanoseconds: 240_000_000)
                await appState.reloadVehicleSettings()
            }
        }
        .refreshable {
            await appState.reloadVehicleSettings()
        }
    }

    private var filteredGroups: [VehicleSettingGroup] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let caps = appState.vehicleCapabilities
        return catalogGroups.compactMap { grp in
            let matches = grp.items.filter { item in
                let textMatch = q.isEmpty || item.title.lowercased().contains(q) || item.subtitle.lowercased().contains(q)
                guard textMatch else { return false }
                if !q.isEmpty || showUnsupported || !caps.hasLoaded { return true }
                return caps.isSupported(item.capabilityCodes) != false
            }
            return matches.isEmpty ? nil : VehicleSettingGroup(title: grp.title, items: matches)
        }
    }

    private var advancedFeatureGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            navCard(title: "驾驶模式 M1/M2", subtitle: "三档极速·十段功率曲线", icon: "dial.high.fill", tint: .orange) {
                path.append(.customModes)
            }
            navCard(title: "胎压曲线与阈值", subtitle: "24h/7d 统计·报警上下限", icon: "tirepressure", tint: .cyan) {
                path.append(.tireDetail)
            }
            navCard(title: "仪表壁纸库", subtitle: "相册裁切上传·下发仪表", icon: "photo.on.rectangle.angled", tint: .pink) {
                path.append(.meterWallpapers)
            }
            navCard(title: "仪表主题商城", subtitle: "官方表盘主题·一键应用", icon: "paintbrush.pointed.fill", tint: .indigo) {
                path.append(.meterThemes)
            }
            navCard(title: "云端自定义音效", subtitle: "4 槽位配置·市场与 BLE2", icon: "music.quarternote.3", tint: .red) {
                path.append(.audioMarket)
            }
            navCard(title: "电池参数与台账", subtitle: "续航自学习·充放电历史", icon: "bolt.batteryblock.fill", tint: .purple) {
                path.append(.batteryParameters)
            }
            navCard(title: "NFC 钥匙卡", subtitle: "查看已录卡片与改名", icon: "wave.3.right.circle.fill", tint: .blue) {
                path.append(.nfcCards)
            }
            navCard(title: "车辆共享成员", subtitle: "授权家人朋友用车", icon: "person.2.circle.fill", tint: .green) {
                path.append(.vehicleShare)
            }
        }
    }

    private func navCard(title: String, subtitle: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.title2).foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
                    Text(subtitle).font(.caption2).foregroundStyle(Color.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func settingRow(_ item: VehicleSettingItem, isSupported: Bool) -> some View {
        let curVal = readValue(for: item)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: item.icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(isSupported ? Color.accentColor : Color.secondary)
                    .frame(width: 30)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.title).font(.body)
                        if !isSupported {
                            Text("能力表未开放")
                                .font(.system(size: 9, weight: .semibold))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.16), in: Capsule())
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    Text(item.subtitle).font(.caption2).foregroundStyle(Color.secondary)
                }

                Spacer()

                switch item.kind {
                case .toggle:
                    Toggle("", isOn: Binding(
                        get: { curVal == "1" || curVal.lowercased() == "true" },
                        set: { newBool in
                            writeSetting(item: item, newValue: newBool ? "1" : "0")
                        }
                    ))
                    .labelsHidden()
                    .disabled(!isSupported)

                case .select(let options):
                    Menu {
                        ForEach(options) { opt in
                            Button {
                                writeSetting(item: item, newValue: opt.value)
                            } label: {
                                HStack {
                                    Text(opt.label)
                                    if curVal == opt.value {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(options.first(where: { $0.value == curVal })?.label ?? (curVal.isEmpty ? "未读" : curVal))
                                .font(.subheadline)
                                .foregroundStyle(isSupported ? Color.accentColor : Color.secondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background((isSupported ? Color.accentColor : Color.secondary).opacity(0.10), in: Capsule())
                    }
                    .disabled(!isSupported)

                case .slider(let minV, let maxV, _, let unit):
                    let shown = Int((sliderDrafts[item.key] ?? Double(curVal) ?? Double(minV)).rounded())
                    Text("\(min(maxV, max(minV, shown)))\(unit)")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.accentColor)

                case .readOnly(let unit):
                    Text(curVal.isEmpty ? "--" : "\(curVal) \(unit)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                }
            }

            if case .slider(let minV, let maxV, let stepV, _) = item.kind {
                let currentDouble = sliderDrafts[item.key] ?? Double(curVal) ?? Double(minV)
                Slider(
                    value: Binding(
                        get: { min(Double(maxV), max(Double(minV), currentDouble)) },
                        set: { sliderDrafts[item.key] = $0 }
                    ),
                    in: Double(minV)...Double(maxV),
                    step: Double(stepV),
                    onEditingChanged: { editing in
                        if !editing, let val = sliderDrafts[item.key] {
                            let snapped = Int((val / Double(stepV)).rounded()) * stepV
                            let clamped = min(maxV, max(minV, snapped))
                            sliderDrafts.removeValue(forKey: item.key)
                            writeSetting(item: item, newValue: "\(clamped)")
                        }
                    }
                )
                .disabled(!isSupported)
                .padding(.leading, 42)
            }
        }
        .opacity(isSupported ? 1.0 : 0.55)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var rearTireSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("后轮胎径里程修正")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.secondary)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 10) {
                Picker("后轮轮胎规格", selection: $appState.rearTireSpec) {
                    ForEach(RearTireSpecOption.allCases) { opt in
                        Text(opt.label).tag(opt)
                    }
                }
                Text("更换非原厂规格后轮后，选择对应规格可自动对总里程、单次行程速度及软件估算续航做周长比例校准。")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private func readValue(for item: VehicleSettingItem) -> String {
        if let pending = pendingValues[item.key] { return pending }
        if let gate = item.gateKey {
            let gVal = lookupMap(gate).lowercased()
            if gVal == "0" || gVal == "false" { return "0" }
            if gVal != "1" && gVal != "true" { return "" }
        }
        for k in item.readKeys {
            let v = lookupMap(k)
            if !v.isEmpty {
                if v == "true" { return "1" }
                if v == "false" { return "0" }
                return v
            }
        }
        return ""
    }

    private func lookupMap(_ keyPath: String) -> String {
        if keyPath.contains(".") {
            let parts = keyPath.split(separator: ".").map(String.init)
            if parts.count == 2,
               let sub = appState.vehicleSettingsMap[parts[0]] as? [String: Any],
               let v = JSONValue.string(sub[parts[1]]) {
                return v
            }
            return ""
        }
        return JSONValue.string(appState.vehicleSettingsMap[keyPath]) ?? ""
    }

    private func writeSetting(item: VehicleSettingItem, newValue: String) {
        guard let vehicle = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? appState.activeAccount else { return }
        let prev = pendingValues[item.key]
        pendingValues[item.key] = newValue
        Task {
            do {
                try await ZeehoCloudClient.shared.updateVehicleSetting(
                    vin: vehicle.vinNo,
                    item: item,
                    value: newValue,
                    beforeSettings: appState.vehicleSettingsMap,
                    token: acc.token,
                    userId: acc.userId
                )
                await appState.reloadVehicleSettings()
                if item.key == "lowPower", let vLow = Int(newValue), (5...50).contains(vLow) {
                    appState.surfacePrefs.lowSocThreshold = vLow
                    UserDefaults.standard.removeObject(forKey: "zeehocoui.native.user_low_soc_override.v1")
                }
                pendingValues.removeValue(forKey: item.key)
                appState.showToast("\(item.title) 已下发并回读确认")
            } catch {
                if let prev { pendingValues[item.key] = prev } else { pendingValues.removeValue(forKey: item.key) }
                appState.showToast(error.localizedDescription)
            }
        }
    }
}

// MARK: - 100% 还原原版 0.26.8 自定义驾驶模式页（六模式启停、三档极速、M1/M2 十段油门功率曲线编辑器）

struct CustomDrivingModesView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var modes: [DrivingModeItem] = []
    @State private var isLoading = true
    @State private var isSaving = false
    @State private var editingCustomMode: DrivingModeCode?

    var body: some View {
        List {
            if isLoading && modes.isEmpty {
                ProgressView("正在读取车辆驾驶模式与极速配置…")
            } else {
                Section {
                    ForEach(modes) { item in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.mode.isCustom ? (item.param?.modeName ?? item.mode.displayName) : item.mode.displayName)
                                        .font(.headline)
                                    if item.mode.isCustom, let p = item.param {
                                        Text("极速 \(p.maxSpeed) km/h · 回充 \(p.energyRecLevel) 档 · 灵敏度 \(throttleLabel(p.throttleSen))")
                                            .font(.caption)
                                            .foregroundStyle(Color.secondary)
                                    } else if let spd = item.modeMaxSpeed {
                                        Text("当前档位极速：\(spd == 999 ? "无限制" : "\(spd) km/h")")
                                            .font(.caption)
                                            .foregroundStyle(Color.secondary)
                                    }
                                }
                                Spacer()
                                if item.mode.isToggleable {
                                    Toggle("", isOn: Binding(
                                        get: { item.enabled },
                                        set: { toggleMode(item, target: $0) }
                                    ))
                                    .labelsHidden()
                                    .disabled(isSaving)
                                } else {
                                    Text("常驻")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                            }

                            // ECO / STREET / SPORT 三档独立极速调节（commond 63 + rideModel）
                            if let curSpd = item.modeMaxSpeed, item.mode.rideModelWire != nil {
                                let range = speedRange(for: item.mode, current: curSpd)
                                HStack(spacing: 10) {
                                    Text("极速")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                    Menu {
                                        ForEach(Array(range), id: \.self) { v in
                                            Button("\(v) km/h") {
                                                saveStandardSpeed(mode: item.mode, speed: v)
                                            }
                                        }
                                        if item.mode == .sport {
                                            Button("无限制 (999)") {
                                                saveStandardSpeed(mode: item.mode, speed: 999)
                                            }
                                        }
                                    } label: {
                                        Text(curSpd == 999 ? "无限制" : "\(curSpd) km/h")
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 4)
                                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    }
                                    Spacer()
                                }
                            }

                            if item.mode.isCustom {
                                Button {
                                    editingCustomMode = item.mode
                                } label: {
                                    Label("编辑 10 段油门功率曲线与电控参数", systemImage: "waveform.path.ecg")
                                        .font(.subheadline.weight(.medium))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("车辆驾驶模式（至少启用 1 个，最多启用 5 个）")
                }
            }
        }
        .navigationTitle("自定义驾驶模式")
        .task { await reload() }
        .refreshable { await reload() }
        .sheet(item: $editingCustomMode) { modeCode in
            if let item = modes.first(where: { $0.mode == modeCode }) {
                CustomModeCurveEditorSheet(
                    item: item,
                    speedMin: appState.vehicleCapabilities.customSpeedMin,
                    speedMax: appState.vehicleCapabilities.customSpeedMax
                ) { editedParam in
                    saveCustomParam(item: item, param: editedParam)
                }
            }
        }
    }

    private func reload() async {
        isLoading = true
        await appState.reloadVehicleSettings()
        if !appState.drivingModes.isEmpty {
            modes = appState.drivingModes
        } else {
            // 仅在接口未返回数组时给出默认占位展示
            modes = [
                DrivingModeItem(serverId: nil, mode: .assist, enabled: true, switchReported: false, param: nil, modeMaxSpeed: nil),
                DrivingModeItem(serverId: nil, mode: .eco, enabled: true, switchReported: true, param: nil, modeMaxSpeed: JSONValue.int(appState.vehicleSettingsMap["ecoMaxSpeed"])),
                DrivingModeItem(serverId: nil, mode: .street, enabled: true, switchReported: true, param: nil, modeMaxSpeed: JSONValue.int(appState.vehicleSettingsMap["streetMaxSpeed"])),
                DrivingModeItem(serverId: nil, mode: .sport, enabled: true, switchReported: true, param: nil, modeMaxSpeed: JSONValue.int(appState.vehicleSettingsMap["sportMaxSpeed"])),
                DrivingModeItem(serverId: nil, mode: .customM1, enabled: true, switchReported: true, param: .defaultParam(for: .customM1), modeMaxSpeed: nil),
                DrivingModeItem(serverId: nil, mode: .customM2, enabled: false, switchReported: true, param: .defaultParam(for: .customM2), modeMaxSpeed: nil),
            ]
        }
        isLoading = false
    }

    private func toggleMode(_ item: DrivingModeItem, target: Bool) {
        let enabledCount = modes.filter { $0.mode.isToggleable && $0.enabled }.count
        if !target && enabledCount <= 1 {
            appState.showToast("至少需要保留 1 个开启的驾驶模式")
            return
        }
        if target && enabledCount >= 5 {
            appState.showToast("最多同时开启 5 个驾驶模式")
            return
        }
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isSaving = true
        Task {
            do {
                try await ZeehoCloudClient.shared.setDrivingModeEnabled(vin: v.vinNo, item: item, enabled: target, token: acc.token, userId: acc.userId)
                await reload()
                appState.showToast("\(item.mode.displayName) 已\(target ? "开启" : "关闭")")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isSaving = false
        }
    }

    private func saveStandardSpeed(mode: DrivingModeCode, speed: Int) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isSaving = true
        Task {
            do {
                try await ZeehoCloudClient.shared.setStandardModeMaxSpeed(vin: v.vinNo, mode: mode, speed: speed, token: acc.token, userId: acc.userId)
                await reload()
                appState.showToast("\(mode.displayName) 极速已更新为 \(speed == 999 ? "无限制" : "\(speed) km/h")")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isSaving = false
        }
    }

    private func saveCustomParam(item: DrivingModeItem, param: CustomDriveModeParam) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isSaving = true
        Task {
            do {
                try await ZeehoCloudClient.shared.saveCustomDrivingModeSetting(vin: v.vinNo, item: item, editedParam: param, token: acc.token, userId: acc.userId)
                await reload()
                appState.showToast("\(param.modeName) 曲线与参数已下发至车机")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isSaving = false
        }
    }

    private func speedRange(for mode: DrivingModeCode, current: Int) -> ClosedRange<Int> {
        if let cap = appState.vehicleCapabilities.modeSpeedRanges[mode.rawValue] {
            return cap
        }
        switch mode {
        case .eco: return min(15, current)...max(49, current)
        case .street: return min(35, current)...max(65, current)
        case .sport: return min(40, current)...max(86, current)
        default: return 15...90
        }
    }

    private func throttleLabel(_ val: Int) -> String {
        switch val {
        case 1: return "柔和"
        case 5: return "运动"
        default: return "标准"
        }
    }
}

/// M1 / M2 十段油门功率曲线编辑器 Sheet
private struct CustomModeCurveEditorSheet: View {
    let item: DrivingModeItem
    let speedMin: Int
    let speedMax: Int
    let onSave: (CustomDriveModeParam) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var param: CustomDriveModeParam

    init(item: DrivingModeItem, speedMin: Int, speedMax: Int, onSave: @escaping (CustomDriveModeParam) -> Void) {
        self.item = item
        self.speedMin = speedMin
        self.speedMax = max(speedMin + 5, speedMax)
        self.onSave = onSave
        _param = State(initialValue: item.param ?? CustomDriveModeParam.defaultParam(for: item.mode))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本参数") {
                    TextField("模式名称（最多 16 字）", text: $param.modeName)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("最高限速")
                            Spacer()
                            Text("\(param.maxSpeed) km/h").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(min(speedMax, max(speedMin, param.maxSpeed))) },
                                set: { param.maxSpeed = Int($0.rounded()) }
                            ),
                            in: Double(speedMin)...Double(speedMax),
                            step: 1
                        )
                    }

                    Picker("油门响应灵敏度", selection: $param.throttleSen) {
                        Text("柔和 (1)").tag(1)
                        Text("标准 (3)").tag(3)
                        Text("运动 (5)").tag(5)
                    }
                    .pickerStyle(.segmented)

                    Picker("动能回收强度", selection: $param.energyRecLevel) {
                        Text("关 (0)").tag(0)
                        Text("1 档").tag(1)
                        Text("2 档").tag(2)
                        Text("3 档").tag(3)
                        Text("强 (4)").tag(4)
                    }

                    Toggle("电子刹车辅助", isOn: Binding(get: { param.eleBrake == 1 }, set: { param.eleBrake = $0 ? 1 : 0 }))
                    Toggle("eTCS 牵引力控制", isOn: Binding(get: { param.eleTcs == 1 }, set: { param.eleTcs = $0 ? 1 : 0 }))
                }

                Section {
                    // 实时 10 段功率曲线 Canvas（单调递增约束，同原版 CustomDriveModePolicy）
                    Canvas { ctx, size in
                        let pad: CGFloat = 16
                        let w = max(1, size.width - pad * 2)
                        let h = max(1, size.height - pad * 2)

                        // 网格线
                        for step in [0.0, 0.25, 0.5, 0.75, 1.0] {
                            let y = pad + h * (1 - step)
                            var g = Path()
                            g.move(to: CGPoint(x: pad, y: y))
                            g.addLine(to: CGPoint(x: pad + w, y: y))
                            ctx.stroke(g, with: .color(Color.secondary.opacity(0.18)), lineWidth: 0.7)
                        }

                        var path = Path()
                        for (idx, pt) in param.powerCurve.enumerated() {
                            let x = pad + w * CGFloat(idx) / 9.0
                            let y = pad + h * (1.0 - CGFloat(pt.output) / 100.0)
                            if idx == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                        ctx.stroke(path, with: .color(.orange), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))

                        for (idx, pt) in param.powerCurve.enumerated() {
                            let x = pad + w * CGFloat(idx) / 9.0
                            let y = pad + h * (1.0 - CGFloat(pt.output) / 100.0)
                            ctx.fill(Path(ellipseIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)), with: .color(.orange))
                        }
                    }
                    .frame(height: 150)

                    HStack(spacing: 8) {
                        Button("线性标准") {
                            param.powerCurve = CustomDriveModeParam.defaultLinearCurve()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("前段激进") {
                            let vals = [20, 40, 60, 80, 90, 100, 100, 100, 100, 100]
                            param.powerCurve = vals.enumerated().map { PowerCurvePoint(throttle: $0 + 1, output: $1) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("柔顺节能") {
                            let vals = [10, 10, 20, 30, 40, 50, 60, 70, 80, 100]
                            param.powerCurve = vals.enumerated().map { PowerCurvePoint(throttle: $0 + 1, output: $1) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    ForEach(0..<min(10, param.powerCurve.count), id: \.self) { idx in
                        HStack {
                            Text("开度 \((idx + 1) * 10)%")
                                .font(.caption.monospacedDigit())
                                .frame(width: 68, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { Double(param.powerCurve[idx].output) },
                                    set: { param.updateCurvePoint(index: idx, rawOutput: Int($0.rounded())) }
                                ),
                                in: 0...100,
                                step: 10
                            )
                            Text("\(param.powerCurve[idx].output)%")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.orange)
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                } header: {
                    Text("十段油门功率曲线（单调递增，10% 步进）")
                }
            }
            .navigationTitle("编辑 \(param.modeName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("下发保存") {
                        onSave(param)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

/// NFC 卡片钥匙管理页
struct NfcCardsManagementView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var cards: [NfcCardItem] = []
    @State private var isLoading = true
    @State private var renamingCard: NfcCardItem?
    @State private var newCardName = ""

    var body: some View {
        List {
            if isLoading {
                ProgressView("正在读取已绑定的 NFC 卡片…")
            } else if cards.isEmpty {
                ContentUnavailableView("暂无已绑定的 NFC 卡片", systemImage: "wave.3.right.circle", description: Text("可在车机仪表进入录卡模式后贴卡添加。"))
            } else {
                ForEach(cards) { card in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(card.name).font(.headline)
                            Text("卡号：\(card.cardNo) · \(card.statusText)")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        Button("改名") {
                            newCardName = card.name
                            renamingCard = card
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .navigationTitle("NFC 钥匙卡")
        .task { await reload() }
        .alert("重命名 NFC 卡片", isPresented: Binding(get: { renamingCard != nil }, set: { if !$0 { renamingCard = nil } })) {
            TextField("卡片名称（1~20 字）", text: $newCardName)
            Button("取消", role: .cancel) { renamingCard = nil }
            Button("保存") {
                guard let card = renamingCard,
                      let v = appState.selectedVehicle,
                      let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
                renamingCard = nil
                Task {
                    do {
                        try await ZeehoCloudClient.shared.renameNfcCard(vin: v.vinNo, cardId: card.id, newName: newCardName, token: acc.token, userId: acc.userId)
                        await reload()
                        appState.showToast("NFC 卡片名称已更新")
                    } catch {
                        appState.showToast(error.localizedDescription)
                    }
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
        cards = await ZeehoCloudClient.shared.fetchNfcCards(vin: v.vinNo, token: acc.token, userId: acc.userId)
        isLoading = false
    }
}

/// 车辆共享成员管理页
struct VehicleShareManagementView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var members: [SharedMemberItem] = []
    @State private var isLoading = true
    @State private var showAddAlert = false
    @State private var newPhone = ""
    @State private var newRemark = ""

    var body: some View {
        List {
            Section("当前共享成员") {
                if isLoading {
                    ProgressView("正在读取共享成员…")
                } else if members.isEmpty {
                    Text("当前车辆暂未共享给其他手机号")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                } else {
                    ForEach(members) { m in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(m.nickname).font(.headline)
                                Text("\(m.phone) · \(m.statusText)（\(m.expireText)）")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                removeMember(m)
                            } label: {
                                Label("移除", systemImage: "person.badge.minus")
                            }
                        }
                    }
                }
            }

            Section {
                Button {
                    newPhone = ""
                    newRemark = ""
                    showAddAlert = true
                } label: {
                    Label("授权新手机号共享用车", systemImage: "person.badge.plus")
                }
            }
        }
        .navigationTitle("车辆共享管理")
        .task { await reload() }
        .alert("添加车辆共享成员", isPresented: $showAddAlert) {
            TextField("对方 11 位手机号", text: $newPhone)
                .keyboardType(.numberPad)
            TextField("备注（可选）", text: $newRemark)
            Button("取消", role: .cancel) {}
            Button("确认授权") {
                guard let v = appState.selectedVehicle,
                      let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
                Task {
                    do {
                        try await ZeehoCloudClient.shared.addSharedMember(vin: v.vinNo, sharePhone: newPhone, remarkName: newRemark, token: acc.token, userId: acc.userId)
                        await reload()
                        appState.showToast("已发送共享用车授权")
                    } catch {
                        appState.showToast(error.localizedDescription)
                    }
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
        members = await ZeehoCloudClient.shared.fetchSharedMembers(vin: v.vinNo, token: acc.token, userId: acc.userId)
        isLoading = false
    }

    private func removeMember(_ member: SharedMemberItem) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        Task {
            do {
                try await ZeehoCloudClient.shared.removeSharedMember(vin: v.vinNo, member: member, token: acc.token, userId: acc.userId)
                await reload()
                appState.showToast("已取消共享")
            } catch {
                appState.showToast(error.localizedDescription)
            }
        }
    }
}
