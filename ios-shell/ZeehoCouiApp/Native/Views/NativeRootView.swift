import SwiftUI
import UIKit

/// 应用内所有二级路由枚举（统一由各 Tab 独立的原生 NavigationStack 托管，支持 120Hz 原生边缘侧滑返回）
enum NativeRoute: Hashable {
    case bigMap
    case batteryOverview
    case bmsDetail
    case batteryParameters
    case batteryHistory
    case tireDetail
    case artworkSettings
    case meterWallpapers
    case meterThemes
    case offscreenNavCast
    case unifiedProjection
    case projectionQuality
    case carPlaySettings
    case screenMirrorCast
    case carPlayHost
    case bluetoothGauge
    case inductiveUnlock3
    case inductiveDistance
    case rideDay(String)
    case rideMonthAll
    case rideDetail(String)
    case customModes
    case nfcCards
    case vehicleShare
    case audioMarket
    case otaInfo
    case systemSurfaces
    case pointsAndSignIn
    case messages
    case garageAndAccounts
    case diagnosticsLog
}

/// Apple HIG 标准全局触控反馈引擎（预热 Taptic Engine，严格对齐系统轻/中/硬/选择/通知反馈规范）
@MainActor
enum AppleHaptics {
    private static let lightGen = UIImpactFeedbackGenerator(style: .light)
    private static let mediumGen = UIImpactFeedbackGenerator(style: .medium)
    private static let rigidGen = UIImpactFeedbackGenerator(style: .rigid)
    private static let softGen = UIImpactFeedbackGenerator(style: .soft)
    private static let selectionGen = UISelectionFeedbackGenerator()
    private static let notificationGen = UINotificationFeedbackGenerator()

    static func light() {
        lightGen.prepare()
        lightGen.impactOccurred()
    }

    static func medium() {
        mediumGen.prepare()
        mediumGen.impactOccurred()
    }

    static func rigid() {
        rigidGen.prepare()
        rigidGen.impactOccurred()
    }

    /// 滚动触达最顶端 / 最底端越界回弹时的细腻 Apple 软质触控反馈
    static func softEdge() {
        softGen.prepare()
        softGen.impactOccurred(intensity: 0.72)
    }

    static func selection() {
        selectionGen.prepare()
        selectionGen.selectionChanged()
    }

    static func success() {
        notificationGen.prepare()
        notificationGen.notificationOccurred(.success)
    }

    static func warning() {
        notificationGen.prepare()
        notificationGen.notificationOccurred(.warning)
    }

    static func error() {
        notificationGen.prepare()
        notificationGen.notificationOccurred(.error)
    }
}

/// 纯 SwiftUI 根视图：
/// - 主页面使用 iOS 26/27 官方原生 `TabView` + `.tabBarMinimizeBehavior(.onScrollDown)`（上滑自动收起为原生液态玻璃底栏）；
/// - 四个 Tab 拆分为独立拥有本地 `@State path` 的宿主子视图，任意页面推页/退页绝不触发其余三个 Tab 重绘；
/// - Toast 与小组件确认弹窗拆至独立轻量子视图，彻底杜绝全局状态更新阻塞 120Hz 转场动画。
struct NativeRootView: View {
    @StateObject private var appState = NativeAppState.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: Int = 0

