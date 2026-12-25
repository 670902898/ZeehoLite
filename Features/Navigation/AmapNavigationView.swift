import MapKit
import SwiftUI
import UIKit

/// 高德电动车自绘导航页（使用用户自己的高德 Web 服务 Key，不绑定 Bundle ID，支持 AE3 Pro 6.2 寸仪表宽屏模式）
struct AmapNavigationView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var navi = AmapNavigationManager.shared

    @State private var searchQuery = ""
    @State private var selectedPOI: AmapPOI?
    @State private var dashboardMode = false
    @State private var showKeyAlert = false
    @State private var cameraPosition: MapCameraPosition = .userLocation(fallback: .automatic)

    var body: some View {
        Group {
            if dashboardMode {
                dashboardMirrorNavigationView
            } else {
                standardNavigationView
            }
        }
        .onAppear {
            navi.startLocationUpdates()
            if !navi.hasKey {
                showKeyAlert = true
            }
        }
        .onDisappear {
            navi.stopLocationUpdates()
        }
        .alert("尚未配置高德导航 Key", isPresented: $showKeyAlert) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("请到「设置 → 高德导航 Key」填入你在高德开放平台（lbs.amap.com）申请的「Web 服务」类型 Key，即可直接使用电动车路线规划与语音导航（全能签改包名也能用）。")
        }
    }

    // MARK: - 标准竖屏规划与导航视图

    private var standardNavigationView: some View {
        VStack(spacing: 0) {
            // 顶部搜索与路线模式栏
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索目的地（高德电动车导航）", text: $searchQuery)
                            .submitLabel(.search)
                            .onSubmit {
                                Task { await navi.searchPOI(keyword: searchQuery) }
                            }
                        if !searchQuery.isEmpty {
                            Button {
                                searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(10)
                    .background(ZeehoTheme.cardElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                    Button("搜索") {
                        Task { await navi.searchPOI(keyword: searchQuery) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ZeehoTheme.blue)
                    .disabled(navi.isSearching)
                }

                Picker("出行方式", selection: $navi.routeMode) {
                    ForEach(AmapNavigationManager.RouteMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: navi.routeMode) { _, _ in
                    if let dest = selectedPOI {
                        Task { await navi.planRoute(to: dest, fallbackOrigin: vehicleFallbackCoord) }
                    }
                }

                if let err = navi.routeError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(ZeehoTheme.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(ZeehoTheme.card)

            // 地图与导航指引层
            ZStack(alignment: .top) {
                Map(position: $cameraPosition) {
                    UserAnnotation()
                    if let plan = navi.activePlan, plan.fullPolyline.count >= 2 {
                        MapPolyline(coordinates: plan.fullPolyline)
                            .stroke(ZeehoTheme.blue, lineWidth: 6)
                        if let dest = plan.fullPolyline.last {
                            Marker(plan.destinationName, coordinate: dest)
                                .tint(ZeehoTheme.red)
                        }
                    } else if let poi = selectedPOI {
                        Marker(poi.name, coordinate: poi.coordinate)
                            .tint(ZeehoTheme.red)
                    }
                }
                .mapControls {
                    MapUserLocationButton()
                    MapCompass()
                }

                // 顶部逐路口转向横幅（导航中显示）
                if navi.isNavigating, let step = navi.currentStep {
                    HStack(spacing: 14) {
                        Image(systemName: step.turnSymbolName)
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .background(ZeehoTheme.blue)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(formatMeters(navi.distanceToNextTurnMeters))
                                .font(.title2.weight(.heavy).monospacedDigit())
                                .foregroundStyle(.white)
                            Text(step.instruction)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(2)
                        }
                        Spacer()
                    }
                    .padding(14)
                    .background(Color.black.opacity(0.84))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .padding(12)
                }

                // 搜索结果下拉浮层
                if !navi.searchResults.isEmpty && navi.activePlan == nil {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(navi.searchResults) { poi in
                                Button {
                                    selectedPOI = poi
                                    Task {
                                        await navi.planRoute(to: poi, fallbackOrigin: vehicleFallbackCoord)
                                    }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(poi.name)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text("\(poi.district) \(poi.address)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if let dm = poi.distanceMeters {
                                            Text(formatMeters(dm))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(12)
                                }
                                Divider()
                            }
                        }
                    }
                    .frame(maxHeight: 280)
                    .background(ZeehoTheme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .shadow(radius: 10)
                    .padding(12)
                }
            }
            .frame(maxHeight: .infinity)

            // 底部路线方案与控制栏
            if let plan = navi.activePlan {
                VStack(spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(plan.destinationName)
                                .font(.headline.weight(.bold))
                                .lineLimit(1)
                            Text("\(plan.modeTitle) · \(navi.isNavigating ? "剩余 " + formatMeters(navi.remainingDistanceMeters) : plan.distanceText) · 约 \(plan.durationText)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            navi.voiceEnabled.toggle()
                        } label: {
                            Image(systemName: navi.voiceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                                .padding(8)
                                .background(ZeehoTheme.cardElevated)
                                .clipShape(Circle())
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            if navi.isNavigating {
                                navi.stopNavigation()
                            } else {
                                navi.startNavigation()
                            }
                        } label: {
                            Text(navi.isNavigating ? "结束导航" : "开始语音导航")
                                .font(.subheadline.weight(.bold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(navi.isNavigating ? ZeehoTheme.red : ZeehoTheme.blue)
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        Button {
                            dashboardMode = true
                            if !navi.isNavigating { navi.startNavigation() }
                        } label: {
                            Label("仪表模式", systemImage: "airplayvideo")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(ZeehoTheme.blue.opacity(0.14))
                                .foregroundStyle(ZeehoTheme.blue)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }

                        if let dest = selectedPOI, let extURL = navi.externalAmapURL(for: dest) {
                            Button {
                                UIApplication.shared.open(extURL)
                            } label: {
                                Image(systemName: "arrow.up.forward.app")
                                    .padding(12)
                                    .background(ZeehoTheme.cardElevated)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }

                    Button("清除路线重新搜索") {
                        navi.clearRoute()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(16)
                .background(ZeehoTheme.card)
            }
        }
        .navigationTitle("高德电动车导航")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - AE3 Pro 6.2 寸仪表宽屏投屏导航模式

    private var dashboardMirrorNavigationView: some View {
        ZStack {
            Map(position: $cameraPosition) {
                UserAnnotation()
                if let plan = navi.activePlan, plan.fullPolyline.count >= 2 {
                    MapPolyline(coordinates: plan.fullPolyline)
                        .stroke(Color(red: 43/255, green: 212/255, blue: 242/255), lineWidth: 7)
                }
            }
            .ignoresSafeArea()

            HStack(spacing: 0) {
                // 左侧 AE3 Pro 实时数字仪表条（车速 + 转向箭头 + 电量续航）
                VStack(alignment: .leading, spacing: 14) {
                    if let step = navi.currentStep {
                        VStack(alignment: .leading, spacing: 6) {
                            Image(systemName: step.turnSymbolName)
                                .font(.system(size: 38, weight: .bold))
                                .foregroundStyle(Color(red: 43/255, green: 212/255, blue: 242/255))
                            Text(formatMeters(navi.distanceToNextTurnMeters))
                                .font(.title2.weight(.heavy).monospacedDigit())
                                .foregroundStyle(.white)
                            Text(step.instruction)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.85))
                                .lineLimit(3)
                        }
                    }
                    Spacer()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(format: "%.0f", navi.currentSpeedKph))
                            .font(.system(size: 48, weight: .heavy, design: .rounded))
                            .foregroundStyle(.white)
                            .monospacedDigit()
                        Text("km/h · 剩 \(formatMeters(navi.remainingDistanceMeters))")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                    }
                    if let v = appState.selectedVehicle {
                        HStack(spacing: 8) {
                            Text("\(v.soc)%")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(ZeehoTheme.socColor(v.soc))
                            Text("\(v.rangeKm) km")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    Button("退出仪表模式") {
                        dashboardMode = false
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.18))
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
                }
                .padding(16)
                .frame(width: 210)
                .background(Color.black.opacity(0.82))

                Spacer()
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
    }

    private var vehicleFallbackCoord: CLLocationCoordinate2D? {
        guard let v = appState.selectedVehicle, let lat = v.latitude, let lon = v.longitude else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private func formatMeters(_ meters: Int) -> String {
        if meters >= 1000 {
            return String(format: "%.1f 公里", Double(meters) / 1000.0)
        }
        return "\(max(0, meters)) 米"
    }
}
