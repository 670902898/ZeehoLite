import SwiftUI
import UIKit

/// 1:1 复刻 Z-Link 0.8.24 纯黑极简 Tesla 风格 AE3 Pro 主页
struct HomeDashboardView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var ble = BLEVehicleManager.shared
    @ObservedObject private var bms = AntBMSManager.shared
    @ObservedObject private var cast = CastSessionManager.shared
    @ObservedObject private var liveActivity = ChargeLiveActivityManager.shared

    @State private var showCast = false
    @State private var showBLEKey = false
    @State private var showNavi = false
    @State private var showSignIn = false
    @State private var showBatterySheet = false

    private static let timeFmt: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    if let vehicle = appState.selectedVehicle {
                        headerSection(vehicle)
                        vehicleHeroStage(vehicle)
                        fiveIconActionBar(vehicle)
                        Divider().opacity(0.25).padding(.vertical, 10)
                        teslaStyleList(vehicle)
                    } else if appState.isLoadingVehicle {
                        ProgressView("正在同步 AE3 Pro 车况…")
                            .padding(.top, 100)
                    } else {
                        emptyVehicleView
                    }
                }
                .padding(.bottom, 28)
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .refreshable {
                await appState.refreshVehicleData()
                await appState.refreshPoints()
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $showCast) {
                CastHubView()
            }
            .navigationDestination(isPresented: $showBLEKey) {
                BLEAndBMSView()
            }
            .navigationDestination(isPresented: $showNavi) {
                AmapNavigationView()
            }
            .navigationDestination(isPresented: $showSignIn) {
                CheckInPointsView()
            }
            .sheet(isPresented: $showBatterySheet) {
                if let v = appState.selectedVehicle {
                    BatteryDetailSheet(vehicle: v)
                }
            }
        }
    }

    // MARK: - 1. 顶部标题与电量行（1:1 Z-Link 0.8.24）

    private func headerSection(_ v: Vehicle) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                if appState.vehicles.count > 1 {
                    Menu {
                        ForEach(appState.vehicles) { item in
                            Button {
                                appState.selectVehicle(vin: item.vinNo)
                            } label: {
                                Label(item.name, systemImage: item.vinNo == v.vinNo ? "checkmark" : "scooter")
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(v.name)
                                .font(.system(size: 32, weight: .bold))
                                .foregroundStyle(.primary)
                            Image(systemName: "chevron.down")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(v.name)
                        .font(.system(size: 32, weight: .bold))
                        .foregroundStyle(.primary)
                }

                Spacer()

                HStack(spacing: 18) {
                    Button {
                        showBLEKey = true
                    } label: {
                        Image(systemName: "key.fill")
                            .font(.title3)
                            .foregroundStyle(ble.isAuthenticated ? ZeehoTheme.green : .secondary)
                    }

                    Button {
                        Task { await appState.refreshVehicleData() }
                    } label: {
                        if appState.isLoadingVehicle {
                            ProgressView().scaleEffect(0.85)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.title3)
                                .foregroundStyle(.primary)
                        }
                    }

                    Button {
                        Task { await appState.toggleLiveActivityPin() }
                    } label: {
                        Image(systemName: liveActivity.isRunning ? "bolt.circle.fill" : "pin")
                            .font(.title3)
                            .foregroundStyle(liveActivity.isRunning ? ZeehoTheme.blue : .secondary)
                    }
                }
            }

            if let at = appState.lastUpdatedAt {
                Text("更新于 \(Self.timeFmt.string(from: at))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Image(systemName: v.isCharging ? "battery.100.bolt" : batteryIcon(for: v.soc))
                    .foregroundStyle(v.isCharging ? ZeehoTheme.cyan : .primary)
                Text("\(v.soc)%")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                Text("·")
                    .foregroundStyle(.secondary)
                Text("续航 \(v.rangeKm) km")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Spacer()

                HStack(spacing: 6) {
                    Circle()
                        .fill(v.isLocked ? ZeehoTheme.green : ZeehoTheme.amber)
                        .frame(width: 7, height: 7)
                    Text(v.isCharging ? "充电中" : (v.isLocked ? "已上锁" : "已开锁"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 18)
        .padding(.top, 12)
    }

    // MARK: - 2. 中央 AE3 Pro 车图舞台（含左下 4G 信号与右下座桶态）

    private func vehicleHeroStage(_ v: Vehicle) -> some View {
        ZStack {
            // 深蓝径向聚光氛围
            RadialGradient(
                colors: [ZeehoTheme.blue.opacity(0.24), ZeehoTheme.bg.opacity(0)],
                center: .center,
                startRadius: 10,
                endRadius: 155
            )
            .frame(height: 210)

            if let imgData = appState.customVehicleImageData, let uiImg = UIImage(data: imgData) {
                Image(uiImage: uiImg)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 190)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 24)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "scooter")
                        .font(.system(size: 86, weight: .light))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.primary, ZeehoTheme.cyan.opacity(0.85)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text("AE3 Pro · 可在「设置 → 车辆图片」导入爱车实拍图")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            // 左下角 4G 信号 + 右下角座桶状态
            VStack {
                Spacer()
                HStack {
                    HStack(spacing: 4) {
                        Text("4G")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Image(systemName: "cellularbars")
                            .font(.subheadline)
                            .foregroundStyle(v.isOnline ? Color.primary : Color.secondary.opacity(0.4))
                    }
                    Spacer()
                    if let seatClosed = v.isSeatClosed {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(seatClosed ? ZeehoTheme.green : ZeehoTheme.amber)
                                .frame(width: 7, height: 7)
                            Text(seatClosed ? "座桶已关" : "座桶未关")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 6)
            }
            .frame(height: 210)
        }
    }

    // MARK: - 3. 1:1 复刻 Z-Link 0.8.24 五键横排快捷控车栏（寻车 / 鸣笛 / 座桶 / 导航 / 开锁）

    private func fiveIconActionBar(_ v: Vehicle) -> some View {
        HStack(spacing: 0) {
            fiveBarButton(title: "寻车", icon: "lightbulb.max.fill", tint: .primary) {
                await appState.executeControl(.findFlash, label: "寻车")
            }
            fiveBarButton(title: "鸣笛", icon: "megaphone.fill", tint: .primary) {
                await appState.executeControl(.findHorn, label: "鸣笛")
            }
            fiveBarButton(title: "座桶", icon: "archivebox.fill", tint: .primary) {
                await appState.executeControl(.openSeat, label: "座桶")
            }
            Button {
                showNavi = true
            } label: {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(.primary)
                        .frame(height: 28)
                    Text("导航")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            fiveBarButton(
                title: v.isLocked ? "开锁" : "上锁",
                icon: v.isLocked ? "lock.fill" : "lock.open.fill",
                tint: ZeehoTheme.blue
            ) {
                await appState.executeControl(v.isLocked ? .unlock : .lock, label: v.isLocked ? "开锁" : "上锁")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 12)
    }

    private func fiveBarButton(title: String, icon: String, tint: Color, action: @escaping () async -> Void) -> some View {
        let isBusy = appState.busyControlLabel == title
        return Button {
            Task { await action() }
        } label: {
            VStack(spacing: 8) {
                if isBusy {
                    ProgressView().frame(height: 28)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 24))
                        .foregroundStyle(tint)
                        .frame(height: 28)
                }
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        .disabled(appState.busyControlLabel != nil)
    }

    // MARK: - 4. Tesla / Z-Link 极简垂直功能清单

    private func teslaStyleList(_ v: Vehicle) -> some View {
        let signIn = appState.pointsDashboard.signIn
        let totalKm = appState.corrected(v.totalMileageKm)
        let rawMonthKm = max(appState.rideSummary.monthMileageKm, appState.rideTracks.reduce(0) { $0 + $1.mileageKm })
        let monthKm = appState.corrected(rawMonthKm)
        let tireText: String = {
            if let t = appState.tireStatus, t.hasAnyValue {
                let f = t.frontBar.map { String(format: "%.1f", $0) } ?? "-"
                let r = t.rearBar.map { String(format: "%.1f", $0) } ?? "-"
                return "前 \(f) / 后 \(r) Bar"
            }
            return "无胎压传感器"
        }()

        return VStack(spacing: 0) {
            // 投屏（点击进入 Z-Link 同款独立投屏页）
            Button { showCast = true } label: {
                listRow(
                    icon: "airplayvideo",
                    title: "投屏",
                    subtitle: "\(cast.selectedSource.rawValue) · 1024×600",
                    trailing: cast.homeStatusText,
                    trailingColor: cast.isCastingLive ? ZeehoTheme.green : (cast.probeState.isReady ? ZeehoTheme.blue : .secondary)
                )
            }

            // 蓝牙钥匙（AE3 Pro 双蓝牙）
            Button { showBLEKey = true } label: {
                listRow(
                    icon: "key.radiowaves.forward",
                    title: "蓝牙钥匙",
                    subtitle: ble.connectedDevice?.name ?? "ZEEHOK1 / ZEEHOK2 双蓝牙认证",
                    trailing: ble.isAuthenticated ? "已就绪" : "未连接",
                    trailingColor: ble.isAuthenticated ? ZeehoTheme.green : .secondary
                )
            }

            // 每日签到与积分
            Button { showSignIn = true } label: {
                listRow(
                    icon: "calendar.badge.checkmark",
                    title: "每日签到",
                    subtitle: "连签 \(signIn.continueDays) 天 · 可用 \(appState.pointsDashboard.totalPoints) 积分",
                    trailing: signIn.signedToday ? "今日已签" : "去签到",
                    trailingColor: signIn.signedToday ? ZeehoTheme.green : ZeehoTheme.amber
                )
            }

            // 电池
            Button { showBatterySheet = true } label: {
                listRow(
                    icon: "bolt.fill",
                    title: "电池",
                    subtitle: v.isCharging
                        ? (appState.estimatedChargeRemainMinutes.map { "充电中 · 约 \($0) 分钟充满" } ?? "充电中")
                        : (bms.reading.map { String(format: "ANT 20S 压差 %dmV", $0.cellDeltaMv ?? 0) } ?? "点击查看电池与充电详情"),
                    trailing: v.voltage.map { String(format: "%.1f V", $0) } ?? (bms.reading.map { String(format: "%.1f V", $0.voltageV) } ?? "-- V")
                )
            }

            // 轮胎
            listRow(
                icon: "circle.dashed",
                title: "轮胎",
                subtitle: appState.tireCorrectionEnabled ? "已开启 \(appState.rearTireSpec.rawValue) 修正" : nil,
                trailing: tireText,
                showChevron: false
            )

            // 行程汇总
            listRow(
                icon: "road.lanes",
                title: "行程",
                subtitle: nil,
                trailing: String(format: "%.1f km · 本月 %.0f km", totalKm, monthKm),
                showChevron: false
            )

            // 位置
            listRow(
                icon: "location.fill",
                title: "位置",
                subtitle: v.address ?? "等待车辆上报定位",
                trailing: nil,
                showChevron: false
            )

            // 电池温度
            listRow(
                icon: "thermometer.medium",
                title: "电池温度",
                subtitle: nil,
                trailing: v.batteryTempC.map { String(format: "%.0f ℃", $0) } ?? (bms.reading?.maxTempC.map { String(format: "%.0f ℃", $0) } ?? "-- ℃"),
                showChevron: false
            )
        }
    }

    private func listRow(
        icon: String,
        title: String,
        subtitle: String?,
        trailing: String?,
        trailingColor: Color = .secondary,
        showChevron: Bool = true
    ) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 19))
                .foregroundStyle(.secondary)
                .frame(width: 26)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if let trailing {
                Text(trailing)
                    .font(.subheadline)
                    .foregroundStyle(trailingColor)
                    .lineLimit(1)
            }

            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
    }

    private func batteryIcon(for soc: Int) -> String {
        switch soc {
        case 85...100: return "battery.100"
        case 60..<85: return "battery.75"
        case 35..<60: return "battery.50"
        case 15..<35: return "battery.25"
        default: return "battery.0"
        }
    }

    private var emptyVehicleView: some View {
        VStack(spacing: 14) {
            Image(systemName: "scooter")
                .font(.system(size: 46))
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
        .padding(.top, 90)
        .padding(.horizontal, 24)
    }
}

/// 电池详情弹窗（点击主页「电池」行打开）
private struct BatteryDetailSheet: View {
    let vehicle: Vehicle
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var bms = AntBMSManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        MetricTile(title: "当前电量", value: "\(vehicle.soc)", unit: "%", accent: ZeehoTheme.socColor(vehicle.soc))
                        MetricTile(title: "预估续航", value: "\(vehicle.rangeKm)", unit: "km", accent: ZeehoTheme.blue)
                        MetricTile(title: "云端电压", value: vehicle.voltage.map { String(format: "%.1f", $0) } ?? "--", unit: "V")
                        MetricTile(title: "实时功率", value: vehicle.powerW.map { String(format: "%.0f", abs($0)) } ?? "--", unit: "W")
                        MetricTile(title: "电池温度", value: vehicle.batteryTempC.map { String(format: "%.0f", $0) } ?? "--", unit: "℃")
                        MetricTile(title: "预计充满", value: appState.estimatedChargeRemainMinutes.map { "\($0)" } ?? "--", unit: "分钟")
                    }
                    .dashboardCard()

                    if let r = bms.reading {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("ANT 保护板实测（\(r.cellCount) 串）")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                                MetricTile(title: "总压", value: String(format: "%.2f", r.voltageV), unit: "V", accent: ZeehoTheme.cyan)
                                MetricTile(title: "电流", value: String(format: "%.1f", r.currentA), unit: "A")
                                MetricTile(title: "压差", value: r.cellDeltaMv.map { "\($0)" } ?? "--", unit: "mV", accent: (r.cellDeltaMv ?? 0) > 50 ? ZeehoTheme.amber : ZeehoTheme.green)
                            }
                        }
                        .dashboardCard()
                    }
                }
                .padding(16)
            }
            .background(ZeehoTheme.bg.ignoresSafeArea())
            .navigationTitle("电池详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("完成") { dismiss() } }
            }
        }
    }
}
