import SwiftUI

@main
struct ZeehoLiteApp: App {
    @StateObject private var appState = AppState.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(appState)
                .preferredColorScheme(appState.appearanceMode.colorScheme)
                .onOpenURL { url in
                    DiagnosticsStore.log("APP", "收到深链唤起：\(url.absoluteString)")
                    if appState.isLoggedIn {
                        Task { await appState.refreshVehicleData() }
                    }
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active && appState.isLoggedIn {
                        Task { await appState.refreshVehicleData() }
                    }
                }
        }
    }
}

private struct RootContainerView: View {
    @EnvironmentObject private var appState: AppState
    @State private var selectedTab = 0

    var body: some View {
        ZStack(alignment: .top) {
            if appState.isLoggedIn {
                // 1:1 复刻 Z-Link 四底栏布局：车辆 / 行程 / 参数 / 设置
                TabView(selection: $selectedTab) {
                    HomeDashboardView()
                        .tabItem { Label("车辆", systemImage: "scooter") }
                        .tag(0)

                    RideAndLedgerView()
                        .tabItem { Label("行程", systemImage: "point.topleft.down.to.point.bottomright.curvepath") }
                        .tag(1)

                    ParametersHubView()
                        .tabItem { Label("参数", systemImage: "square.grid.2x2") }
                        .tag(2)

                    CastAndSettingsView()
                        .tabItem { Label("设置", systemImage: "gearshape") }
                        .tag(3)
                }
                .tint(ZeehoTheme.blue)
                .task {
                    await appState.bootstrap()
                }
            } else {
                LoginView()
            }

            if let toast = appState.toastMessage {
                Text(toast)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(Color.black.opacity(0.86))
                    )
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    .padding(.top, 12)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(99)
            }
        }
        .animation(.spring(duration: 0.28), value: appState.toastMessage)
    }
}