    var body: some View {
        ZStack {
            if !appState.isBootstrapped {
                ProgressView("正在初始化极核控制台…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
            } else if !appState.isLoggedIn {
                LoginScreenView()
            } else {
                nativeTabsContainer
            }

            NativeRootToastOverlay()
            NativeWidgetConfirmAlertHost()
        }
        .environmentObject(appState)
        .onAppear {
            appState.applyAppearanceModeToWindows(animated: false)
        }
        .onChange(of: selectedTab) { _, _ in
            AppleHaptics.selection()
        }
        .task {
            await appState.bootstrapIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            appState.onScenePhaseChanged(newPhase)
        }
    }

    // MARK: - 原生 iOS 26/27 Liquid Glass TabView（带旧版系统安全回退）

    @ViewBuilder
    private var nativeTabsContainer: some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            TabView(selection: $selectedTab) {
                Tab("车辆", systemImage: "car.fill", value: 0) {
                    HomeTabStackHost(isTabActive: selectedTab == 0)
                }
                Tab("行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath.fill", value: 1) {
                    RidesTabStackHost(isTabActive: selectedTab == 1)
                }
                Tab("参数", systemImage: "square.grid.2x2.fill", value: 2) {
                    ParametersTabStackHost(isTabActive: selectedTab == 2)
                }
                Tab("设置", systemImage: "gearshape.fill", value: 3) {
                    SettingsTabStackHost(isTabActive: selectedTab == 3)
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
            .tint(.blue)
        } else {
            legacyTabView
        }
        #else
        legacyTabView
        #endif
    }

    private var legacyTabView: some View {
        TabView(selection: $selectedTab) {
            HomeTabStackHost(isTabActive: selectedTab == 0)
                .tabItem { Label("车辆", systemImage: "car.fill") }
                .tag(0)

            RidesTabStackHost(isTabActive: selectedTab == 1)
                .tabItem { Label("行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath.fill") }
                .tag(1)

            ParametersTabStackHost(isTabActive: selectedTab == 2)
                .tabItem { Label("参数", systemImage: "square.grid.2x2.fill") }
                .tag(2)

            SettingsTabStackHost(isTabActive: selectedTab == 3)
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(3)
        }
        .tint(.blue)
    }
}

// MARK: - 独立隔离的四 Tab NavigationStack 宿主（各 Tab 独立持有 @State path，推页零波及兄弟 Tab）

private struct HomeTabStackHost: View {
    let isTabActive: Bool
    @State private var path: [NativeRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            HomeTabView(path: $path, isTabActive: isTabActive)
                .background(TabRootChromeBridge(isSubpageOpen: !path.isEmpty, isTabActive: isTabActive))
                .navigationDestination(for: NativeRoute.self) { route in
                    NativeRouteDestinationView(route: route, path: $path)
                        .hideTabBarForSubpage()
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
        .onChange(of: path.count) { oldCount, newCount in
            if newCount > oldCount { AppleHaptics.light() }
            else if newCount < oldCount { AppleHaptics.selection() }
        }
    }
}

private struct RidesTabStackHost: View {
    let isTabActive: Bool
    @State private var path: [NativeRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            RidesHistoryTabView(path: $path, embeddedInTab: true)
                .background(TabRootChromeBridge(isSubpageOpen: !path.isEmpty, isTabActive: isTabActive))
                .navigationDestination(for: NativeRoute.self) { route in
                    NativeRouteDestinationView(route: route, path: $path)
                        .hideTabBarForSubpage()
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
        .onChange(of: path.count) { oldCount, newCount in
            if newCount > oldCount { AppleHaptics.light() }
            else if newCount < oldCount { AppleHaptics.selection() }
        }
    }
}

private struct ParametersTabStackHost: View {
    let isTabActive: Bool
    @State private var path: [NativeRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            ParametersTabView(path: $path)
                .background(TabRootChromeBridge(isSubpageOpen: !path.isEmpty, isTabActive: isTabActive))
                .navigationDestination(for: NativeRoute.self) { route in
                    NativeRouteDestinationView(route: route, path: $path)
                        .hideTabBarForSubpage()
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
        .onChange(of: path.count) { oldCount, newCount in
            if newCount > oldCount { AppleHaptics.light() }
            else if newCount < oldCount { AppleHaptics.selection() }
        }
    }
}

private struct SettingsTabStackHost: View {
    let isTabActive: Bool
    @State private var path: [NativeRoute] = []

