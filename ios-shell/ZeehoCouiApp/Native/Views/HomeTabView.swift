import CoreLocation
import MapKit
import SwiftUI

/// Tab 0：车辆主页（3D/2D 展台、BMS/软件估算续航、4G 远控、投屏导航 + 蓝牙仪表快捷栏、仅已安装地图导航寻车）
struct HomeTabView: View {
    @EnvironmentObject private var appState: NativeAppState
    @Binding var path: [NativeRoute]
    var isTabActive: Bool = true

    @State private var pendingControlAction: ZeehoCloudClient.RemoteControlAction?
    @State private var installedMapApps: [InstalledMapNavigator.MapAppOption] = []
    @State private var cachedWallpaperImage: UIImage?
    @State private var cachedWallpaperName: String = ""
    @State private var mapFocusTarget: MapFocusTarget = .vehicle
    @State private var mapCameraPosition: MapCameraPosition = .automatic
    @StateObject private var userLoc = SingleShotLocationHelper()

    enum MapFocusTarget: String, CaseIterable, Identifiable {
        case vehicle = "车辆位置"
        case me = "我的位置"
        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                topHeaderBar

                if let err = appState.errorBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(Color.primary)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if let vehicle = appState.selectedVehicle {
                    heroVehicleCard(vehicle)

                    HomeLiveChargingBannerView(vehicle: vehicle, path: $path)

                    HomeExternalBmsCardView(path: $path)

                    if let tire = appState.tireStatus, tire.hasAnyValue {
                        tirePressureStrip(tire)
                    }

                    remoteControlGrid(vehicle)

                    homeDuoSummaryRow(vehicle)

                    quickInterconnectRow

                    parkingMapCard(vehicle)
                } else {
                    ContentUnavailableView(
                        appState.isRefreshing ? "正在同步车辆…" : "当前账号暂无绑定车辆",
                        systemImage: "scooter",
                        description: Text("可下拉刷新，或前往车库通过车架号绑定您的极核车辆。")
                    )
                    .padding(.vertical, 48)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(homeBackgroundLayer)
        .appleScrollEdgeHaptics()
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            if installedMapApps.isEmpty {
                installedMapApps = InstalledMapNavigator.installedApps()
            }
            reloadHomeWallpaperIfNeeded()
        }
        .onChange(of: appState.homeWallpaperFilename) { _, _ in
            reloadHomeWallpaperIfNeeded()
        }
        .refreshable {
            AppleHaptics.light()
            // 使用独立 Task 执行刷新，避免下拉松手触发 SwiftUI 取消导致 CancellationError
            await Task { await appState.refreshAll(silent: false) }.value
        }
    }

    // MARK: - 顶部车辆切换与快捷图标栏

