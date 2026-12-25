import SwiftUI

/// 车辆云端参数配置页（读取 vehicleSetInfo 并下发 propertyOne/one）
struct VehicleSettingsView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        List {
            ForEach(VehicleSettingGroup.catalog) { group in
                Section(group.title) {
                    ForEach(group.items) { item in
                        settingRow(item)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(ZeehoTheme.bg.ignoresSafeArea())
        .navigationTitle("车辆参数设置")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await appState.loadVehicleSettings() }
                } label: {
                    if appState.isLoadingSettings {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .task {
            await appState.loadVehicleSettings()
        }
    }

    @ViewBuilder
    private func settingRow(_ item: VehicleSettingItem) -> some View {
        let current = appState.settingValue(for: item)
        let isBusy = appState.busySettingKey == item.key

        switch item.kind {
        case .toggle:
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.body.weight(.medium))
                    if let sub = item.subtitle {
                        Text(sub).font(.caption).foregroundStyle(ZeehoTheme.textSecondary)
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
                    .tint(ZeehoTheme.cyan)
                }
            }
            .listRowBackground(ZeehoTheme.card)

        case .select(let options):
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.body.weight(.medium))
                    if let sub = item.subtitle {
                        Text(sub).font(.caption).foregroundStyle(ZeehoTheme.textSecondary)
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
                                .foregroundStyle(ZeehoTheme.cyan)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(ZeehoTheme.textSecondary)
                        }
                    }
                }
            }
            .listRowBackground(ZeehoTheme.card)
        }
    }
}