    var body: some View {
        NavigationStack(path: $path) {
            SettingsTabView(path: $path)
                .background(TabRootChromeBridge(isSubpageOpen: !path.isEmpty, isTabActive: isTabActive))
                .navigationDestination(for: NativeRoute.self) { route in
                    NativeRouteDestinationView(route: route, path: $path)
                        .hideTabBarForSubpage()
                        .background(SubpageTabBarTransitionAnchor())
                }
        }
        .onChange(of: path.count) { oldCount, newCount in
            if newCount > oldCount { AppleHaptics.light() }
            else if newCount < oldCount { AppleHaptics.selection() }
        }
    }
}

private extension View {
    /// 二级页统一隐藏底部栏（iOS 18+/26+ 优先使用 toolbarVisibility，向下兼容 iOS 17）
    @ViewBuilder
    func hideTabBarForSubpage() -> some View {
        if #available(iOS 18.0, *) {
            self.toolbarVisibility(.hidden, for: .tabBar)
        } else {
            self.toolbar(.hidden, for: .tabBar)
        }
    }
}

private struct ScrollEdgeOverscrollState: Equatable {
    let atTopOverscroll: Bool
    let atBottomOverscroll: Bool
}

/// 当 ScrollView / List 滑到最顶端或最底端越界回弹时触发一次 Apple 标准软质触控反馈（仅越界瞬间触发一次，滚动途中零重绘）
private struct AppleScrollEdgeHapticsModifier: ViewModifier {
    @State private var hitTopEdge = false
    @State private var hitBottomEdge = false
    @State private var lastImpactAt: TimeInterval = 0

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: ScrollEdgeOverscrollState.self) { geo in
                    let minY = -geo.contentInsets.top
                    let topOver = geo.contentOffset.y < (minY - 12)
                    let scrollable = geo.contentSize.height > (geo.containerSize.height + 12)
                    let maxY = max(minY, geo.contentSize.height - geo.containerSize.height + geo.contentInsets.bottom)
                    let bottomOver = scrollable && geo.contentOffset.y > (maxY + 12)
                    return ScrollEdgeOverscrollState(atTopOverscroll: topOver, atBottomOverscroll: bottomOver)
                } action: { oldVal, newVal in
                    let now = ProcessInfo.processInfo.systemUptime
                    if newVal.atTopOverscroll && !oldVal.atTopOverscroll && !hitTopEdge {
                        hitTopEdge = true
                        if now - lastImpactAt >= 0.35 {
                            lastImpactAt = now
                            AppleHaptics.softEdge()
                        }
                    } else if !newVal.atTopOverscroll {
                        hitTopEdge = false
                    }

                    if newVal.atBottomOverscroll && !oldVal.atBottomOverscroll && !hitBottomEdge {
                        hitBottomEdge = true
                        if now - lastImpactAt >= 0.35 {
                            lastImpactAt = now
                            AppleHaptics.softEdge()
                        }
                    } else if !newVal.atBottomOverscroll {
                        hitBottomEdge = false
                    }
                }
        } else {
            content
        }
    }
}

extension View {
    func appleScrollEdgeHaptics() -> some View {
        modifier(AppleScrollEdgeHapticsModifier())
    }
}

// MARK: - 独立 Toast 与小组件确认弹窗（变更绝不触发 TabView 重建）

private struct NativeRootToastOverlay: View {
    @EnvironmentObject private var appState: NativeAppState

    var body: some View {
        if let toast = appState.toastMessage {
            VStack {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                    .padding(.top, 12)
                Spacer()
            }
            .transition(.move(edge: .top).combined(with: .opacity))
            .animation(.spring(duration: 0.28), value: appState.toastMessage)
            .allowsHitTesting(false)
        }
    }
}

private struct NativeWidgetConfirmAlertHost: View {
    @EnvironmentObject private var appState: NativeAppState

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .alert("确认执行桌面小组件控车指令？", isPresented: Binding(
                get: { appState.pendingWidgetCommand != nil },
                set: { if !$0 { appState.pendingWidgetCommand = nil } }
            )) {
                Button("取消", role: .cancel) {
                    appState.pendingWidgetCommand = nil
                }
                Button("确认执行") {
                    guard let cmd = appState.pendingWidgetCommand else { return }
                    AppleHaptics.rigid()
                    appState.pendingWidgetCommand = nil
                    Task {
                        switch cmd {
                        case "unlock": await appState.executeRemoteControl(.unlock)
                        case "lock": await appState.executeRemoteControl(.lock)
                        case "seat": await appState.executeRemoteControl(.openSeat)
                        case "horn", "loud": await appState.executeRemoteControl(.findHorn)
                        default: await appState.executeRemoteControl(.findFlash)
                        }
                    }
                }
            } message: {
                let label: String = {
                    switch appState.pendingWidgetCommand {
                    case "unlock": return "远程开锁当前车辆"
                    case "lock": return "远程关锁当前车辆"
                    case "seat": return "打开当前车辆座垫锁"
                    case "horn", "loud": return "触发鸣笛寻车"
                    default: return "触发闪灯寻车"
                    }
                }()
                Text("即将对 \(appState.selectedVehicle?.name ?? "当前车辆") 执行：\(label)。")
            }
    }
}

// MARK: - 路由分发（二级页面隐藏底部栏，不渲染悬浮圆球）

private struct NativeRouteDestinationView: View {
    @EnvironmentObject private var appState: NativeAppState
    let route: NativeRoute
    @Binding var path: [NativeRoute]

