import SwiftUI

/// Tab 2：AE3 Pro 车辆参数页（涵盖动能回收、eTCS、坡道辅助、座垫/边撑感应、感应距离、M1/M2 自定义驾驶模式、NFC 卡片、车辆共享与后轮胎径修正）
struct ParametersTabView: View {
    @EnvironmentObject private var appState: NativeAppState
    @Binding var path: [NativeRoute]

    @State private var searchText = ""
    @State private var pendingValues: [String: String] = [:]

    var body: some View {
        ScrollView {
            RootScrollCollapseTracker()

            VStack(spacing: 16) {
                // 搜索框
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Color.secondary)
                    TextField("搜索 AE3 Pro 参数项…", text: $searchText)
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                if searchText.isEmpty {
                    advancedFeatureGrid
                }

                ForEach(filteredGroups) { group in
                    VStack(alignment: .leading, spacing: 10) {
                        Text(group.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .padding(.horizontal, 4)

                        VStack(spacing: 0) {
                            ForEach(Array(group.items.enumerated()), id: \.element.id) { idx, item in
                                settingRow(item)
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
            .padding(.bottom, 112)
        }
        .coordinateSpace(name: "rootTabScroll")
        .background(Color(.systemGroupedBackground))
        .navigationTitle("车辆参数")
        .onAppear {
            if appState.vehicleSettingsMap.isEmpty {
                Task { await appState.reloadVehicleSettings() }
            }
        }
        .refreshable {
            await appState.reloadVehicleSettings()
        }
    }

    private var filteredGroups: [VehicleSettingGroup] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return VehicleSettingGroup.catalog }
        return VehicleSettingGroup.catalog.compactMap { grp in
            let matches = grp.items.filter {
                $0.title.lowercased().contains(q) || $0.subtitle.lowercased().contains(q)
            }
            return matches.isEmpty ? nil : VehicleSettingGroup(title: grp.title, items: matches)
        }
    }

    private var advancedFeatureGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            navCard(title: "自定义模式 M1/M2", subtitle: "极速·油门·回充·扭矩", icon: "dial.high.fill", tint: .orange) {
                path.append(.customModes)
            }
            navCard(title: "NFC 钥匙卡", subtitle: "查看与重命名卡片", icon: "wave.3.right.circle.fill", tint: .blue) {
                path.append(.nfcCards)
            }
            navCard(title: "车辆共享成员", subtitle: "授权家人朋友用车", icon: "person.2.circle.fill", tint: .green) {
                path.append(.vehicleShare)
            }
            navCard(title: "电池参数校准", subtitle: "Z-Link 续航与充电", icon: "bolt.batteryblock.fill", tint: .purple) {
                path.append(.batteryParameters)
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
    private func settingRow(_ item: VehicleSettingItem) -> some View {
        let curVal = readValue(for: item)
        HStack(spacing: 12) {
            Image(systemName: item.icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.body)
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
                        Text(options.first(where: { $0.value == curVal })?.label ?? (curVal.isEmpty ? "默认" : curVal))
                            .font(.subheadline)
                            .foregroundStyle(Color.accentColor)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.10), in: Capsule())
                }
            }
        }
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
        for k in item.readKeys {
            if k.contains(".") {
                let parts = k.split(separator: ".").map(String.init)
                if parts.count == 2,
                   let sub = appState.vehicleSettingsMap[parts[0]] as? [String: Any],
                   let v = JSONValue.string(sub[parts[1]]) {
                    return v
                }
            } else if let v = JSONValue.string(appState.vehicleSettingsMap[k]) {
                if v == "true" { return "1" }
                if v == "false" { return "0" }
                return v
            }
        }
        return ""
    }

    private func writeSetting(item: VehicleSettingItem, newValue: String) {
        guard let vehicle = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? appState.activeAccount else { return }
        let prev = pendingValues[item.key]
        pendingValues[item.key] = newValue
        Task {
            do {
                try await ZeehoCloudClient.shared.updateVehicleSetting(
                    vin: vehicle.vinNo, item: item, value: newValue, token: acc.token, userId: acc.userId
                )
                await appState.reloadVehicleSettings()
                pendingValues.removeValue(forKey: item.key)
                appState.showToast("\(item.title) 已更新")
            } catch {
                if let prev { pendingValues[item.key] = prev } else { pendingValues.removeValue(forKey: item.key) }
                appState.showToast(error.localizedDescription)
            }
        }
    }
}

/// 自定义驾驶模式（M1 / M2）编辑页
struct CustomDrivingModesView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var modes: [CustomDrivingModeProfile] = [.defaultM1, .defaultM2]
    @State private var isSaving = false

    var body: some View {
        List {
            ForEach($modes) { $mode in
                Section(mode.name) {
                    Toggle("启用该自定义模式", isOn: $mode.enabled)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("最高限速")
                            Spacer()
                            Text("\(mode.maxSpeedKph) km/h").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(mode.maxSpeedKph) },
                                set: { mode.maxSpeedKph = Int($0.rounded()) }
                            ),
                            in: 25...110,
                            step: 1
                        )
                    }

                    Picker("油门响应灵敏度", selection: $mode.throttleResponse) {
                        Text("柔和").tag(1)
                        Text("标准").tag(2)
                        Text("狂暴运动").tag(3)
                    }

                    Picker("松把动能回收", selection: $mode.energyRecovery) {
                        Text("关闭").tag(0)
                        Text("标准").tag(1)
                        Text("增强").tag(2)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("峰值扭矩输出比例")
                            Spacer()
                            Text("\(mode.torquePercent)%").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                        }
                        Slider(
                            value: Binding(
                                get: { Double(mode.torquePercent) },
                                set: { mode.torquePercent = Int($0.rounded()) }
                            ),
                            in: 40...100,
                            step: 5
                        )
                    }

                    Button {
                        saveMode(mode)
                    } label: {
                        Text("保存并下发 \(mode.name)")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(isSaving)
                }
            }
        }
        .navigationTitle("自定义驾驶模式")
        .onAppear {
            modes = appState.customModes.isEmpty ? [.defaultM1, .defaultM2] : appState.customModes
        }
    }

    private func saveMode(_ profile: CustomDrivingModeProfile) {
        guard let v = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
        isSaving = true
        Task {
            do {
                try await ZeehoCloudClient.shared.saveCustomDrivingMode(vin: v.vinNo, profile: profile, token: acc.token, userId: acc.userId)
                await appState.reloadVehicleSettings()
                appState.showToast("\(profile.name) 已下发至车机")
            } catch {
                appState.showToast(error.localizedDescription)
            }
            isSaving = false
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
            TextField("卡片名称", text: $newCardName)
            Button("取消", role: .cancel) { renamingCard = nil }
            Button("保存") {
                guard let card = renamingCard,
                      let v = appState.selectedVehicle,
                      let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
                renamingCard = nil
                Task {
                    try? await ZeehoCloudClient.shared.renameNfcCard(vin: v.vinNo, cardId: card.id, newName: newCardName, token: acc.token, userId: acc.userId)
                    await reload()
                    appState.showToast("NFC 卡片名称已更新")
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
            TextField("备注昵称（如：家人）", text: $newRemark)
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
