import SwiftUI

/// 应用内所有二级路由枚举（统一由各 Tab 的原生 NavigationStack 托管，支持 120Hz 原生边缘侧滑返回并自动驱动液态玻璃导航栏收起为圆球）
enum NativeRoute: Hashable {
    case bmsDetail
    case batteryParameters
    case artworkSettings
    case offscreenNavCast
    case screenMirrorCast
    case carPlayHost
    case bluetoothGauge
    case inductiveUnlock3
    case rideMonthAll
    case rideDetail(String) // RideTrack.id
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

/// 根视图：未登录展示原生 V2 滑块登录页；已登录托管四个原生 NavigationStack 页面
struct NativeRootView: View {
    @StateObject private var appState = NativeAppState.shared
    @StateObject private var bmsManager = ExternalBmsManager.shared
    @StateObject private var bleManager = ZeehoBleVehicleManager.shared
    @StateObject private var batteryStore = BatteryAndRangeStore.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var tab0Path: [NativeRoute] = []
    @State private var tab1Path: [NativeRoute] = []
    @State private var tab2Path: [NativeRoute] = []
    @State private var tab3Path: [NativeRoute] = []

    var body: some View {
        ZStack {
            if !appState.isLoggedIn {
                LoginScreenView()
            } else {
                ZStack {
                    // Tab 0: 车辆首页
                    NavigationStack(path: $tab0Path) {
                        HomeTabView(path: $tab0Path)
                            .navigationDestination(for: NativeRoute.self) { route in
                                destinationView(for: route, path: $tab0Path)
                            }
                    }
                    .opacity(appState.activeTabIndex == 0 ? 1 : 0)
                    .allowsHitTesting(appState.activeTabIndex == 0)

                    // Tab 1: 今日行程
                    NavigationStack(path: $tab1Path) {
                        TodayAndRidesTabView(path: $tab1Path, initialShowAllMonth: false)
                            .navigationDestination(for: NativeRoute.self) { route in
                                destinationView(for: route, path: $tab1Path)
                            }
                    }
                    .opacity(appState.activeTabIndex == 1 ? 1 : 0)
                    .allowsHitTesting(appState.activeTabIndex == 1)

                    // Tab 2: 参数
                    NavigationStack(path: $tab2Path) {
                        ParametersTabView(path: $tab2Path)
                            .navigationDestination(for: NativeRoute.self) { route in
                                destinationView(for: route, path: $tab2Path)
                            }
                    }
                    .opacity(appState.activeTabIndex == 2 ? 1 : 0)
                    .allowsHitTesting(appState.activeTabIndex == 2)

                    // Tab 3: 设置
                    NavigationStack(path: $tab3Path) {
                        SettingsTabView(path: $tab3Path)
                            .navigationDestination(for: NativeRoute.self) { route in
                                destinationView(for: route, path: $tab3Path)
                            }
                    }
                    .opacity(appState.activeTabIndex == 3 ? 1 : 0)
                    .allowsHitTesting(appState.activeTabIndex == 3)
                }
            }

            // 顶部浮动轻提示 Toast
            if let toast = appState.toastMessage {
                VStack {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
                        .padding(.top, 56)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.spring(duration: 0.28), value: appState.toastMessage)
            }
        }
        .environmentObject(appState)
        .environmentObject(bmsManager)
        .environmentObject(bleManager)
        .environmentObject(batteryStore)
        .onAppear {
            appState.onAppAppear()
        }
        .onChange(of: scenePhase) { _, newPhase in
            appState.onScenePhaseChanged(newPhase)
        }
        .onChange(of: tab0Path.count) { _, count in
            appState.subpageDepthByTab[0] = count
        }
        .onChange(of: tab1Path.count) { _, count in
            appState.subpageDepthByTab[1] = count
        }
        .onChange(of: tab2Path.count) { _, count in
            appState.subpageDepthByTab[2] = count
        }
        .onChange(of: tab3Path.count) { _, count in
            appState.subpageDepthByTab[3] = count
        }
        .onChange(of: appState.popToRootTrigger) { _, _ in
            switch appState.activeTabIndex {
            case 0: tab0Path.removeAll()
            case 1: tab1Path.removeAll()
            case 2: tab2Path.removeAll()
            case 3: tab3Path.removeAll()
            default: break
            }
        }
        .alert("确认执行桌面小组件控车指令？", isPresented: Binding(
            get: { appState.pendingWidgetCommand != nil },
            set: { if !$0 { appState.pendingWidgetCommand = nil } }
        )) {
            Button("取消", role: .cancel) {
                appState.pendingWidgetCommand = nil
            }
            Button("确认执行") {
                guard let cmd = appState.pendingWidgetCommand else { return }
                appState.pendingWidgetCommand = nil
                Task {
                    switch cmd {
                    case "seat": await appState.executeRemoteControl(.openSeat)
                    case "loud": await appState.executeRemoteControl(.findHorn)
                    default: await appState.executeRemoteControl(.findFlash)
                    }
                }
            }
        } message: {
            let label: String = {
                switch appState.pendingWidgetCommand {
                case "seat": return "打开当前车辆坐垫锁"
                case "loud": return "触发鸣笛闪灯寻车"
                default: return "触发闪灯寻车"
                }
            }()
            Text("即将对 \(appState.selectedVehicle?.name ?? "当前车辆") 执行：\(label)。")
        }
    }

    @ViewBuilder
    private func destinationView(for route: NativeRoute, path: Binding<[NativeRoute]>) -> some View {
        switch route {
        case .bmsDetail:
            BmsHubAndDetailView()
        case .batteryParameters:
            BatteryParametersAndLedgerView()
        case .artworkSettings:
            VehicleArtworkSettingsView()
        case .offscreenNavCast:
            OffscreenNavCastView()
        case .screenMirrorCast:
            ScreenMirrorCastView()
        case .carPlayHost:
            CarPlayHostView()
        case .bluetoothGauge:
            BluetoothTwinGaugeView()
        case .inductiveUnlock3:
            InductiveUnlock3WizardView()
        case .rideMonthAll:
            TodayAndRidesTabView(path: path, initialShowAllMonth: true)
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

/// 主页面纵向滚动监听器：向上滑浏览内容时自动将底部液态玻璃导航栏收起为左下角圆球，向下拉回顶部时平滑展开！
struct RootScrollCollapseTracker: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var anchorY: CGFloat?

    var body: some View {
        GeometryReader { geo in
            Color.clear
                .preference(key: ScrollMinYKey.self, value: geo.frame(in: .named("rootTabScroll")).minY)
        }
        .frame(height: 0)
        .onPreferenceChange(ScrollMinYKey.self) { minY in
            if anchorY == nil {
                anchorY = minY
                return
            }
            let base = anchorY ?? 0
            let scrolledDown = (base - minY)
            if scrolledDown > 68 && !appState.homeScrolledDownCollapse {
                appState.homeScrolledDownCollapse = true
            } else if scrolledDown < 22 && appState.homeScrolledDownCollapse {
                appState.homeScrolledDownCollapse = false
            }
        }
    }
}

private struct ScrollMinYKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}