    var body: some View {
        switch route {
        case .bigMap:
            VehicleLocationFullMapView()
        case .batteryOverview:
            ZLinkBatteryDetailView(path: $path)
        case .bmsDetail:
            BmsHubAndDetailView()
        case .batteryParameters:
            BatteryParametersAndLedgerView()
        case .batteryHistory:
            BatteryHistoryAndTelemetryView()
        case .tireDetail:
            TireDetailAndSettingsView()
        case .artworkSettings:
            VehicleArtworkSettingsView()
        case .meterWallpapers:
            MeterWallpaperGalleryView()
        case .meterThemes:
            MeterThemeShopView()
        case .offscreenNavCast:
            OffscreenNavCastView()
        case .unifiedProjection:
            UnifiedProjectionHubView(initialMode: nil)
        case .projectionQuality:
            ProjectionQualitySettingsView()
        case .carPlaySettings:
            CarPlayAdvancedSettingsView()
        case .screenMirrorCast:
            UnifiedProjectionHubView(initialMode: .screenMirror)
        case .carPlayHost:
            UnifiedProjectionHubView(initialMode: .carPlay)
        case .bluetoothGauge:
            BluetoothTwinGaugeView()
        case .inductiveUnlock3:
            InductiveUnlock3WizardView()
        case .inductiveDistance:
            InductiveDistanceSettingsView()
        case .rideDay(let dateDash):
            RideDayDetailView(dateDash: dateDash, path: $path)
        case .rideMonthAll:
            RidesHistoryTabView(path: $path, embeddedInTab: false)
        case .rideDetail(let trackId):
            if let track = appState.monthRides.first(where: { $0.id == trackId }) {
                RideTrackDetailView(track: track)
            } else {
                ContentUnavailableView("未找到该段行程", systemImage: "map")
            }
        case .customModes:
            CustomDrivingModesView()
        case .nfcCards:
            NfcCardsManagementView()
        case .vehicleShare:
            VehicleShareManagementView()
        case .audioMarket:
            AudioMarketAndPushView()
        case .otaInfo:
            OtaFirmwareInfoView()
        case .systemSurfaces:
            SystemSurfacesSettingsView()
        case .pointsAndSignIn:
            PointsAndSignInView()
        case .messages:
            MessageCenterView()
        case .garageAndAccounts:
            GarageAndAccountsView()
        case .diagnosticsLog:
            DiagnosticsLogView()
        }
    }
}

/// 各 Tab 一级主页面专属的 UIKit 导航栏与液态玻璃底栏同步桥：
/// - 在 iOS 18+/26+/27+ 上通过官方 `UITabBarController.setTabBarHidden(_:animated:)` 随路由栈深度彻底隐藏/恢复整条底栏（含收起后的悬浮圆球）；
/// - 返回一级页面时同步兜底复位 `navigationBar.overrideUserInterfaceStyle = .unspecified`，杜绝深色二级页退出后顶部导航栏残留黑底；
/// - 仅在状态真正变化时执行，滚动或常规重绘期间零开销。
private struct TabRootChromeBridge: UIViewControllerRepresentable {
    let isSubpageOpen: Bool
    let isTabActive: Bool

    func makeUIViewController(context: Context) -> BridgeViewController {
        BridgeViewController()
    }

    func updateUIViewController(_ uiViewController: BridgeViewController, context: Context) {
        uiViewController.sync(isSubpageOpen: isSubpageOpen, isTabActive: isTabActive)
    }

    final class BridgeViewController: UIViewController {
        private weak var cachedTabBarController: UITabBarController?
        private weak var cachedNavigationController: UINavigationController?
        private var lastAppliedHidden: Bool?
        private var latestSubpageOpen = false
        private var latestTabActive = false

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            resolveControllers()
            if latestTabActive {
                applyTabBarHidden(latestSubpageOpen, animated: false)
            }
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            resolveControllers()
            restoreRootNavigationBarIfNeeded()
            if latestTabActive && !latestSubpageOpen {
                applyTabBarHidden(false, animated: animated)
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            resolveControllers()
            restoreRootNavigationBarIfNeeded()
            if latestTabActive && !latestSubpageOpen {
                applyTabBarHidden(false, animated: false)
            }
        }

        func sync(isSubpageOpen: Bool, isTabActive: Bool) {
            let becameActive = isTabActive && !latestTabActive
            let subpageChanged = isSubpageOpen != latestSubpageOpen
            latestSubpageOpen = isSubpageOpen
            latestTabActive = isTabActive
            guard isTabActive else { return }
            guard subpageChanged || becameActive || lastAppliedHidden != isSubpageOpen else { return }
            resolveControllers()
            if !isSubpageOpen {
                restoreRootNavigationBarIfNeeded()
            }
            applyTabBarHidden(isSubpageOpen, animated: subpageChanged)
        }

