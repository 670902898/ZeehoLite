import SwiftUI

/// Z-Link 风格 AE3 Pro 专属车辆主页
struct HomeDashboardView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var ble = BLEVehicleManager.shared
    @ObservedObject private var liveActivity = ChargeLiveActivityManager.shared
    @ObservedObject private var navi = AmapNavigationManager.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if let vehicle = appState.selectedVehicle {
                        heroCard(vehicle)
                        remoteControlBar(vehicle)
                        quickFeatureCards(vehicle)
                        metricsGrid(vehicle)
                        tireAndLocationCard(vehicle)
                    } else if appState.isLoadingVehicle {
                        ProgressView("正在同步 AE3 Pro 车况…")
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
                await appState.refreshPoints()
            }
            .navigationTitle(appState.selectedVehicle?.name ?? "AE3 Pro")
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
                            Image(systemName: "arrow.triangle.2.circlepath")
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
        }
    }

    private func heroCard(_ v: Vehicle) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(v.modelName)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.primary)
                    Text("VIN …\(v.vinSuffix)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    if v.isCharging {
                        StatusPill(text: "充电中", color: ZeehoTheme.blue)
                    } else {
                        StatusPill(text: v.isOnline ? "在线" : "离线", color: v.isOnline ? ZeehoTheme.green : .secondary)
                    }
                    StatusPill(text: v.isLocked ? "已关锁" : "已开机", color: v.isLocked ? .secondary : ZeehoTheme.amber)
                }
            }

            HStack(alignment: .lastTextBaseline, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(v.soc)")
                        .font(.system(size: 52, weight: .bold, design: .rounded))
                        .foregroundStyle(ZeehoTheme.socColor(v.soc))
                        .monospacedDigit()
                    Text("%")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("预估续航 \(v.rangeKm) km")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.primary)
                    if v.isCharging {
                        let remain = appState.estimatedChargeRemainMinutes
                        Text(remain.map { "充电中 · 约 \($0) 分钟充满" } ?? "正在充电…")
                            .font(.caption)
                            .foregroundStyle(ZeehoTheme.blue)
                    } else if let seat = v.isSeatClosed {
                        Text(seat ? "坐垫已合拢" : "坐垫未关")
                            .font(.caption)
                            .foregroundStyle(seat ? .secondary : ZeehoTheme.amber)
                    }
                }
                Spacer()
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.16))
                    Capsule()
                        .fill(ZeehoTheme.socColor(v.soc))
                        .frame(width: max(8, geo.size.width * CGFloat(max(0, min(100, v.soc))) / 100.0))
                }
            }
            .frame(height: 7)

            HStack {
                Button {
                    Task { await appState.toggleLiveActivityPin() }
                } label: {
                    Label(liveActivity.isRunning ? "灵动岛运行中" : "固定到灵动岛", systemImage: liveActivity.isRunning ? "bolt.circle.fill" : "pin")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(liveActivity.isRunning ? ZeehoTheme.blue : .secondary)
                }
                Spacer()
                if let at = appState.lastUpdatedAt {
                    Text("更新于 \(at.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .dashboardCard()
    }

    private func remoteControlBar(_ v: Vehicle) -> some View {
        HStack(spacing: 10) {
            actionPill(
                title: v.isLocked ? "开机" : "关机",
                icon: v.isLocked ? "lock.open.fill" : "lock.fill",
                tint: v.isLocked ? ZeehoTheme.blue : ZeehoTheme.amber
            ) {
                await appState.executeControl(v.isLocked ? .unlock : .lock, label: v.isLocked ? "开机" : "关机")
            }

            actionPill(title: "开坐垫", icon: "chevron.up.square.fill", tint: ZeehoTheme.blue) {
                await appState.executeControl(.openSeat, label: "开坐垫")
            }

            actionPill(title: "闪灯", icon: "lightbulb.max.fill", tint: ZeehoTheme.amber) {
                await appState.executeControl(.findFlash, label: "闪灯")
            }

            actionPill(title: "鸣笛", icon: "speaker.wave.3.fill", tint: ZeehoTheme.red) {
                await appState.executeControl(.findHorn, label: "鸣笛")
            }
        }
    }

    private func actionPill(title: String, icon: String, tint: Color, action: @escaping () async -> Void) -> some View {
        let isBusy = appState.busyControlLabel == title
        return Button {
            Task { await action() }
        } label: {
            VStack(spacing: 6) {
                if isBusy {
                    ProgressView().frame(height: 20)
                } else {
                    Image(systemName: icon)
                        .font(.title3)
                        .foregroundStyle(tint)
                        .frame(height: 20)
                }
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(ZeehoTheme.card)
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(ZeehoTheme.border, lineWidth: 0.6))
            )
        }
        .disabled(appState.busyControlLabel != nil)
    }

    /// Z-Link 风格分组功能入口：蓝牙钥匙 / 高德电动车导航 / 每日签到与积分
    private func quickFeatureCards(_ v: Vehicle) -> some View {
        let signIn = appState.pointsDashboard.signIn
        return VStack(spacing: 0) {
            NavigationLink {
                BLEAndBMSView()
            } label: {
                featureRow(
                    icon: "key.radiowaves.forward.fill",
                    iconColor: ZeehoTheme.blue,
                    title: "蓝牙钥匙（AE3 Pro 双蓝牙）",
                    subtitle: ble.isAuthenticated
                        ? "已连接 \(ble.connectedDevice?.name ?? "车机") · 认证通过"
                        : "支持 ZEEHOK1 / ZEEHOK2 切换与 5 步绑定",
                    badgeText: ble.isAuthenticated ? "已就绪" : nil,
                    badgeColor: ZeehoTheme.green
                )
            }

            Divider().padding(.leading, 52)

            NavigationLink {
                AmapNavigationView()
            } label: {
                featureRow(
                    icon: "location.north.line.fill",
                    iconColor: ZeehoTheme.green,
                    title: "高德自绘导航（电动车）",
                    subtitle: navi.isNavigating
                        ? "正在前往 \(navi.activePlan?.destinationName ?? "")"
                        : (navi.hasKey ? "高德 Key 已配置，支持语音与 6.2 寸仪表宽屏模式" : "使用你的高德 Web 服务 Key 规划电动车路线"),
                    badgeText: navi.isNavigating ? "导航中" : nil,
                    badgeColor: ZeehoTheme.blue
                )
            }

            Divider().padding(.leading, 52)

            NavigationLink {
                CheckInPointsView()
            } label: {
                featureRow(
                    icon: "calendar.badge.checkmark",
                    iconColor: ZeehoTheme.amber,
                    title: "每日签到与积分",
                    subtitle: "可用 \(appState.pointsDashboard.totalPoints) 积分 · 连续签到 \(signIn.continueDays) 天",
                    badgeText: signIn.signedToday ? "今日已签" : "待签到",
                    badgeColor: signIn.signedToday ? ZeehoTheme.green : ZeehoTheme.amber
                )
            }
        }
        .dashboardCard(padding: 4)
    }

    private func featureRow(icon: String, iconColor: Color, title: String, subtitle: String, badgeText: String?, badgeColor: Color) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(iconColor.opacity(0.14))
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(iconColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if let badgeText {
                StatusPill(text: badgeText, color: badgeColor)
            }
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    private func metricsGrid(_ v: Vehicle) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            MetricTile(
                title: "电池电压",
                value: v.voltage.map { String(format: "%.1f", $0) } ?? "--",
                unit: "V",
                accent: ZeehoTheme.blue
            )
            MetricTile(
                title: "实时功率",
                value: v.powerW.map { String(format: "%.0f", abs($0)) } ?? "--",
                unit: v.current.map { String(format: "W · %.1fA", $0) } ?? "W",
                accent: v.isCharging ? ZeehoTheme.green : .primary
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
        VStack(alignment: .leading, spacing: 10) {
            if let tire = appState.tireStatus, tire.hasAnyValue {
                HStack(spacing: 10) {
                    MetricTile(
                        title: "前轮胎压",
                        value: tire.frontBar.map { String(format: "%.2f", $0) } ?? "--",
                        unit: tire.frontTempC.map { String(format: "Bar · %.0f℃", $0) } ?? "Bar",
                        accent: ZeehoTheme.blue
                    )
                    MetricTile(
                        title: "后轮胎压",
                        value: tire.rearBar.map { String(format: "%.2f", $0) } ?? "--",
                        unit: tire.rearTempC.map { String(format: "Bar · %.0f℃", $0) } ?? "Bar",
                        accent: ZeehoTheme.blue
                    )
                }
            }
            if let addr = v.address, !addr.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "mappin.and.ellipse")
                        .foregroundStyle(ZeehoTheme.blue)
                    Text(addr)
                        .font(.footnote)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer()
                }
            }
        }
        .dashboardCard()
    }

    private var emptyVehicleCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "scooter")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(appState.errorMessage ?? "当前账号下未读取到已绑定车辆")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("重新拉取") {
                Task { await appState.refreshVehicleData() }
            }
            .buttonStyle(.borderedProminent)
            .tint(ZeehoTheme.blue)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .dashboardCard()
    }
}
