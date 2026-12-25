import SwiftUI

@main
struct ZeehoLiteApp: App {
    @StateObject private var appState = AppState.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(appState)
                .preferredColorScheme(.dark)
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
                TabView(selection: $selectedTab) {
                    HomeDashboardView()
                        .tabItem { Label("车辆", systemImage: "scooter") }
                        .tag(0)

                    BLEAndBMSView()
                        .tabItem { Label("蓝牙/BMS", systemImage: "wave.3.right") }
                        .tag(1)

                    RideAndLedgerView()
                        .tabItem { Label("行程", systemImage: "map") }
                        .tag(2)

                    CheckInPointsView()
                        .tabItem { Label("签到", systemImage: "calendar.badge.checkmark") }
                        .tag(3)

                    CastAndSettingsView()
                        .tabItem { Label("投屏/设置", systemImage: "airplayvideo") }
                        .tag(4)
                }
                .tint(ZeehoTheme.cyan)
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
                            .fill(Color(red: 18/255, green: 28/255, blue: 48/255).opacity(0.95))
                            .overlay(Capsule().stroke(ZeehoTheme.cyan.opacity(0.45), lineWidth: 1))
                    )
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
                    .padding(.top, 12)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .zIndex(99)
            }
        }
        .animation(.spring(duration: 0.28), value: appState.toastMessage)
    }
}