        private func resolveControllers() {
            if cachedTabBarController == nil || cachedNavigationController == nil {
                var cursor: UIViewController? = self
                while let vc = cursor {
                    if cachedNavigationController == nil, let nav = vc.navigationController {
                        cachedNavigationController = nav
                    }
                    if cachedTabBarController == nil, let tbc = vc.tabBarController {
                        cachedTabBarController = tbc
                    }
                    if cachedTabBarController != nil && cachedNavigationController != nil {
                        break
                    }
                    cursor = vc.parent
                }
            }
        }

        private func restoreRootNavigationBarIfNeeded() {
            guard let nav = cachedNavigationController else { return }
            if nav.navigationBar.overrideUserInterfaceStyle != .unspecified {
                nav.navigationBar.overrideUserInterfaceStyle = .unspecified
            }
        }

        private func applyTabBarHidden(_ hidden: Bool, animated: Bool) {
            guard let tbc = cachedTabBarController else { return }
            lastAppliedHidden = hidden
            if #available(iOS 18.0, *) {
                if tbc.isTabBarHidden != hidden {
                    tbc.setTabBarHidden(hidden, animated: animated)
                }
            } else {
                if tbc.tabBar.isHidden != hidden {
                    tbc.tabBar.isHidden = hidden
                }
            }
        }
    }
}

/// 二级页底部导航栏防残留锚点：
/// - 配合 `TabRootChromeBridge` 在推页 `viewWillAppear` / `viewDidAppear` 二次确认 `setTabBarHidden(true)`，
///   彻底杜绝 iOS 26/27 液态玻璃底栏在孪生仪表等顶部不滚动页面重新弹出，或在电池参数等页残留左下角悬浮圆球；
/// - 侧滑返回取消时保持隐藏，确认退回一级页时平滑滑出；`updateUIViewController` 留空以保持 120Hz 零开销。
private struct SubpageTabBarTransitionAnchor: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> AnchorViewController {
        AnchorViewController()
    }

    func updateUIViewController(_ uiViewController: AnchorViewController, context: Context) {}

    final class AnchorViewController: UIViewController {
        private weak var cachedTabBarController: UITabBarController?
        private weak var cachedNavController: UINavigationController?

        override func willMove(toParent parent: UIViewController?) {
            super.willMove(toParent: parent)
            resolveControllers(candidateParent: parent)
            applyHide(animated: false)
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            resolveControllers(candidateParent: parent)
            applyHide(animated: false)
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            resolveControllers(candidateParent: parent)
            applyHide(animated: animated)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            resolveControllers(candidateParent: parent)
            applyHide(animated: false)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if let coordinator = transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { [weak self] context in
                    guard let self, let tbc = self.cachedTabBarController else { return }
                    if context.isCancelled {
                        self.setTabBarHidden(true, on: tbc, animated: false)
                    } else if let nav = self.cachedNavController, nav.viewControllers.count <= 1 {
                        self.setTabBarHidden(false, on: tbc, animated: true)
                    }
                }
            } else if let nav = cachedNavController, nav.viewControllers.count <= 1, let tbc = cachedTabBarController {
                setTabBarHidden(false, on: tbc, animated: animated)
            }
        }

        private func resolveControllers(candidateParent: UIViewController?) {
            var cursor = candidateParent ?? parent
            while let vc = cursor {
                if cachedTabBarController == nil, let tbc = vc.tabBarController {
                    cachedTabBarController = tbc
                }
                if let nav = vc.navigationController, nav.viewControllers.first !== vc {
                    cachedNavController = nav
                    if !vc.hidesBottomBarWhenPushed {
                        vc.hidesBottomBarWhenPushed = true
                    }
                    if cachedTabBarController == nil {
                        cachedTabBarController = nav.tabBarController
                    }
                    break
                }
                cursor = vc.parent
            }
        }

        private func applyHide(animated: Bool) {
            guard let tbc = cachedTabBarController else { return }
            setTabBarHidden(true, on: tbc, animated: animated)
        }

        private func setTabBarHidden(_ hidden: Bool, on tbc: UITabBarController, animated: Bool) {
            if #available(iOS 18.0, *) {
                if tbc.isTabBarHidden != hidden {
                    tbc.setTabBarHidden(hidden, animated: animated)
                }
            } else {
                if tbc.tabBar.isHidden != hidden {
                    tbc.tabBar.isHidden = hidden
                }
            }
        }
    }
}
