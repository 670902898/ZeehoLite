import SwiftUI

/// 车况总览与 4G 远程控车主页面
struct HomeDashboardView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var liveActivity = ChargeLiveActivityManager.shared
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let vehicle = appState.selectedVehicle {
                        heroCard(vehicle)
                        controlGrid(vehicle)
                        metricsGrid(vehicle)
                        tireAndLocationCard(vehicle)
                        vehicleSettingsEntry
                    } else if appState.isLoadingVehicle {
                        ProgressView("正在同步云端车况…")
                            .padding(.top, 80)
                    } else {
                        emptyVehicleCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .refreshable {
                await appState.refreshVehicleData()
            }
            .navigationTitle(appState.selectedVehicle?.name ?? "我的车辆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if appState.vehicles.count > 1 {
                        Menu {
                            ForEach(appState.vehicles) { v in
                                Button {
                                    appState.selectVehicle(vin: v.vinNo)
                                } label: {
                                    Label("\(v.name) (\(v.vinSuffix))", systemImage: v.vinNo == appState.selectedVehicle?.vinNo ? "checkmark" : "scooter")
                                }
                            }
                        } label: {
                            Label("切车", systemImage: "arrow.triangle.2.circlepath")
                                .font(.subheadline)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await appState.refreshVehicleData() }
                    } label: {
                        if appState.isLoadingVehicle {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
            }
            .navigationDestination(isPresented: $showSettings) {
                VehicleSettingsView()
            }
        }
    }

    private func heroCard(_ v: Vehicle) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(v.modelName)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                    Text("VIN …\(v.vinSuffix)")
                        .font(.caption.monospaced())
                        .foregroundStyle(ZeehoTheme.textSecondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    if v.isCharging {
                        StatusPill(text: "充电中", color: ZeehoTheme.cyan)
                    } else {
                        StatusPill(text: v.isOnline ? "在线" : "离线", color: v.isOnline ? ZeehoTheme.green : ZeehoTheme.textSecondary)
                    }
                    StatusPill(text: v.isLocked ? "已关锁" : "已开机", color: v.isLocked ? ZeehoTheme.textSecondary : ZeehoTheme.amber)
                }
            }

            // 电量与续航大号指标
            HStack(alignment: .lastTextBaseline, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(v.soc)")
                        .font(.system(size: 54, weight: .heavy, design: .rounded))
                        .foregroundStyle(ZeehoTheme.socColor(v.soc))
                        .monospacedDigit()
                    Text("%")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(ZeehoTheme.textSecondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("预估续航 \(v.rangeKm) km")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                    if v.isCharging {
                        let remain = appState.estimatedChargeRemainMinutes
                        Text(remain.map { "充电中 · 预计还需 \($0) 分钟充满" } ?? "正在充电…")
                            .font(.caption)
                            .foregroundStyle(ZeehoTheme.cyan)
                    } else if let seat = v.isSeatClosed {
                        Text(seat ? "坐垫已合拢" : "注意：坐垫未关")
                            .font(.caption)
                            .foregroundStyle(seat ? ZeehoTheme.textSecondary : ZeehoTheme.amber)
                    }
                }
                Spacer()
            }

            // 电量进度条
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.1))
                    Capsule()
                        .fill(LinearGradient(colors: [ZeehoTheme.cyan, ZeehoTheme.socColor(v.soc)], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(8, geo.size.width * CGFloat(max(0, min(100, v.soc))) / 100.0))
                }
            }
            .frame(height: 8)

            // 底部实时活动切换 & 更新时间
            HStack {
                Button {
                    Task { await appState.toggleLiveActivityPin() }
                } label: {
                    Label(liveActivity.isRunning ? "灵动岛运行中" : "固定到灵动岛", systemImage: liveActivity.isRunning ? "bolt.circle.fill" : "pin")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(liveActivity.isRunning ? ZeehoTheme.cyan : ZeehoTheme.textSecondary)
                }
                Spacer()
                if let at = appState.lastUpdatedAt {
                    Text("更新于 \(at.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(ZeehoTheme.textSecondary)
                }
            }
        }
        .dashboardCard()
    }

    private func controlGrid(_ v: Vehicle) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("4G 远程控车")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(ZeehoTheme.textSecondary)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                controlButton(
                    title: v.isLocked ? "远程开机" : "远程关机",
                    icon: v.isLocked ? "lock.open.fill" : "lock.fill",
                    accent: v.isLocked ? ZeehoTheme.green : ZeehoTheme.amber
                ) {
                    await appState.executeControl(v.isLocked ? .unlock : .lock, label: v.isLocked ? "远程开机" : "远程关机")
                }

                controlButton(title: "开坐垫", icon: "chevron.up.square.fill", accent: ZeehoTheme.cyan) {
                    await appState.executeControl(.openSeat, label: "开坐垫")
                }

                controlButton(title: "闪灯寻车", icon: "lightbulb.max.fill", accent: ZeehoTheme.amber) {
                    await appState.executeControl(.findFlash, label: "闪灯寻车")
                }

                controlButton(title: "鸣笛寻车", icon: "speaker.wave.3.fill", accent: ZeehoTheme.red) {
                    await appState.executeControl(.findHorn, label: "鸣笛寻车")
                }

                controlButton(title: "强制开锁", icon: "power", accent: ZeehoTheme.green) {
                    await appState.executeControl(.unlock, label: "强制开锁")
                }

                controlButton(title: "强制关锁", icon: "poweroff", accent: ZeehoTheme.textSecondary) {
                    await appState.executeControl(.lock, label: "强制关锁")
                }
            }
        }
        .dashboardCard()
    }

    private func controlButton(title: String, icon: String, accent: Color, action: @escaping () async -> Void) -> some View {
        let isBusy = appState.busyControlLabel == title
        return Button {
            Task { await action() }
        } label: {
            VStack(spacing: 8) {
                if isBusy {
                    ProgressView().tint(accent).frame(height: 22)
                } else {
                    Image(systemName: icon)
                        .font(.title3)
                        .foregroundStyle(accent)
                        .frame(height: 22)
                }
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(ZeehoTheme.cardElevated)
            )
        }
        .disabled(appState.busyControlLabel != nil)
    }

    private func metricsGrid(_ v: Vehicle) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            MetricTile(
                title: "电池电压",
                value: v.voltage.map { String(format: "%.1f", $0) } ?? "--",
                unit: "V",
                accent: ZeehoTheme.cyan
            )
            MetricTile(
                title: "实时功率 / 电流",
                value: v.powerW.map { String(format: "%.0f", abs($0)) } ?? "--",
                unit: v.current.map { String(format: "W (%.1fA)", $0) } ?? "W",
                accent: v.isCharging ? ZeehoTheme.green : .white
            )
            MetricTile(
                title: "总行驶里程",
                value: String(format: "%.1f", v.totalMileageKm),
                unit: "km"
            )
            MetricTile(
                title: "电池温度",
                value: v.batteryTempC.map { String(format: "%.0f", $0) } ?? "--",
                unit: "℃"
            )
        }
    }

    private func tireAndLocationCard(_ v: Vehicle) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let tire = appState.tireStatus, tire.hasAnyValue {
                HStack(spacing: 12) {
                    MetricTile(
                        title: "前轮胎压",
                        value: tire.frontBar.map { String(format: "%.2f", $0) } ?? "--",
                        unit: tire.frontTempC.map { String(format: "Bar · %.0f℃", $0) } ?? "Bar",
                        accent: ZeehoTheme.cyan
                    )
                    MetricTile(
                        title: "后轮胎压",
                        value: tire.rearBar.map { String(format: "%.2f", $0) } ?? "--",
                        unit: tire.rearTempC.map { String(format: "Bar · %.0f℃", $0) } ?? "Bar",
                        accent: ZeehoTheme.cyan
                    )
                }
            }
            if let addr = v.address, !addr.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "mappin.and.ellipse")
                        .foregroundStyle(ZeehoTheme.cyan)
                    Text(addr)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Spacer()
                }
            }
        }
        .dashboardCard()
    }

    private var vehicleSettingsEntry: some View {
        Button {
            showSettings = true
        } label: {
            HStack {
                Label("车辆云端参数设置", systemImage: "slider.horizontal.3")
                    .font(.headline)
                    .foregroundStyle(.white)
                Spacer()
                Text("动能回收 / eTCS / 感应 / 防盗")
                    .font(.caption)
                    .foregroundStyle(ZeehoTheme.textSecondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(ZeehoTheme.textSecondary)
            }
            .dashboardCard()
        }
    }

    private var emptyVehicleCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "scooter")
                .font(.system(size: 42))
                .foregroundStyle(ZeehoTheme.textSecondary)
            Text(appState.errorMessage ?? "当前账号下未读取到已绑定车辆")
                .font(.subheadline)
                .foregroundStyle(ZeehoTheme.textSecondary)
                .multilineTextAlignment(.center)
            Button("重新拉取") {
                Task { await appState.refreshVehicleData() }
            }
            .buttonStyle(.borderedProminent)
            .tint(ZeehoTheme.cyan)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .dashboardCard()
    }
}