    private var topHeaderBar: some View {
        HStack(spacing: 12) {
            Menu {
                ForEach(appState.vehicles) { v in
                    Button {
                        appState.selectVehicle(v)
                    } label: {
                        HStack {
                            Text("\(v.name) (…\(v.vinSuffix))")
                            if appState.selectedVehicle?.id == v.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                Divider()
                Button {
                    path.append(.garageAndAccounts)
                } label: {
                    Label("多账号与车库管理", systemImage: "person.2.badge.key")
                }
            } label: {
                HStack(spacing: 6) {
                    Text(appState.selectedVehicle?.name ?? "选择车辆")
                        .font(.title2.bold())
                        .foregroundStyle(Color.primary)
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                }
            }

            Spacer()

            HomeBluetoothKeyStatusButton(
                vehicle: appState.selectedVehicle,
                isActive: isTabActive && path.isEmpty
            ) {
                AppleHaptics.light()
                path.append(.inductiveUnlock3)
            }

            Button {
                path.append(.messages)
            } label: {
                ZStack(alignment: .topTrailing) {
                    circleTopIcon("envelope")
                    if appState.messages.contains(where: { !$0.isRead }) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 9, height: 9)
                            .offset(x: -4, y: 4)
                    }
                }
            }

            Button {
                path.append(.artworkSettings)
            } label: {
                circleTopIcon("tshirt")
            }

            Button {
                path.append(.batteryParameters)
            } label: {
                circleTopIcon("slider.horizontal.3")
            }
        }
        .padding(.top, 6)
    }

    private func circleTopIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Color.primary)
            .frame(width: 38, height: 38)
            .background(.ultraThinMaterial, in: Circle())
    }

    // MARK: - 核心车况与 3D 展台大卡（将 BMS 高频指标拆到独立子视图，确保 3D 展台与地图零重绘）

    private func heroVehicleCard(_ vehicle: Vehicle) -> some View {
        let seatVisuallyOpen = appState.isSeatVisuallyOpen(for: vehicle)
        return VStack(spacing: 8) {
            HomeHeroStatusPillsView(vehicle: vehicle, seatVisuallyOpen: seatVisuallyOpen)

            // Z-Link 同款 AE3 Pro Three.js 影棚 3D 展台（深色自动点亮 LED 车灯，远程开座垫与实车座垫状态实时联动 55° 开合，切离自动暂停省电）
            VehicleHeroStageView(
                vehicle: vehicle,
                preference: appState.artworkPreference(for: vehicle.vinNo),
                isSpinActive: isTabActive && path.isEmpty,
                seatOpen: seatVisuallyOpen,
                reuseScope: "hero"
            )
            .frame(height: 164)

            HomeHeroMetricsFooterView(vehicle: vehicle, path: $path)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func tirePressureStrip(_ tire: TireStatus) -> some View {
        Button {
            path.append(.tireDetail)
        } label: {
            HStack(spacing: 12) {
                tireTile(title: "前轮胎压", bar: tire.frontBar, temp: tire.frontTempC)
                tireTile(title: "后轮胎压", bar: tire.rearBar, temp: tire.rearTempC)
            }
        }
        .buttonStyle(.plain)
    }

    private func homeDuoSummaryRow(_ vehicle: Vehicle) -> some View {
        // 云端历史骑行与今日里程直接使用车机/云端原始真实里程，不叠乘后胎规格系数
        let todayKm = appState.rideSummary.todayMileageKm
        let todayMin = appState.rideSummary.todayMinutes
        let ledger = appState.cachedMonthlyLedger

        return HStack(spacing: 10) {
            Button {
                let todayDash = ZeehoCloudClient.formatDate(Date(), "yyyy-MM-dd")
                path.append(.rideDay(todayDash))
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "point.topleft.down.to.point.bottomright.curvepath.fill")
                            .foregroundStyle(.blue)
                        Text("今日骑行")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Color.secondary)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(String(format: "%.1f", todayKm))
                            .font(.title2.bold().monospacedDigit())
                            .foregroundStyle(Color.primary)
                        Text("km").font(.caption).foregroundStyle(Color.secondary)
                    }
                    Text(todayMin > 0 ? "骑行 \(todayMin) 分钟 · 极速 \(String(format: "%.0f", appState.rideSummary.todayMaxSpeedKph)) km/h" : "点击查看本月完整骑行轨迹")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                path.append(.batteryHistory)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "chart.xyaxis.line")
                            .foregroundStyle(.green)
                        Text("充放电台账")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Color.secondary)
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(ledger.chargeSessions)")
                                .font(.title2.bold().monospacedDigit())
                                .foregroundStyle(.green)
                            Text("充")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        Text("·")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(ledger.dischargeTrips)")
                                .font(.title2.bold().monospacedDigit())
                                .foregroundStyle(Color.primary)
                            Text("放")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    let ledgerSubText: String = {
                        if ledger.chargeSessions > 0 || ledger.dischargeTrips > 0 {
                            return String(format: "本月充 %.1f · 放 %.1f kWh", ledger.chargedKwh, ledger.dischargedKwh)
                        }
                        if let days = appState.vehicleServiceStatus.daysLeft {
                            return "4G 服务剩余 \(days) 天"
                        }
                        return "点击查看本月充放电记录"
                    }()
                    Text(ledgerSubText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    private func tireTile(title: String, bar: Double?, temp: Double?) -> some View {
        HStack {
            Image(systemName: "tirepressure")
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption2).foregroundStyle(Color.secondary)
                Text(bar.map { String(format: "%.2f bar", $0) } ?? "--")
                    .font(.subheadline.weight(.semibold))
            }
            Spacer()
            if let temp {
                Text(String(format: "%.0f°C", temp))
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    // MARK: - 4G 远程控车与导航四宫格（远程开锁/关锁 · 开座垫 · 寻车 · 导航）

    private func remoteControlGrid(_ vehicle: Vehicle) -> some View {
        let lockAction: ZeehoCloudClient.RemoteControlAction = vehicle.isLocked ? .unlock : .lock
        return HStack(spacing: 10) {
            controlButton(
                title: vehicle.isLocked ? "远程开锁" : "远程关锁",
                icon: vehicle.isLocked ? "lock.fill" : "lock.open.fill",
                tint: vehicle.isLocked ? .blue : .orange,
                controlAction: lockAction
            )
            .disabled(appState.isControlling)

            controlButton(title: "开座垫", icon: "archivebox.fill", tint: .indigo, controlAction: .openSeat)
                .disabled(appState.isControlling)

            controlButton(title: "寻车", icon: "speaker.wave.3.fill", tint: .teal, controlAction: .findHorn)
                .disabled(appState.isControlling)

            Button {
                AppleHaptics.light()
                path.append(.offscreenNavCast)
            } label: {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.turn.up.right.diamond.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.blue)
                        .frame(width: 44, height: 44)
                        .background(Color.blue.opacity(0.14), in: Circle())
                    Text("导航")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.primary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
            .buttonStyle(.plain)
        }
    }

    /// 将 confirmationDialog 直接绑定到对应控车按钮自身，使 iOS 26/27 液态玻璃二次确认气泡精准弹出在被点击按钮正下方
    private func controlButton(
        title: String,
        icon: String,
        tint: Color,
        controlAction: ZeehoCloudClient.RemoteControlAction
    ) -> some View {
        let isPresented = Binding<Bool>(
            get: { pendingControlAction == controlAction },
            set: { show in
                if !show && pendingControlAction == controlAction {
                    pendingControlAction = nil
                }
            }
        )
        return Button {
            AppleHaptics.medium()
            pendingControlAction = controlAction
        } label: {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 44, height: 44)
                    .background(tint.opacity(0.14), in: Circle())
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.primary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .confirmationDialog(
            "确认执行 4G 远程控车？",
            isPresented: isPresented,
            titleVisibility: .visible
        ) {
            Button(controlAction.rawValue, role: (controlAction == .unlock || controlAction == .openSeat) ? .destructive : nil) {
                AppleHaptics.rigid()
                pendingControlAction = nil
                Task { await appState.executeRemoteControl(controlAction) }
            }
            Button("取消", role: .cancel) {
                AppleHaptics.light()
                pendingControlAction = nil
            }
        } message: {
            Text("即将通过 4G 云端向 \(appState.selectedVehicle?.name ?? "当前车辆") 发送「\(controlAction.rawValue)」指令。")
        }
    }

    // MARK: - 车机快捷入口（投屏在左，蓝牙仪表紧邻在右，外加无感解锁 3.0 与电池参数）

    private var quickInterconnectRow: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
            HomeProjectionQuickTile {
                AppleHaptics.light()
                path.append(.unifiedProjection)
            }
            quickEntryTile(title: "蓝牙仪表", subtitle: "实时功率与 GPS 车速", icon: "gauge.open.with.lines.needle.33percent", tint: .purple) {
                path.append(.bluetoothGauge)
            }
            quickEntryTile(title: "无感解锁 3.0", subtitle: "AE3 Pro 双蓝牙系统配对", icon: "wave.3.forward.circle.fill", tint: .green) {
                path.append(.inductiveUnlock3)
            }
            quickEntryTile(title: "电池参数", subtitle: "续航与充电校准", icon: "battery.100percent.bolt", tint: .orange) {
                path.append(.batteryParameters)
            }
        }
    }

    private func quickEntryTile(title: String, subtitle: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary)
                    Text(subtitle).font(.caption2).foregroundStyle(Color.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 车辆位置 & 我的位置地图卡（仅展示已安装地图应用，直达高德/百度/Apple 地图）

    private static func validCoordinate(lat: Double?, lon: Double?) -> CLLocationCoordinate2D? {
        guard let lat, let lon,
              lat.isFinite, lon.isFinite,
              (-85.0...85.0).contains(lat),
              (-180.0...180.0).contains(lon),
              (abs(lat) > 0.001 || abs(lon) > 0.001) else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private var selectedNavigationCoordinate: CLLocationCoordinate2D? {
        switch mapFocusTarget {
        case .vehicle:
            return Self.validCoordinate(lat: appState.selectedVehicle?.latitude, lon: appState.selectedVehicle?.longitude)
        case .me:
            return Self.validCoordinate(lat: userLoc.coordinate?.latitude, lon: userLoc.coordinate?.longitude)
        }
    }

    private func syncHomeMapCamera(for vehicle: Vehicle) {
        let vCoord = Self.validCoordinate(lat: vehicle.latitude, lon: vehicle.longitude)
        let mCoord = Self.validCoordinate(lat: userLoc.coordinate?.latitude, lon: userLoc.coordinate?.longitude)
        let target: CLLocationCoordinate2D? = (mapFocusTarget == .me ? (mCoord ?? vCoord) : (vCoord ?? mCoord))
        if let coord = target {
            mapCameraPosition = .region(MKCoordinateRegion(
                center: coord,
                span: MKCoordinateSpan(latitudeDelta: 0.008, longitudeDelta: 0.008)
            ))
        }
    }

    private func parkingMapCard(_ vehicle: Vehicle) -> some View {
        let vCoord = Self.validCoordinate(lat: vehicle.latitude, lon: vehicle.longitude)
        let mCoord = Self.validCoordinate(lat: userLoc.coordinate?.latitude, lon: userLoc.coordinate?.longitude)
        let activeCoord = (mapFocusTarget == .me ? (mCoord ?? vCoord) : (vCoord ?? mCoord))
        let cameraSyncKey = "\(mapFocusTarget.rawValue)|\(vehicle.latitude ?? 0)|\(vehicle.longitude ?? 0)|\(mCoord?.latitude ?? 0)|\(mCoord?.longitude ?? 0)"

        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Picker("定位视角", selection: $mapFocusTarget) {
                    ForEach(MapFocusTarget.allCases) { target in
                        Text(target.rawValue).tag(target)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 185)

                Spacer(minLength: 4)

                Button {
                    path.append(.bigMap)
                } label: {
                    Label("放大", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Menu {
                    if let coord = selectedNavigationCoordinate {
                        let destName = mapFocusTarget == .vehicle
                            ? (appState.selectedVehicle?.address ?? appState.selectedVehicle?.name ?? "车辆位置")
                            : "我的位置"
                        ForEach(installedMapApps) { app in
                            Button {
                                AppleHaptics.light()
                                InstalledMapNavigator.openNavigation(appId: app.id, coordinate: coord, destinationName: destName)
                            } label: {
                                Label(app.title, systemImage: app.icon)
                            }
                        }
                    }
                } label: {
                    Label("导航", systemImage: "arrow.triangle.turn.up.right.circle.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(selectedNavigationCoordinate == nil)
            }

            if activeCoord != nil {
                ZStack(alignment: .bottomTrailing) {
                    Map(position: $mapCameraPosition, interactionModes: []) {
                        UserAnnotation {
                            UserBluePersonMapBadgeView(label: "我")
                        }
                        if let vc = vCoord {
                            Annotation("", coordinate: vc) {
                                VehicleMapBadgeView(title: vehicle.name)
                            }
                            .annotationTitles(.hidden)
                        }
                    }
                    .frame(height: 185)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .allowsHitTesting(false)

                    Label("点击放大地图", systemImage: "plus.magnifyingglass")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                        .padding(10)
                }
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .onTapGesture {
                    path.append(.bigMap)
                }
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "location.slash.circle")
                        .font(.title2)
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("暂未收到车辆定位坐标")
                            .font(.subheadline.weight(.semibold))
                        Text("请确保车辆在室外有 GPS 信号，点击右侧刷新或打开大地图查看。")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Button("刷新") {
                        Task { await appState.refreshCurrentVehicleDetail(silent: false) }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                }
                .padding(14)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            HStack(spacing: 6) {
                Image(systemName: "mappin.and.ellipse")
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(vehicle.address ?? vCoord.map { String(format: "车辆坐标 %.5f, %.5f", $0.latitude, $0.longitude) } ?? "等待车机上报位置信息")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(2)
                    if let t = vehicle.locationTimeText, !t.isEmpty {
                        Text("位置更新于 \(t)")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary.opacity(0.8))
                    }
                }
                Spacer()
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onAppear {
            syncHomeMapCamera(for: vehicle)
        }
        .onChange(of: cameraSyncKey) { _, _ in
            syncHomeMapCamera(for: vehicle)
        }
        .onChange(of: mapFocusTarget) { _, target in
            AppleHaptics.selection()
            if target == .me {
                userLoc.requestOnce()
            }
            syncHomeMapCamera(for: vehicle)
        }
    }

    private func reloadHomeWallpaperIfNeeded() {
        let name = appState.homeWallpaperFilename
        guard name != cachedWallpaperName else { return }
        cachedWallpaperName = name
        guard !name.isEmpty, let dir = try? Vehicle3DAssetManager.customArtDirectory() else {
            cachedWallpaperImage = nil
            return
        }
        cachedWallpaperImage = UIImage(contentsOfFile: dir.appendingPathComponent(name).path)
    }

    @ViewBuilder
    private var homeBackgroundLayer: some View {
        if let img = cachedWallpaperImage {
            ZStack {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .ignoresSafeArea()
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .ignoresSafeArea()
            }
        } else {
            Color(.systemGroupedBackground).ignoresSafeArea()
        }
    }
}

@MainActor
private final class SingleShotLocationHelper: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var coordinate: CLLocationCoordinate2D?
    private var manager: CLLocationManager?

    func requestOnce() {
        if manager == nil {
            let mgr = CLLocationManager()
            mgr.delegate = self
            mgr.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
            manager = mgr
        }
        if manager?.authorizationStatus == .notDetermined {
            manager?.requestWhenInUseAuthorization()
        }
        manager?.requestLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        // 将手机 GPS 的 WGS-84 坐标精准转换为中国底图 GCJ-02 坐标，与极核车辆位置同坐标系零偏移
        let gcjCoord = ChinaCoordinateTransform.wgs84ToGcj02(loc.coordinate)
        Task { @MainActor in
            self.coordinate = gcjCoord
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

// MARK: - 独立蓝牙钥匙连接状态圆钮（隔离 BLE 状态刷新，连上整体为蓝色，未连上保持原色）

private struct BluetoothRuneShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let cx = rect.midX
        let top = rect.minY + h * 0.08
        let bot = rect.maxY - h * 0.08
        let midY = rect.midY
        let rightX = cx + w * 0.34
        let leftX = cx - w * 0.32
        let upperY = top + (midY - top) * 0.56
        let lowerY = midY + (bot - midY) * 0.44

        var p = Path()
        p.move(to: CGPoint(x: leftX, y: upperY - h * 0.02))
        p.addLine(to: CGPoint(x: rightX, y: lowerY))
        p.addLine(to: CGPoint(x: cx, y: bot))
        p.addLine(to: CGPoint(x: cx, y: top))
        p.addLine(to: CGPoint(x: rightX, y: upperY))
        p.addLine(to: CGPoint(x: leftX, y: lowerY + h * 0.02))
        return p
    }
}

private struct HomeBluetoothKeyStatusButton: View {
    let vehicle: Vehicle?
    let isActive: Bool
    let onTap: () -> Void
    @ObservedObject private var bleManager = ZeehoBleVehicleManager.shared

    var body: some View {
        let connected = bleManager.isBluetoothKeyConnected
        Button(action: onTap) {
            ZStack {
                if connected {
                    Circle()
                        .fill(Color.blue)
                        .shadow(color: Color.blue.opacity(0.35), radius: 5, x: 0, y: 2)
                } else {
                    Circle()
                        .fill(.ultraThinMaterial)
                }

                ZStack(alignment: .bottomTrailing) {
                    BluetoothRuneShape()
                        .stroke(
                            connected ? Color.white : Color.primary,
                            style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: 15, height: 18)
                        .offset(x: -2, y: 0)

                    Image(systemName: "key.fill")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(connected ? Color.white : Color.primary)
                        .offset(x: 4, y: 2)
                }
            }
            .frame(width: 38, height: 38)
            .animation(.easeInOut(duration: 0.22), value: connected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(connected ? "蓝牙钥匙已连接" : "蓝牙钥匙未连接")
        .task(id: "\(vehicle?.vinNo ?? "")|\(isActive)") {
            bleManager.refreshBluetoothKeyConnectionStatus(vehicle: vehicle)
            guard isActive else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { break }
                bleManager.refreshBluetoothKeyConnectionStatus(vehicle: vehicle)
            }
        }
    }
}

// MARK: - 独立 BMS 隔离刷新子视图（杜绝每 2.2 秒蓝牙保护板收包触发整个首页 3D 展台与地图重绘！）

private struct HomeHeroStatusPillsView: View {
    let vehicle: Vehicle
    let seatVisuallyOpen: Bool
    @ObservedObject private var bmsManager = ExternalBmsManager.shared

    var body: some View {
        let liveBms = bmsManager.isConnected ? bmsManager.reading : nil
        let isCharging = liveBms?.isCharging ?? vehicle.isCharging

        HStack(spacing: 8) {
            pill(vehicle.isOnline ? "在线" : "离线", tint: vehicle.isOnline ? .green : .secondary)
            pill(isCharging ? "充电中" : "未充电", tint: isCharging ? .green : .secondary)
            Spacer()
            if seatVisuallyOpen {
                pill("座垫未锁", tint: .red)
            } else if let seatClosed = vehicle.isSeatClosed {
                pill(seatClosed ? "座垫已锁" : "座垫未锁", tint: seatClosed ? .green : .red)
            }
            pill(vehicle.isLocked ? "已关锁" : "未关锁", tint: vehicle.isLocked ? .green : .blue)
        }
    }

    private func pill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint == .secondary ? Color.secondary : tint)
    }
}

private struct HomeHeroMetricsFooterView: View {
    let vehicle: Vehicle
    @Binding var path: [NativeRoute]
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bmsManager = ExternalBmsManager.shared
    @ObservedObject private var batteryStore = BatteryAndRangeStore.shared

    var body: some View {
        let liveBms = bmsManager.isConnected ? bmsManager.reading : nil
        let isCharging = liveBms?.isCharging ?? vehicle.isCharging
        let soc = appState.displaySocPercent
        let lowThreshold = appState.surfacePrefs.lowSocThreshold
        let socTextColor: Color = isCharging ? .blue : (soc <= lowThreshold ? .red : .green)
        let barColors: [Color] = isCharging ? [.blue, .cyan] : (soc <= lowThreshold ? [.red, .orange] : [.green, .mint])
        let rangeKm = appState.displayRangeKm
        let prefs = appState.currentBatteryPrefs
        let est = appState.currentRangeEstimate

        VStack(spacing: 8) {
            HStack(alignment: .lastTextBaseline) {
                Button {
                    path.append(bmsManager.isConnected ? .bmsDetail : .batteryParameters)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text("电量")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            if liveBms != nil {
                                Text("BMS 实时")
                                    .font(.system(size: 10, weight: .semibold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.green.opacity(0.18), in: Capsule())
                                    .foregroundStyle(.green)
                            }
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text("\(soc)")
                                .font(.system(size: 36, weight: .bold, design: .rounded))
                                .foregroundStyle(socTextColor)
                            Text("%")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(socTextColor.opacity(0.85))
                        }
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Menu {
                    ForEach(RangeDisplayMode.allCases) { mode in
                        Button {
                            var updated = prefs
                            updated.rangeMode = mode
                            batteryStore.savePreferences(updated, for: vehicle.vinNo, currentEstimate: est)
                            appState.recomputeDerivedMetrics()
                            appState.synchronizeWidgetsAndLiveActivity()
                        } label: {
                            HStack {
                                Text(mode.label)
                                if prefs.rangeMode == mode {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        path.append(.batteryParameters)
                    } label: {
                        Label("电池参数与续航校准进度 (\(est.learningProgressPct)%)", systemImage: "gauge.with.dots.needle.67percent")
                    }
                } label: {
                    VStack(alignment: .trailing, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(prefs.rangeMode.label)
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color.secondary)
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(String(format: "%.1f", rangeKm))
                                .font(.system(size: 36, weight: .bold, design: .rounded))
                                .foregroundStyle(Color.primary)
                            Text("km")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                        }
                    }
                }
            }

            VStack(spacing: 5) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.secondary.opacity(0.16))
                        Capsule()
                            .fill(
                                LinearGradient(
                                    colors: barColors,
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                            )
                            .frame(width: max(8, geo.size.width * CGFloat(min(100, max(0, soc))) / 100.0))
                    }
                }
                .frame(height: 6)

                HStack {
                    Text(String(format: "总里程 %.1f km", vehicle.totalMileageKm))
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    if prefs.rangeMode == .estimated {
                        Text("自学习校准 \(est.learningProgressPct)% · 预留 5% 底电")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    } else {
                        Text("VIN …\(vehicle.vinSuffix)")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        }
    }
}

private struct HomeLiveChargingBannerView: View {
    let vehicle: Vehicle
    @Binding var path: [NativeRoute]
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bmsManager = ExternalBmsManager.shared

    var body: some View {
        let liveBms = bmsManager.isConnected ? bmsManager.reading : nil
        let isCharging = liveBms?.isCharging ?? vehicle.isCharging
        let soc = appState.displaySocPercent
        let lowThreshold = appState.surfacePrefs.lowSocThreshold
        let v = liveBms?.voltageV ?? appState.batteryStatus?.voltage ?? vehicle.voltage
        let a = liveBms?.currentA ?? appState.batteryStatus?.current ?? vehicle.current
        let w = liveBms.map { Double(abs($0.powerW)) } ?? appState.batteryStatus?.powerW.map(abs) ?? vehicle.powerW.map(abs)
        let temp = liveBms?.maxTempC ?? appState.batteryStatus?.tempC ?? vehicle.batteryTempC
        let eta = appState.currentChargeEta
        let health = liveBms?.sohPercent ?? appState.batteryStatus?.healthPercent ?? vehicle.healthPercent
        let iconTint: Color = isCharging ? .blue : (soc <= lowThreshold ? .red : .green)
        let batteryIconName: String = {
            if isCharging { return "bolt.batteryblock.fill" }
            if soc < 13 { return "battery.0" }
            if soc < 38 { return "battery.25" }
            if soc < 63 { return "battery.50" }
            if soc < 88 { return "battery.75" }
            return "battery.100"
        }()

        // 常驻首页电池状态栏：充电中显示充电功率与预计充满时间，未充电常驻显示电压/温度/健康度，点击进入 Z-Link 风格电池详情页
        Button {
            AppleHaptics.light()
            path.append(.batteryOverview)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: batteryIconName)
                    .font(.title2)
                    .foregroundStyle(iconTint)
                    .frame(width: 44, height: 44)
                    .background(iconTint.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    if isCharging {
                        HStack(spacing: 6) {
                            Text("正在充电")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.green)
                            if let eta {
                                Text("约 \(eta.formattedRemaining) 充满（\(eta.formattedFinishClock)）")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                            }
                        }
                        HStack(spacing: 12) {
                            if let w { Text(String(format: "%.0f W", w)) }
                            if let v { Text(String(format: "%.1f V", v)) }
                            if let a { Text(String(format: "%.1f A", abs(a))) }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                    } else {
                        HStack(spacing: 6) {
                            Text("电池状态")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(Color.primary)
                            Text(soc <= lowThreshold ? "电量偏低 · 建议充电" : (liveBms != nil ? "BMS 实时在线" : "状态良好"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(soc <= lowThreshold ? .red : .secondary)
                                .lineLimit(1)
                        }
                        HStack(spacing: 12) {
                            if let v { Text(String(format: "%.1f V", v)) }
                            if let temp { Text(String(format: "%.0f °C", temp)) }
                            if let health { Text("健康度 \(health)%") }
                            if v == nil && temp == nil {
                                Text(String(format: "剩余续航 %.1f km", appState.displayRangeKm))
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct HomeExternalBmsCardView: View {
    @Binding var path: [NativeRoute]
    @ObservedObject private var bmsManager = ExternalBmsManager.shared

    var body: some View {
        Button {
            path.append(.bmsDetail)
        } label: {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(bmsManager.isConnected ? Color.green : Color.secondary.opacity(0.4))
                            .frame(width: 8, height: 8)
                        Text(bmsManager.connectedDeviceName ?? bmsManager.rememberedDevice?.name ?? "蓝牙电池 BMS")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.primary)
                    }
                    Spacer()
                    Text(bmsManager.isConnected ? "查看 20S 单体详情" : "点击连接保护板")
                        .font(.caption)
                        .foregroundStyle(bmsManager.isConnected ? Color.green : Color.accentColor)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }

                if bmsManager.isConnected, let r = bmsManager.reading {
                    HStack(spacing: 0) {
                        miniMetric("总压", String(format: "%.2f V", r.voltageV))
                        miniMetric("电流", String(format: "%.2f A", r.currentA))
                        miniMetric("功率", "\(r.powerW) W")
                        miniMetric("压差", "\(r.cellDeltaMv ?? 0) mV")
                        miniMetric("温度", r.maxTempC.map { String(format: "%.0f°C", $0) } ?? "--")
                    }
                } else {
                    Text("连接蚂蚁/极空/嘉佰达蓝牙保护板后，自动展示实时 20S 单体压差并覆盖持久化电池容量设置。")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func miniMetric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(Color.secondary)
            Text(value).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 首页「投屏」统一快捷磁贴（整合 CarPlay 与手机镜像，独立订阅投屏模式与实时连接态，零首页重绘波及）
private struct HomeProjectionQuickTile: View {
    @ObservedObject private var settings = ProjectionSettingsStore.shared
    let action: () -> Void
    @State private var isCarPlayRunning = NativeCarPlayDelegate.shared.isRunning
    @State private var isCarPlayLinked = NativeCarPlayDelegate.shared.isDashboardLinked
    @State private var isMirrorActive = ScreenCastBridge.shared.status() == .active

    private var isLive: Bool {
        isCarPlayLinked || isCarPlayRunning || isMirrorActive
    }

    private var subtitleText: String {
        if isCarPlayLinked { return "CarPlay · 投屏中" }
        if isCarPlayRunning { return "CarPlay · 连接中" }
        if isMirrorActive { return "手机镜像 · 投屏中" }
        return "\(settings.mode.title) · 未投屏"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: isLive ? "tv.fill" : "airplayvideo")
                    .font(.title2)
                    .foregroundStyle(isLive ? Color.green : Color.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("投屏")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Text(subtitleText)
                        .font(.caption2)
                        .foregroundStyle(isLive ? Color.green : Color.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .onAppear { refreshLiveState() }
        .task {
            while !Task.isCancelled {
                refreshLiveState()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func refreshLiveState() {
        isCarPlayRunning = NativeCarPlayDelegate.shared.isRunning
        isCarPlayLinked = NativeCarPlayDelegate.shared.isDashboardLinked
        isMirrorActive = ScreenCastBridge.shared.status() == .active
    }
}
