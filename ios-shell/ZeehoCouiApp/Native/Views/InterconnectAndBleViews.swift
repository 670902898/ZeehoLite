import CoreLocation
import MapKit
import NetworkExtension
import SwiftUI
import UIKit

// MARK: - 1. 实时导航与离屏仪表投屏页（高德电动车 + Apple 地图双引擎 + 锁屏后台纯 CPU 持续更新）

struct OffscreenNavCastView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var navi = NativeNavigationManager.shared

    @State private var searchQuery = ""
    @State private var cameraPosition: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var showCastPreview = false
    @State private var showSettingsSheet = false
    @State private var dashboardMode = false
    @State private var amapKeyDraft = ""
    @State private var amapIosKeyDraft = ""
    @State private var amapFocusToken = 0
    @State private var amapFocusCoord: CLLocationCoordinate2D? = nil
    @State private var amapRecenterToken = 0
    @State private var amapResetNorthToken = 0
    @State private var amapMapRotationDeg: Double = 0
    @State private var amapFollowHeading = false
    @Environment(\.colorScheme) private var colorScheme

    @State private var isStreaming = NativeScreenCastDelegate.shared.isNavigationCastRunning()
    @State private var isVehicleLinked = NativeScreenCastDelegate.shared.isNavigationVehicleConnected()
    @State private var logs: [String] = NativeScreenCastDelegate.shared.navigationLogs()
    @State private var installedMapApps: [InstalledMapNavigator.MapAppOption] = []
    @State private var isMapMounted = false

    var body: some View {
        VStack(spacing: 0) {
            searchAndModeHeader
            interactiveMapStage
            if showCastPreview || isStreaming {
                compactCastPreviewBar
            }
            bottomActionDock
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("投屏导航")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    showCastPreview.toggle()
                } label: {
                    Image(systemName: (showCastPreview || isStreaming) ? "tv.fill" : "tv")
                        .foregroundStyle(isVehicleLinked ? Color.green : (isStreaming ? Color.orange : Color.accentColor))
                }
                .accessibilityLabel("投屏预览")

                Button {
                    amapKeyDraft = navi.amapWebKey
                    amapIosKeyDraft = navi.amapIosSdkKey
                    showSettingsSheet = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("导航与投屏设置")
            }
        }
        .onAppear {
            installedMapApps = InstalledMapNavigator.installedApps()
            syncEngineState()
            if isStreaming { showCastPreview = true }
            if let plan = navi.activePlan {
                focusCamera(on: plan)
            }
            if ProjectionSettingsStore.shared.navDefaultLandscape && navi.isNavigating {
                dashboardMode = true
            }
        }
        .onDisappear {
            navi.stopLocationUpdatesIfIdle()
        }
        .onChange(of: navi.activePlan) { _, newPlan in
            if let plan = newPlan {
                focusCamera(on: plan)
            }
        }
        .onChange(of: colorScheme) { _, _ in
            if navi.mapAppearance == .system {
                navi.pushLiveHudToCastEngine(includeRoute: false)
            }
        }
        .onChange(of: appState.appearanceMode) { _, _ in
            if navi.mapAppearance == .system {
                navi.pushLiveHudToCastEngine(includeRoute: false)
            }
        }
        .task {
            if !isMapMounted {
                try? await Task.sleep(nanoseconds: 220_000_000)
                withAnimation(.easeOut(duration: 0.16)) {
                    isMapMounted = true
                }
                navi.startLocationUpdates()
            }
            while !Task.isCancelled {
                syncEngineState()
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
        .fullScreenCover(isPresented: $dashboardMode) {
            ZLinkPhoneDashboardOverlay(
                isPresented: $dashboardMode,
                isStreaming: $isStreaming,
                isVehicleLinked: $isVehicleLinked,
                vehicleFallbackCoord: vehicleFallbackCoord,
                onToggleCast: { toggleDashboardCast() }
            )
            .environmentObject(appState)
            .preferredColorScheme(navPreferredColorScheme)
        }
        .sheet(isPresented: $showSettingsSheet) {
            navAndCastSettingsSheet
        }
    }

    // MARK: - 顶部搜索与出行方式栏

    private var searchAndModeHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Color.secondary)
                    TextField(navi.useAmapNativeMapView ? "搜索目的地（高德原生 SDK）" : (navi.hasAmapKey ? "搜索目的地（高德电动车导航）" : "搜索目的地（Apple 地图 · 可切高德原生）"), text: $searchQuery)
                        .submitLabel(.search)
                        .onSubmit {
                            hideKeyboard()
                            Task { await navi.searchPOI(keyword: searchQuery, fallbackOrigin: vehicleFallbackCoord) }
                        }
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Color.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                Button {
                    hideKeyboard()
                    Task { await navi.searchPOI(keyword: searchQuery, fallbackOrigin: vehicleFallbackCoord) }
                } label: {
                    if navi.isSearching {
                        ProgressView().controlSize(.small).frame(width: 34)
                    } else {
                        Text("搜索").font(.subheadline.weight(.semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(navi.isSearching || searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            // 双地图引擎实时切换条（方案 A：高德原生 iOS SDK + 方案 B：Apple 地图）
            HStack(spacing: 8) {
                Picker("地图引擎", selection: $navi.mapEngine) {
                    ForEach(NativeNavigationManager.MapEnginePreference.allCases) { eng in
                        Text(eng.shortTitle).tag(eng)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: navi.mapEngine) { _, newEngine in
                    AppleHaptics.selection()
                    if newEngine == .amapNative && !navi.isAmapNativeReady {
                        amapKeyDraft = navi.amapWebKey
                        amapIosKeyDraft = navi.amapIosSdkKey
                        showSettingsSheet = true
                    }
                }

                Button {
                    AppleHaptics.light()
                    navi.showTraffic.toggle()
                } label: {
                    Label("路况", systemImage: navi.showTraffic ? "car.2.fill" : "car.2")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .tint(navi.showTraffic ? .green : .secondary)
                .controlSize(.small)
            }

            HStack(spacing: 8) {
                Picker("出行方式", selection: $navi.travelMode) {
                    ForEach(NativeNavigationManager.TravelMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: navi.travelMode) { _, _ in
                    if let dest = navi.selectedPOI {
                        Task { await navi.planRoute(to: dest, fallbackOrigin: vehicleFallbackCoord) }
                    }
                }

                // 快捷按钮：有车辆坐标时可一键规划去爱车位置
                if let vCoord = vehicleFallbackCoord, navi.activePlan == nil {
                    Button {
                        let carPoi = NativeNavPOI(
                            id: "vehicle-target",
                            name: appState.selectedVehicle?.name ?? "我的爱车",
                            address: "车辆当前位置",
                            district: "",
                            latitude: vCoord.latitude,
                            longitude: vCoord.longitude,
                            distanceMeters: nil,
                            source: "vehicle"
                        )
                        Task { await navi.planRoute(to: carPoi, fallbackOrigin: vehicleFallbackCoord) }
                    } label: {
                        Label("去爱车", systemImage: "scooter")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if navi.mapEngine == .amapNative && !navi.isAmapNativeReady {
                Button {
                    amapKeyDraft = navi.amapWebKey
                    amapIosKeyDraft = navi.amapIosSdkKey
                    showSettingsSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "key.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.orange)
                        Text(AmapNativeSdkRuntime.isCompiledWithSdk
                             ? "已切至高德原生 · 填入高德 iOS SDK Key 即可启用 3D 路况与原生导航（当前暂显 Apple 地图）"
                             : "当前测试包未嵌入高德 SDK · 自动使用 Apple 地图")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
            } else if !navi.hasAmapIosKey && !navi.hasAmapKey && navi.activePlan == nil && navi.searchResults.isEmpty {
                Button {
                    amapKeyDraft = navi.amapWebKey
                    amapIosKeyDraft = navi.amapIosSdkKey
                    showSettingsSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "key.fill")
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                        Text("当前免配置使用 Apple 地图 · 点击可配置高德原生 iOS SDK 或 Web Key")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if let warn = navi.amapAuthWarning, !warn.isEmpty {
                Text(warn)
                    .font(.caption2)
                    .foregroundStyle(Color.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let err = navi.routeError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(Color.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemGroupedBackground))
    }

    // MARK: - 主交互地图 + 实时转向浮层 + 搜索下拉浮层

    private var navPreferredColorScheme: ColorScheme? {
        switch navi.mapAppearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    private var interactiveMapStage: some View {
        let mapIsDark = navi.isDarkMap(systemIsDark: colorScheme == .dark)
        return ZStack(alignment: .top) {
            if isMapMounted && navi.useAmapNativeMapView {
                AmapNativeMapRepresentable(
                    apiKey: navi.amapIosSdkKey,
                    darkStyle: mapIsDark,
                    showTraffic: navi.showTraffic,
                    isNavigating: navi.isNavigating,
                    vehicleCoord: nil,
                    vehicleTitle: "",
                    destinationCoord: navi.activePlan?.destinationCoordinate ?? navi.selectedPOI?.coordinate,
                    destinationTitle: navi.activePlan?.destinationName ?? navi.selectedPOI?.name ?? "目的地",
                    routePolyline: navi.activePlan?.fullPolyline ?? [],
                    focusCoord: amapFocusCoord ?? navi.currentGcjCoord ?? vehicleFallbackCoord,
                    focusToken: amapFocusToken,
                    heading: navi.currentHeading,
                    overviewMode: navi.castOverviewMode || (!navi.isNavigating && navi.activePlan != nil),
                    recenterToken: amapRecenterToken,
                    resetNorthToken: amapResetNorthToken,
                    onCameraStateChanged: { rotDeg, followHeading in
                        amapMapRotationDeg = rotDeg
                        amapFollowHeading = followHeading
                    },
                    onAuthError: { msg in
                        navi.amapAuthWarning = "高德 SDK 鉴权/底图异常：\(msg)（请核对 iOS Key 是否绑定当前包名 \(AmapNativeSdkRuntime.currentBundleIdentifier)）"
                    }
                )
                .transition(.opacity)
            } else if isMapMounted {
                Map(position: $cameraPosition) {
                    UserAnnotation {
                        UserBluePersonMapBadgeView(label: "我")
                    }

                    if let plan = navi.activePlan, plan.fullPolyline.count >= 2 {
                        MapPolyline(coordinates: plan.fullPolyline)
                            .stroke(Color(red: 0.16, green: 0.78, blue: 1.0), lineWidth: 6)
                        Marker(plan.destinationName, coordinate: plan.destinationCoordinate)
                            .tint(.red)
                    } else if let poi = navi.selectedPOI {
                        Marker(poi.name, coordinate: poi.coordinate)
                            .tint(.red)
                    }
                }
                .mapStyle(.standard(elevation: .realistic, showsTraffic: navi.showTraffic))
                .preferredColorScheme(navPreferredColorScheme)
                .mapControls {
                    MapUserLocationButton()
                    MapCompass()
                }
                .transition(.opacity)
            } else {
                Color(.systemGroupedBackground)
                    .overlay(ProgressView("正在准备导航地图…").font(.caption))
            }

            VStack(spacing: 8) {
                // 导航进行中：顶部醒目逐路口转向引导横幅（Z-Link 同款）
                if navi.isNavigating, let step = navi.currentStep {
                    HStack(spacing: 12) {
                        Image(systemName: step.turnSymbolName)
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(NativeNavRoutePlan.formatDistance(navi.distanceToNextTurnMeters))
                                    .font(.title3.weight(.heavy).monospacedDigit())
                                    .foregroundStyle(.white)
                                if !step.roadName.isEmpty {
                                    Text(step.roadName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.cyan)
                                        .lineLimit(1)
                                }
                            }
                            Text(step.instruction)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                } else {
                    // 非导航态：左上角精简状态胶囊（右上角完整留给定位箭头与指南针，不遮挡）
                    HStack {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isVehicleLinked ? Color.green : (isStreaming ? Color.orange : Color.blue))
                                .frame(width: 8, height: 8)
                            Text(statusPillTitle)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.primary)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())

                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
                }

                // 搜索结果下拉浮层
                if !navi.searchResults.isEmpty {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(navi.searchResults) { poi in
                                Button {
                                    hideKeyboard()
                                    Task { await navi.planRoute(to: poi, fallbackOrigin: vehicleFallbackCoord) }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "mappin.circle.fill")
                                            .foregroundStyle(Color.accentColor)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(poi.name)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(Color.primary)
                                                    .lineLimit(1)
                                                Text(poi.source == "amap-sdk" ? "高德原生" : (poi.source == "amap" ? "高德" : "Apple"))
                                                    .font(.system(size: 9, weight: .bold))
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                                    .foregroundStyle(Color.accentColor)
                                            }
                                            Text("\(poi.district) \(poi.address)".trimmingCharacters(in: .whitespaces))
                                                .font(.caption2)
                                                .foregroundStyle(Color.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if let dm = poi.distanceMeters {
                                            Text(NativeNavRoutePlan.formatDistance(dm))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(Color.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                }
                                .buttonStyle(.plain)
                                Divider().padding(.leading, 38)
                            }
                        }
                    }
                    .frame(maxHeight: 260)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
                    .padding(.horizontal, 12)
                }

                if navi.isRouting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在规划\(navi.travelMode.rawValue)路线…")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if isMapMounted && navi.useAmapNativeMapView {
                amapMapControlButtons
                    .padding(.top, navi.isNavigating ? 92 : 10)
                    .padding(.trailing, 10)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isMapMounted && !navi.isNavigating {
                Button {
                    AppleHaptics.light()
                    dashboardMode = true
                    if navi.activePlan != nil && !navi.isNavigating {
                        navi.startNavigation()
                    }
                } label: {
                    Label("手机仪表", systemImage: "gauge.with.dots.needle.67percent")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(
                            Capsule()
                                .stroke(Color.primary.opacity(0.10), lineWidth: 0.6)
                        )
                        .shadow(color: Color.black.opacity(0.12), radius: 4, y: 2)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 12)
                .padding(.bottom, 12)
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// 高德原生地图右上角定位箭头 + 指南针归北按钮（与 Apple 地图原生视觉语言对齐，避免遮挡）
    private var amapMapControlButtons: some View {
        VStack(spacing: 10) {
            Button {
                AppleHaptics.light()
                amapRecenterToken += 1
            } label: {
                Image(systemName: amapFollowHeading ? "location.north.line.fill" : "location.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.blue)
                    .frame(width: 42, height: 42)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(
                        Circle()
                            .stroke(Color.primary.opacity(0.10), lineWidth: 0.6)
                    )
                    .shadow(color: Color.black.opacity(0.14), radius: 5, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("回到当前位置并切换朝向")

            Button {
                AppleHaptics.light()
                amapResetNorthToken += 1
            } label: {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .overlay(
                            Circle()
                                .stroke(Color.primary.opacity(0.10), lineWidth: 0.6)
                        )
                        .shadow(color: Color.black.opacity(0.14), radius: 5, y: 2)

                    // 指南针正北红色尖标（随地图旋转实时指向地理正北）
                    VStack(spacing: 0) {
                        Image(systemName: "arrowtriangle.up.fill")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(Color.red)
                        Spacer()
                    }
                    .padding(.top, 4)
                    .rotationEffect(.degrees(-amapMapRotationDeg))

                    Text(Self.compassCardinalLetter(rotationDeg: amapMapRotationDeg))
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.primary)
                }
                .frame(width: 42, height: 42)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("指南针归北")
        }
    }

    private static func compassCardinalLetter(rotationDeg: Double) -> String {
        let normalized = ((rotationDeg.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
        if normalized < 45 || normalized >= 315 { return "N" }
        if normalized < 135 { return "E" }
        if normalized < 225 { return "S" }
        return "W"
    }

    // MARK: - 紧凑型仪表投屏实时预览条（可折叠，直显推送给 AE3 Pro 的 1:1 画面）

    private var compactCastPreviewBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(isVehicleLinked ? Color.green : (isStreaming ? Color.orange : Color.secondary.opacity(0.4)))
                    .frame(width: 8, height: 8)
                Text(isVehicleLinked ? "车机已连 · 锁屏超清矢量保活中" : (isStreaming ? "等待车机 Wi-Fi 接入 · 锁屏保活已就绪" : "仪表投屏预览（未推流）"))
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                if let ip = NativeMeterApps.shared.wifiAddress() {
                    Text(ip)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.secondary)
                }
                Button {
                    showCastPreview = false
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 10) {
                NativeUIViewHost {
                    NativeScreenCastDelegate.shared.navigationPreviewView
                }
                .frame(width: 176, height: 92)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 6) {
                    Picker("渲染", selection: $navi.castRenderStyle) {
                        Text("智能双模").tag(NativeNavigationManager.CastRenderStyle.auto)
                        Text("高清矢量").tag(NativeNavigationManager.CastRenderStyle.vector)
                    }
                    .pickerStyle(.segmented)

                    HStack(spacing: 6) {
                        Button {
                            AppleHaptics.light()
                            switch navi.mapAppearance {
                            case .system: navi.mapAppearance = .light
                            case .light: navi.mapAppearance = .dark
                            case .dark: navi.mapAppearance = .system
                            }
                        } label: {
                            let iconName: String = navi.mapAppearance == .light
                                ? "sun.max.fill"
                                : (navi.mapAppearance == .dark ? "moon.fill" : "circle.lefthalf.filled")
                            let tintCol: Color = navi.mapAppearance == .light ? Color.orange : Color.accentColor
                            Label(navi.mapAppearance.title, systemImage: iconName)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(tintCol)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button {
                            AppleHaptics.light()
                            navi.castOverviewMode.toggle()
                        } label: {
                            Text(navi.castOverviewMode ? "全览:开" : "全览:关")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        if let v = appState.selectedVehicle, let ssid = v.wifiSsid, !ssid.isEmpty {
                            Button {
                                joinVehicleHotspot(ssid: ssid, password: v.wifiPassword ?? "")
                            } label: {
                                Label("热点", systemImage: "wifi")
                                    .font(.caption2.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }

                    Text("锁屏后自动切纯 CPU 超采样 512px 高清矢量街图 + 静音保活，持续绘路不断流")
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(Divider(), alignment: .top)
    }

    // MARK: - 底部路线方案与一键投屏控制栏

    private var bottomActionDock: some View {
        VStack(spacing: 10) {
            if let plan = navi.activePlan {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(plan.destinationName)
                                .font(.headline.weight(.bold))
                                .lineLimit(1)
                            Text(plan.engineName)
                                .font(.system(size: 10, weight: .bold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                        }
                        Text(
                            navi.isNavigating
                                ? "剩余 \(NativeNavRoutePlan.formatDistance(navi.remainingDistanceMeters)) · 预计 \(navi.etaClockText) 到达"
                                : "\(plan.modeTitle) · 全程 \(plan.distanceText) · 约 \(plan.durationText)"
                        )
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                    }
                    Spacer()

                    Button {
                        navi.voiceEnabled.toggle()
                        appState.showToast(navi.voiceEnabled ? "已开启语音播报" : "已静音语音播报")
                    } label: {
                        Image(systemName: navi.voiceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .font(.subheadline)
                            .frame(width: 36, height: 36)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                    .buttonStyle(.plain)

                    Menu {
                        ForEach(installedMapApps) { opt in
                            Button {
                                InstalledMapNavigator.openNavigation(
                                    appId: opt.id,
                                    coordinate: plan.destinationCoordinate,
                                    destinationName: plan.destinationName
                                )
                            } label: {
                                Label("用 \(opt.title) 导航", systemImage: opt.icon)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.subheadline)
                            .frame(width: 36, height: 36)
                            .background(Color(.tertiarySystemFill), in: Circle())
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        if navi.isNavigating {
                            navi.stopNavigation()
                        } else {
                            navi.startNavigation()
                        }
                    } label: {
                        Label(navi.isNavigating ? "结束导航" : "开始语音导航", systemImage: navi.isNavigating ? "stop.fill" : "location.north.fill")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(navi.isNavigating ? Color.red : Color.blue, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    Button {
                        AppleHaptics.medium()
                        toggleDashboardCast()
                    } label: {
                        Label(isStreaming ? "停止投屏" : "投屏到仪表", systemImage: isStreaming ? "tv.slash" : "airplayvideo")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background((isStreaming ? Color.orange : Color.green).opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(isStreaming ? Color.orange : Color.green)
                    }
                    .buttonStyle(.plain)
                }

                HStack {
                    Button("清除路线") {
                        navi.clearRoute()
                    }
                    .font(.caption)
                    .foregroundStyle(Color.secondary)

                    Spacer()

                    Button {
                        dashboardMode = true
                        if !navi.isNavigating { navi.startNavigation() }
                    } label: {
                        Label("手机横屏仪表模式", systemImage: "rectangle.landscape")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                }
            } else {
                // 未选路线：简洁自由巡航投屏栏
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(navi.locationStatusText)
                            .font(.caption.weight(.semibold))
                        Text("锁屏后自动保持后台定位、语音与仪表画面更新")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                    }
                    Spacer()

                    Button {
                        AppleHaptics.medium()
                        toggleDashboardCast()
                    } label: {
                        Label(isStreaming ? "停止推流" : "巡航投屏", systemImage: isStreaming ? "stop.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isStreaming ? .red : .blue)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color(.secondarySystemGroupedBackground))
        .overlay(Divider(), alignment: .top)
    }

    // MARK: - 导航与投屏设置弹窗（高德 Web Key / 锁屏保活诊断 / 渲染模式 / 画幅 / 日志）

    private var navAndCastSettingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("默认导航地图引擎", selection: $navi.mapEngine) {
                        ForEach(NativeNavigationManager.MapEnginePreference.allCases) { eng in
                            Text(eng.fullTitle).tag(eng)
                        }
                    }

                    Toggle("实时交通路况图层（高德 / Apple 地图）", isOn: $navi.showTraffic)

                    HStack(spacing: 8) {
                        Image(systemName: AmapNativeSdkRuntime.isCompiledWithSdk ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(AmapNativeSdkRuntime.isCompiledWithSdk ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(AmapNativeSdkRuntime.isCompiledWithSdk ? "已内嵌高德原生 iOS SDK (v11.3.300)" : "当前构建未包含高德原生 SDK")
                                .font(.caption.weight(.semibold))
                            Text("当前运行包名：\(AmapNativeSdkRuntime.currentBundleIdentifier)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer(minLength: 0)
                        Button("复制包名") {
                            UIPasteboard.general.string = AmapNativeSdkRuntime.currentBundleIdentifier
                            appState.showToast("已复制当前 Bundle ID，去高德控制台粘贴绑定即可")
                        }
                        .font(.caption2.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                    TextField("粘贴高德 iOS 平台 SDK Key（3D 矢量+原生导航）", text: $amapIosKeyDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.system(.subheadline, design: .monospaced))

                    HStack {
                        Button("保存并启用高德原生") {
                            let clean = amapIosKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            navi.amapIosSdkKey = clean
                            if !clean.isEmpty {
                                navi.mapEngine = .amapNative
                                appState.showToast("高德原生 iOS SDK Key 已绑定并启用")
                            } else {
                                appState.showToast("已清空高德 iOS SDK Key")
                            }
                        }
                        .buttonStyle(.borderedProminent)

                        if !navi.amapIosSdkKey.isEmpty {
                            Button("清空", role: .destructive) {
                                amapIosKeyDraft = ""
                                navi.amapIosSdkKey = ""
                                appState.showToast("已清空高德 iOS SDK Key")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                } header: {
                    Text("双地图引擎配置（方案 A：高德原生 SDK + 方案 B：Apple 地图）")
                } footer: {
                    Text("前往高德开放平台 (lbs.amap.com) → 应用管理 → 添加「iOS 平台」Key，把上方复制的当前运行包名（Bundle ID）填进高德控制台即可。即使使用全能签重签，只要包名与高德控制台绑定一致，高德原生 3D 地图、实时路况与导航便永久有效。")
                }

                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.shield.fill")
                            .font(.title2)
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("锁屏后台持续绘路已内置启用")
                                .font(.subheadline.weight(.bold))
                            Text("锁屏后自动开启静音音频保活 + 导航级后台 GPS（状态栏蓝条）+ 纯 CPU 高德 GCJ-02 真实街道地图瓦片拼接旋转渲染 + VideoToolbox 编码器自愈，锁屏依然实时画地图且不断流。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("锁屏更新保障")
                }

                Section {
                    TextField("粘贴高德 Web 服务 API Key（可选备用）", text: $amapKeyDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.system(.subheadline, design: .monospaced))

                    HStack {
                        Button("保存 Web Key") {
                            navi.amapWebKey = amapKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            appState.showToast(navi.hasAmapKey ? "高德 Web 服务备用 Key 已保存" : "已清空高德 Web Key")
                        }
                        .buttonStyle(.bordered)

                        if !navi.amapWebKey.isEmpty {
                            Button("清空", role: .destructive) {
                                amapKeyDraft = ""
                                navi.amapWebKey = ""
                                appState.showToast("已清空高德 Web Key")
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                } header: {
                    Text("高德 Web 服务 Key（免绑定包名备用）")
                } footer: {
                    Text("即使不配置高德 iOS SDK Key，填入高德「Web 服务」Key 也能使用高德专属电动车路线规划；两者均留空时自动使用 Apple 地图。")
                }

                Section("仪表投屏画面设置") {
                    Picker("仪表渲染风格", selection: $navi.castRenderStyle) {
                        ForEach(NativeNavigationManager.CastRenderStyle.allCases) { style in
                            Text(style.detailTitle).tag(style)
                        }
                    }

                    Picker("车型仪表画幅", selection: $navi.castResolutionId) {
                        ForEach(NativeNavigationManager.resolutionProfiles) { prof in
                            Text(prof.title).tag(prof.id)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("导航地图外观")
                            .font(.subheadline)
                        Picker("导航地图外观", selection: $navi.mapAppearance) {
                            ForEach(NativeNavigationManager.NavMapAppearance.allCases) { appearance in
                                Text(appearance.title).tag(appearance)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Toggle("路线全览视角", isOn: $navi.castOverviewMode)
                    Toggle("语音转弯播报", isOn: $navi.voiceEnabled)
                    Toggle("导航默认横屏仪表", isOn: Binding(
                        get: { ProjectionSettingsStore.shared.navDefaultLandscape },
                        set: { ProjectionSettingsStore.shared.navDefaultLandscape = $0 }
                    ))

                    HStack {
                        Text("当前投屏画质")
                        Spacer()
                        Text("\(ProjectionSettingsStore.shared.qualitySummaryText) · \(ProjectionSettingsStore.shared.fpsCap) fps")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }

                    Picker("车头朝向模式", selection: $navi.castHeadingMode) {
                        Text("沿路线朝向").tag("Route")
                        Text("正北朝上").tag("North")
                        Text("手机罗盘").tag("Phone")
                    }
                    .pickerStyle(.segmented)
                }

                if !logs.isEmpty {
                    Section("推流与锁屏保活日志") {
                        ForEach(Array(logs.suffix(12).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("导航与投屏设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        let trimmedWeb = amapKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmedWeb != navi.amapWebKey {
                            navi.amapWebKey = trimmedWeb
                        }
                        let trimmedIos = amapIosKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmedIos != navi.amapIosSdkKey {
                            navi.amapIosSdkKey = trimmedIos
                        }
                        showSettingsSheet = false
                    }
                }
            }
        }
    }

    // MARK: - 辅助方法

    private var statusPillTitle: String {
        if isVehicleLinked { return "仪表已投屏 · 锁屏保活中" }
        if isStreaming { return "等待车机接入 · 锁屏保活" }
        return navi.engineBadgeText
    }

    private var vehicleFallbackCoord: CLLocationCoordinate2D? {
        guard let v = appState.selectedVehicle,
              let lat = v.latitude, let lon = v.longitude,
              lat.isFinite, lon.isFinite,
              (-85.0...85.0).contains(lat), (-180.0...180.0).contains(lon),
              (abs(lat) > 0.001 || abs(lon) > 0.001) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func syncEngineState() {
        isStreaming = NativeScreenCastDelegate.shared.isNavigationCastRunning()
        isVehicleLinked = NativeScreenCastDelegate.shared.isNavigationVehicleConnected()
        logs = NativeScreenCastDelegate.shared.navigationLogs()
    }

    private func toggleDashboardCast() {
        if isStreaming {
            navi.stopDashboardCast()
            syncEngineState()
            appState.showToast("已停止仪表投屏")
        } else {
            let ok = navi.startDashboardCast(fallbackOrigin: vehicleFallbackCoord)
            syncEngineState()
            if ok {
                showCastPreview = true
                if navi.activePlan != nil && !navi.isNavigating {
                    navi.startNavigation()
                }
                appState.showToast("仪表投屏已启动，锁屏后自动切换纯 CPU 真实路网瓦片持续绘路")
            } else {
                appState.showToast("正在获取 GPS 定位，请稍候 1 秒后重试")
            }
        }
    }

    private func focusCamera(on plan: NativeNavRoutePlan) {
        let coords = plan.fullPolyline
        guard !coords.isEmpty else { return }
        let lats = coords.map(\.latitude)
        let lons = coords.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else { return }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) * 0.5, longitude: (minLon + maxLon) * 0.5)
        let span = MKCoordinateSpan(
            latitudeDelta: min(120.0, max(0.006, (maxLat - minLat) * 1.45)),
            longitudeDelta: min(160.0, max(0.006, (maxLon - minLon) * 1.45))
        )
        amapFocusCoord = center
        amapFocusToken += 1
        withAnimation(.easeInOut(duration: 0.35)) {
            cameraPosition = .region(MKCoordinateRegion(center: center, span: span))
        }
    }

    private func joinVehicleHotspot(ssid: String, password: String) {
        let config = password.isEmpty
            ? NEHotspotConfiguration(ssid: ssid)
            : NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        config.joinOnce = false
        NEHotspotConfigurationManager.shared.apply(config) { err in
            DispatchQueue.main.async {
                if let err {
                    let ns = err as NSError
                    if ns.domain == NEHotspotConfigurationErrorDomain && ns.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                        appState.showToast("手机已连接到车机 Wi-Fi：\(ssid)")
                    } else {
                        appState.showToast("热点连接提示：\(err.localizedDescription)")
                    }
                } else {
                    appState.showToast("已请求连接车机热点 \(ssid)")
                }
            }
        }
    }
}

/// 全屏手机横屏数字仪表导航模式（自动强制横屏，支持高德原生 3D 路况与 Apple 实时路况地图，退出后自动恢复竖屏）
private struct ZLinkPhoneDashboardOverlay: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var navi = NativeNavigationManager.shared
    @Environment(\.colorScheme) private var colorScheme
    @Binding var isPresented: Bool
    @Binding var isStreaming: Bool
    @Binding var isVehicleLinked: Bool
    let vehicleFallbackCoord: CLLocationCoordinate2D?
    let onToggleCast: () -> Void

    @State private var cameraPosition: MapCameraPosition = .userLocation(fallback: .automatic)

    var body: some View {
        let isDark = navi.isDarkMap(systemIsDark: colorScheme == .dark)
        let cardBg = isDark ? Color.black.opacity(0.82) : Color(.systemBackground).opacity(0.90)
        let fgPrimary: Color = isDark ? Color.white : Color.primary
        let fgSecondary: Color = isDark ? Color.white.opacity(0.76) : Color.secondary

        ZStack {
            if navi.useAmapNativeMapView {
                AmapNativeMapRepresentable(
                    apiKey: navi.amapIosSdkKey,
                    darkStyle: isDark,
                    showTraffic: navi.showTraffic,
                    isNavigating: true,
                    vehicleCoord: nil,
                    vehicleTitle: "",
                    destinationCoord: navi.activePlan?.destinationCoordinate ?? navi.selectedPOI?.coordinate,
                    destinationTitle: navi.activePlan?.destinationName ?? navi.selectedPOI?.name ?? "目的地",
                    routePolyline: navi.activePlan?.fullPolyline ?? [],
                    focusCoord: navi.currentGcjCoord ?? vehicleFallbackCoord,
                    focusToken: 0,
                    heading: navi.currentHeading,
                    overviewMode: false,
                    onAuthError: { _ in }
                )
                .ignoresSafeArea()
            } else {
                Map(position: $cameraPosition) {
                    UserAnnotation {
                        UserBluePersonMapBadgeView(label: "")
                    }
                    if let plan = navi.activePlan, plan.fullPolyline.count >= 2 {
                        MapPolyline(coordinates: plan.fullPolyline)
                            .stroke(Color(red: 28/255, green: 229/255, blue: 162/255), lineWidth: 7)
                        Marker(plan.destinationName, coordinate: plan.destinationCoordinate)
                            .tint(.orange)
                    }
                }
                .mapStyle(.standard(elevation: .realistic, showsTraffic: navi.showTraffic))
                .ignoresSafeArea()
            }

            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    // 顶部转向引导
                    if let step = navi.currentStep {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 10) {
                                Image(systemName: step.turnSymbolName)
                                    .font(.system(size: 32, weight: .bold))
                                    .foregroundStyle(Color(red: 28/255, green: 229/255, blue: 162/255))
                                Text(NativeNavRoutePlan.formatDistance(navi.distanceToNextTurnMeters))
                                    .font(.title2.weight(.heavy).monospacedDigit())
                                    .foregroundStyle(fgPrimary)
                            }
                            if !step.roadName.isEmpty {
                                Text(step.roadName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                            }
                            Text(step.instruction)
                                .font(.caption)
                                .foregroundStyle(fgSecondary)
                                .lineLimit(2)
                        }
                    } else {
                        Text(appState.selectedVehicle?.name ?? "AE3 Pro")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(fgPrimary)
                    }

                    Spacer(minLength: 4)

                    // 实时融合车速与剩余里程
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(String(format: "%.0f", navi.effectiveDisplaySpeedKph))
                            .font(.system(size: 48, weight: .heavy, design: .rounded))
                            .foregroundStyle(fgPrimary)
                            .monospacedDigit()
                        VStack(alignment: .leading, spacing: 2) {
                            Text("km/h")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(fgSecondary)
                            Text(
                                navi.activePlan != nil
                                    ? "剩 \(NativeNavRoutePlan.formatDistance(navi.remainingDistanceMeters))"
                                    : "自由巡航"
                            )
                            .font(.caption2)
                            .foregroundStyle(fgSecondary)
                        }
                    }

                    // 电量与软件估算续航
                    let soc = appState.displaySocPercent
                    let rng = appState.displayRangeKm
                    let socColor: Color = soc <= 20 ? Color.red : (soc <= 45 ? Color.orange : Color.green)
                    let castTint: Color = isVehicleLinked ? Color.green : (isStreaming ? Color.orange : fgPrimary)
                    HStack(spacing: 10) {
                        Text("\(soc)%")
                            .font(.headline.weight(.bold).monospacedDigit())
                            .foregroundStyle(socColor)
                        Text(rng > 0 ? String(format: "%.0f km", rng) : "-- km")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Color.cyan)
                    }

                    // 快捷操作按钮
                    HStack(spacing: 8) {
                        Button {
                            navi.voiceEnabled.toggle()
                        } label: {
                            Image(systemName: navi.voiceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                                .font(.caption.weight(.bold))
                                .frame(width: 34, height: 34)
                                .background(Color.primary.opacity(isDark ? 0.16 : 0.10), in: Circle())
                                .foregroundStyle(fgPrimary)
                        }

                        Button {
                            onToggleCast()
                        } label: {
                            Image(systemName: isStreaming ? "tv.fill" : "airplayvideo")
                                .font(.caption.weight(.bold))
                                .frame(width: 34, height: 34)
                                .background(castTint.opacity(0.22), in: Circle())
                                .foregroundStyle(castTint)
                        }

                        Button("退出") {
                            AppOrientationManager.shared.unlockToPortrait()
                            isPresented = false
                        }
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.primary.opacity(isDark ? 0.18 : 0.12), in: Capsule())
                        .foregroundStyle(fgPrimary)
                    }
                }
                .padding(14)
                .frame(width: 236)
                .frame(maxHeight: .infinity)
                .background(cardBg, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .stroke(Color.primary.opacity(isDark ? 0.16 : 0.08), lineWidth: 1)
                )
                .padding(.vertical, 14)
                .padding(.leading, 14)

                Spacer()
            }
        }
        .statusBarHidden(true)
        .onAppear {
            AppOrientationManager.shared.lockLandscape()
        }
        .onDisappear {
            AppOrientationManager.shared.unlockToPortrait()
        }
    }
}

// MARK: - 2. 统一投屏中枢页（整合 CarPlay 与手机镜像 + 车机 10930 探测 + 投屏路线 + 热点一键连接）

struct UnifiedProjectionHubView: View {
    let initialMode: ProjectionSettingsStore.ProjectionMode?

    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var settings = ProjectionSettingsStore.shared

    // 车机连接探测状态
    @State private var isProbingDashboard = false
    @State private var dashboardPortReachable = false
    @State private var dashboardProbeHost = "192.168.9.1"
    @State private var dashboardProbeDetail = "正在检测车机 10930 投屏通道…"
    @State private var hasTriggeredAutoStart = false

    // CarPlay 实时状态
    @State private var carPlayPhase = NativeCarPlayDelegate.shared.currentPhaseRaw
    @State private var carPlayDetail = NativeCarPlayDelegate.shared.currentStatusDetail
    @State private var carPlayRunning = NativeCarPlayDelegate.shared.isRunning
    @State private var carPlayDashboardLinked = NativeCarPlayDelegate.shared.isDashboardLinked
    @State private var carPlayDashboardDetail = "待机（启动后自动与车机 10930 握手）"
    @State private var carPlayLogs: [String] = []
    @State private var isCarPlayFullscreen = false

    // 手机镜像实时状态
    @State private var mirrorState: ScreenCastBridgeState = ScreenCastBridge.shared.status()
    @State private var mirrorHasFrame: Bool = ScreenCastBridge.shared.hasPreviewFrame()
    @State private var mirrorLogs: [String] = ScreenCastBridge.shared.recentBroadcastLogs()

    // 车机热点与诊断折叠
    @State private var ssid = ""
    @State private var wifiPassword = ""
    @State private var showPasswordPlain = true
    @State private var currentSystemWifiSsid = ""
    @State private var currentWifiIp = ""
    @State private var showAdvancedAndLogs = false

    private var vehicleWifiSyncKey: String {
        "\(appState.selectedVehicle?.vinNo ?? "")|\(appState.selectedVehicle?.wifiSsid ?? "")|\(appState.selectedVehicle?.wifiPassword ?? "")"
    }

    private var isActiveStreaming: Bool {
        if settings.mode == .carPlay {
            return carPlayRunning
        }
        return mirrorState == .active || mirrorState == .starting || mirrorState == .paused
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                heroStatusHeader
                vehicleConnectionCard
                projectionModeCard
                projectionActionCard
                quickSettingsCard
                vehicleHotspotCard
                advancedDiagnosticsCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 28)
        }
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle("投屏")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $isCarPlayFullscreen) {
            CarPlayFullscreenTouchView(isPresented: $isCarPlayFullscreen)
        }
        .onAppear {
            if let initialMode {
                settings.mode = initialMode
            }
            if settings.mode == .screenMirror {
                ScreenCastBridge.shared.releaseHostPxcPortsIfNeeded()
            }
            syncCarPlayCallbacks()
            refreshLocalSnapshots()
            applyVehicleCloudWifiIfAvailable()
        }
        .onChange(of: settings.mode) { _, newMode in
            AppleHaptics.selection()
            if newMode == .screenMirror {
                ScreenCastBridge.shared.releaseHostPxcPortsIfNeeded()
            }
        }
        .onChange(of: settings.carPlayRoute) { _, _ in
            AppleHaptics.selection()
        }
        .onChange(of: vehicleWifiSyncKey) { _, _ in
            applyVehicleCloudWifiIfAvailable()
        }
        .task {
            try? await Task.sleep(nanoseconds: 180_000_000)
            await autoDetectWifiCredentials(forceRefreshCloud: (appState.selectedVehicle?.wifiSsid ?? "").isEmpty)
            await probeVehicleConnection(allowAutoStart: true)
            while !Task.isCancelled {
                refreshLocalSnapshots()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // MARK: - 顶部状态 Hero

    private var heroStatusHeader: some View {
        VStack(spacing: 8) {
            Image(systemName: heroIconName)
                .font(.system(size: 46, weight: .regular))
                .foregroundStyle(heroIconColor)
                .padding(.top, 6)

            Text(heroTitle)
                .font(.title2.weight(.bold))
                .foregroundStyle(Color.primary)

            Text(heroSubtitle)
                .font(.subheadline)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
    }

    private var heroIconName: String {
        if settings.mode == .carPlay {
            if carPlayDashboardLinked { return "checkmark.circle.fill" }
            if carPlayRunning { return "dot.radiowaves.left.and.right" }
            if carPlayPhase == "Failed" { return "exclamationmark.triangle.fill" }
            return "airplayvideo"
        }
        if mirrorState == .active { return "checkmark.circle.fill" }
        if mirrorState == .starting { return "dot.radiowaves.left.and.right" }
        if mirrorState == .failed { return "exclamationmark.triangle.fill" }
        return "airplayvideo"
    }

    private var heroIconColor: Color {
        if settings.mode == .carPlay {
            if carPlayDashboardLinked { return .green }
            if carPlayRunning { return .blue }
            if carPlayPhase == "Failed" { return .red }
            return Color.secondary
        }
        if mirrorState == .active { return .green }
        if mirrorState == .starting { return .blue }
        if mirrorState == .failed { return .red }
        return Color.secondary
    }

    private var heroTitle: String {
        if settings.mode == .carPlay {
            if carPlayDashboardLinked { return "CarPlay 投屏中" }
            if carPlayRunning {
                return settings.localPreviewOnly ? "本机预览中" : "正在连接 CarPlay…"
            }
            if carPlayPhase == "Failed" { return "CarPlay 未能启动" }
            return "还没开始"
        }
        switch mirrorState {
        case .active: return "镜像投屏中"
        case .starting: return "正在启动镜像…"
        case .paused: return "镜像已暂停"
        case .failed: return "镜像连接异常"
        default: return "还没开始"
        }
    }

    private var heroSubtitle: String {
        if settings.mode == .carPlay {
            if carPlayRunning || carPlayPhase == "Failed" {
                return carPlayDetail
            }
            return settings.localPreviewOnly
                ? "当前已开启「本机预览」调试模式，仅拉起手机内 CarPlay 预览"
                : "点下面的「开始投屏」，仪表上就会出画面"
        }
        if mirrorState == .active {
            return "正在以 \(settings.bitrateTier.mbpsText) Mbps · \(settings.fpsCap) fps 实时推送手机屏幕"
        }
        return "点下面的「开始镜像投屏」，把手机任意画面实时推送到仪表"
    }

    // MARK: - 车机连接卡片

    private var vehicleConnectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("车机连接")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button {
                    AppleHaptics.light()
                    Task { await probeVehicleConnection(allowAutoStart: false) }
                } label: {
                    if isProbingDashboard {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("重新检测")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .buttonStyle(.plain)
                .disabled(isProbingDashboard)
            }

            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(dashboardPortReachable || carPlayDashboardLinked ? Color.green : Color.orange)
                    .frame(width: 9, height: 9)
                    .padding(.top, 5)

                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        carPlayDashboardLinked
                            ? "仪表 10930 已连接投屏"
                            : (dashboardPortReachable ? "车机已就绪，可直接投屏" : "现在还连不上车机")
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)

                    Text(carPlayDashboardLinked ? carPlayDashboardDetail : dashboardProbeDetail)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            if !ssid.isEmpty {
                Text("要连的热点：\(ssid)（云端下发）· 密码在下面")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            } else if !currentWifiIp.isEmpty {
                Text("当前局域网 IP：\(currentWifiIp) · 目标网关 \(dashboardProbeHost)")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 投屏方式 & 投屏路线

    private var projectionModeCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("投屏方式")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.secondary)

                Picker("投屏方式", selection: $settings.mode) {
                    ForEach(ProjectionSettingsStore.ProjectionMode.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)

                Text(
                    settings.mode == .carPlay
                        ? "车机作为 CarPlay 屏幕显示 iPhone 的 CarPlay 会话；导航请使用 CarPlay 内置地图，App 里的离屏导航不走这里。"
                        : "把手机整个屏幕画面直接镜像投射到 6.2 寸仪表，支持任意 App 与视频；内置帧率节流与稳态码率，避免高速画面拖影。"
                )
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if settings.mode == .carPlay {
                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Text("投屏路线")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.secondary)

                    Picker("投屏路线", selection: $settings.carPlayRoute) {
                        ForEach(ProjectionSettingsStore.CarPlayVideoRoute.allCases) { r in
                            Text(r.title).tag(r)
                        }
                    }
                    .pickerStyle(.segmented)

                    Text(settings.carPlayRoute.summary)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Text("仅作用于 CarPlay：决定前台、锁屏与切后台时的画面链路。手机镜像和投屏导航不走这条路。")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary.opacity(0.85))
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 实时预览与启动/停止按钮

    private var projectionActionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if settings.mode == .carPlay {
                if carPlayRunning {
                    ZStack(alignment: .topTrailing) {
                        if !isCarPlayFullscreen {
                            NativeUIViewHost {
                                NativeCarPlayDelegate.shared.previewView
                            }
                            .frame(height: 214)
                            .background(Color.black)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        } else {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color.black)
                                .frame(height: 214)
                                .overlay(
                                    Text("全屏触控操控中…")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.75))
                                )
                        }

                        Button {
                            AppleHaptics.light()
                            isCarPlayFullscreen = true
                        } label: {
                            Label("全屏触控", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .padding(10)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            carPlayQuickButton(.home)
                            carPlayQuickButton(.back)
                            carPlayQuickButton(.knobPrevious)
                            carPlayQuickButton(.select)
                            carPlayQuickButton(.knobNext)
                            carPlayQuickButton(.playPause)
                            carPlayQuickButton(.siri)
                        }
                    }

                    Button(role: .destructive) {
                        AppleHaptics.medium()
                        _ = NativeCarPlayDelegate.shared.stop()
                        refreshLocalSnapshots()
                    } label: {
                        Label("停止投屏", systemImage: "stop.circle.fill")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                } else {
                    Button {
                        AppleHaptics.medium()
                        startCarPlaySession()
                    } label: {
                        Label(
                            settings.localPreviewOnly ? "开始本机预览（不连仪表）" : "开始投屏",
                            systemImage: "play.circle.fill"
                        )
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                }

                // 正在握手或失败时直接展示最近 6 条实时诊断日志，不再藏在折叠抽屉里
                if !carPlayLogs.isEmpty && (carPlayRunning || carPlayPhase == "Failed") {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("CarPlay 实时握手诊断")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(carPlayPhase == "Failed" ? Color.red : Color.secondary)
                        ForEach(Array(carPlayLogs.suffix(6).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            } else {
                if mirrorHasFrame {
                    NativeUIViewHost {
                        ScreenCastBridge.shared.makePreviewView()
                    }
                    .frame(height: 196)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }

                NativeUIViewHost {
                    ScreenCastBridge.shared.makePickerView()
                }
                .frame(height: 52)

                if mirrorState == .active || mirrorState == .starting || mirrorState == .paused {
                    Button(role: .destructive) {
                        AppleHaptics.medium()
                        _ = ScreenCastBridge.shared.stop()
                        refreshLocalSnapshots()
                    } label: {
                        Label("停止镜像投屏", systemImage: "stop.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.bordered)
                }

                if !mirrorLogs.isEmpty && (mirrorState == .starting || mirrorState == .failed) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("镜像投屏实时诊断")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(mirrorState == .failed ? Color.red : Color.secondary)
                        ForEach(Array(mirrorLogs.suffix(5).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 画质 & CarPlay 高级设置入口

    private var quickSettingsCard: some View {
        VStack(spacing: 0) {
            NavigationLink(value: NativeRoute.projectionQuality) {
                HStack(spacing: 12) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("画质")
                            .font(.body)
                            .foregroundStyle(Color.primary)
                        Text("投屏与导航共用码率与帧率上限")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Text("\(settings.bitrateTier.title) · \(settings.bitrateTier.mbpsText)M · \(settings.fpsCap)fps")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            .buttonStyle(.plain)

            Divider().padding(.leading, 58)

            NavigationLink(value: NativeRoute.carPlaySettings) {
                HStack(spacing: 12) {
                    Image(systemName: "car.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Color.indigo, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("CarPlay 设置")
                            .font(.body)
                            .foregroundStyle(Color.primary)
                        Text("自动投屏 · AE3 Pro 车把按键 · 画面缓冲自适应")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Text(settings.adaptiveBufferEnabled ? "自适应 \(settings.adaptedBufferDepth) 帧" : "固定 \(settings.adaptedBufferDepth) 帧")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            .buttonStyle(.plain)
        }
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 车机热点卡片

    private var vehicleHotspotCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("车机热点")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if !currentSystemWifiSsid.isEmpty {
                    Text("当前 Wi-Fi：\(currentSystemWifiSsid)")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
            }

            // Wi-Fi 名称行（点击复制）
            Button {
                guard !ssid.isEmpty else { return }
                AppleHaptics.light()
                UIPasteboard.general.string = ssid
                appState.showToast("已复制热点名称：\(ssid)")
            } label: {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Wi-Fi 名称")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                        Text(ssid.isEmpty ? "暂未获取到热点名称" : ssid)
                            .font(.title3.weight(.bold).monospaced())
                            .foregroundStyle(Color.primary)
                    }
                    Spacer()
                    Text("点一下复制")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
            .buttonStyle(.plain)

            Divider()

            // 密码行（点击复制）
            HStack(alignment: .center, spacing: 8) {
                Button {
                    guard !wifiPassword.isEmpty else { return }
                    AppleHaptics.light()
                    UIPasteboard.general.string = wifiPassword
                    appState.showToast("已复制热点密码")
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("密码")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                        Text(
                            wifiPassword.isEmpty
                                ? "暂未获取到密码"
                                : (showPasswordPlain ? wifiPassword : String(repeating: "•", count: max(6, wifiPassword.count)))
                        )
                        .font(.title3.weight(.bold).monospaced())
                        .foregroundStyle(Color.primary)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    showPasswordPlain.toggle()
                } label: {
                    Image(systemName: showPasswordPlain ? "eye.slash" : "eye")
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)

                Text("车机重启后可能变")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            HStack(spacing: 10) {
                if !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button {
                        AppleHaptics.light()
                        joinVehicleHotspot(
                            ssid: ssid.trimmingCharacters(in: .whitespacesAndNewlines),
                            password: wifiPassword.trimmingCharacters(in: .whitespacesAndNewlines)
                        )
                    } label: {
                        Label("一键连热点", systemImage: "wifi")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button {
                    AppleHaptics.light()
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("打开无线局域网", systemImage: "gear")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 折叠诊断日志与手动热点编辑

    private var advancedDiagnosticsCard: some View {
        DisclosureGroup(isExpanded: $showAdvancedAndLogs) {
            VStack(alignment: .leading, spacing: 10) {
                TextField("手动输入或覆盖车机 Wi-Fi 名称", text: $ssid)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .padding(10)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))

                TextField("手动输入或覆盖车机 Wi-Fi 密码", text: $wifiPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .padding(10)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))

                HStack(spacing: 10) {
                    Button("保存热点凭证") {
                        let s = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
                        let p = wifiPassword.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty && !p.isEmpty {
                            _ = NativeCarPlayDelegate.shared.saveWifiPassword(ssid: s, password: p)
                            appState.showToast("已保存热点凭证到钥匙串")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button("刷新云端热点") {
                        Task { await autoDetectWifiCredentials(forceRefreshCloud: true) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                let activeLogs = settings.mode == .carPlay ? carPlayLogs : mirrorLogs
                if !activeLogs.isEmpty {
                    Divider()
                    Text(settings.mode == .carPlay ? "CarPlay 握手与推流日志（最近 12 条）" : "镜像投屏实时日志（最近 12 条）")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                    ForEach(Array(activeLogs.suffix(12).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, 10)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .foregroundStyle(Color.secondary)
                Text("手动热点配置与实时诊断日志")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.primary)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: - 操作与状态同步

    private func carPlayQuickButton(_ control: CarPlayControl) -> some View {
        Button {
            AppleHaptics.rigid()
            NativeCarPlayDelegate.shared.press(control)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: control.symbol)
                    .font(.caption)
                Text(control.title)
                    .font(.caption2.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.tertiarySystemFill), in: Capsule())
            .foregroundStyle(Color.primary)
        }
        .buttonStyle(.plain)
    }

    private func startCarPlaySession() {
        let cleanSsid = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPwd = wifiPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanSsid.isEmpty && !cleanPwd.isEmpty {
            _ = NativeCarPlayDelegate.shared.saveWifiPassword(ssid: cleanSsid, password: cleanPwd)
        }
        let density = settings.carPlayDensity
        let ok = NativeCarPlayDelegate.shared.start(options: [
            "fps": "\(max(30, settings.fpsCap))",
            "codec": "h264",
            "ssid": cleanSsid,
            "password": cleanPwd,
            "width": "\(density.pixelWidth)",
            "height": "\(density.pixelHeight)",
            "widthPhysicalMM": "\(density.widthPhysicalMM)",
            "dashboardWidth": "1024",
            "dashboardHeight": "600",
            "castToDashboard": settings.localPreviewOnly ? "false" : "true",
        ])
        refreshLocalSnapshots()
        if !ok {
            appState.showToast("启动失败：请检查热点连接或证书配置")
        }
    }

    private func syncCarPlayCallbacks() {
        NativeCarPlayDelegate.shared.onState = { phase, msg in
            DispatchQueue.main.async {
                carPlayPhase = phase
                carPlayDetail = msg
                carPlayRunning = NativeCarPlayDelegate.shared.isRunning
            }
        }
        NativeCarPlayDelegate.shared.onDashboardState = { linked, detail in
            DispatchQueue.main.async {
                carPlayDashboardLinked = linked
                carPlayDashboardDetail = detail
            }
        }
        NativeCarPlayDelegate.shared.onLog = { line in
            DispatchQueue.main.async {
                carPlayLogs.append(line)
                if carPlayLogs.count > 40 { carPlayLogs.removeFirst(carPlayLogs.count - 40) }
            }
        }
    }

    private func refreshLocalSnapshots() {
        carPlayPhase = NativeCarPlayDelegate.shared.currentPhaseRaw
        carPlayDetail = NativeCarPlayDelegate.shared.currentStatusDetail
        carPlayRunning = NativeCarPlayDelegate.shared.isRunning
        carPlayDashboardLinked = NativeCarPlayDelegate.shared.isDashboardLinked
        mirrorState = ScreenCastBridge.shared.status()
        mirrorHasFrame = ScreenCastBridge.shared.hasPreviewFrame()
        mirrorLogs = ScreenCastBridge.shared.recentBroadcastLogs()
        currentWifiIp = ReceiverConfiguration.wifiIPv4Address() ?? NativeMeterApps.shared.wifiAddress() ?? ""
    }

    private func probeVehicleConnection(allowAutoStart: Bool) async {
        guard !isProbingDashboard else { return }
        isProbingDashboard = true
        let res = await ZeehoCastNetHelper.probeDashboardPort10930(overrideIP: nil)
        dashboardPortReachable = res.reachable
        dashboardProbeHost = res.host
        dashboardProbeDetail = res.detail
        isProbingDashboard = false

        if allowAutoStart && res.reachable && settings.autoStartOnVehicleWifi
            && settings.mode == .carPlay && !NativeCarPlayDelegate.shared.isRunning
            && !hasTriggeredAutoStart {
            hasTriggeredAutoStart = true
            startCarPlaySession()
            appState.showToast("已检测到车机在线，自动开始 CarPlay 投屏")
        }
    }

    private func applyVehicleCloudWifiIfAvailable() {
        guard let v = appState.selectedVehicle else { return }
        if let vSsid = v.wifiSsid, !vSsid.isEmpty {
            ssid = vSsid
            if let vPwd = v.wifiPassword, !vPwd.isEmpty {
                wifiPassword = vPwd
                _ = NativeCarPlayDelegate.shared.saveWifiPassword(ssid: vSsid, password: vPwd)
            } else {
                let saved = NativeCarPlayDelegate.shared.wifiPassword(ssid: vSsid)
                if !saved.isEmpty {
                    wifiPassword = saved
                }
            }
        }
    }

    private func autoDetectWifiCredentials(forceRefreshCloud: Bool) async {
        currentWifiIp = ReceiverConfiguration.wifiIPv4Address() ?? NativeMeterApps.shared.wifiAddress() ?? ""
        if forceRefreshCloud {
            await appState.refreshCurrentVehicleDetail(silent: true)
        }
        applyVehicleCloudWifiIfAvailable()
        let sysSsid = await fetchCurrentSystemWifiSsid()
        currentSystemWifiSsid = sysSsid
        if ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !sysSsid.isEmpty {
            ssid = sysSsid
            let saved = NativeCarPlayDelegate.shared.wifiPassword(ssid: sysSsid)
            if !saved.isEmpty {
                wifiPassword = saved
            }
        } else if !ssid.isEmpty && wifiPassword.isEmpty {
            let saved = NativeCarPlayDelegate.shared.wifiPassword(ssid: ssid)
            if !saved.isEmpty {
                wifiPassword = saved
            }
        }
    }

    private func fetchCurrentSystemWifiSsid() async -> String {
        await withCheckedContinuation { cont in
            NEHotspotNetwork.fetchCurrent { network in
                cont.resume(returning: network?.ssid ?? "")
            }
        }
    }

    private func joinVehicleHotspot(ssid: String, password: String) {
        let config = password.isEmpty
            ? NEHotspotConfiguration(ssid: ssid)
            : NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        config.joinOnce = false
        NEHotspotConfigurationManager.shared.apply(config) { err in
            DispatchQueue.main.async {
                if let err {
                    let ns = err as NSError
                    if ns.domain == NEHotspotConfigurationErrorDomain && ns.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                        appState.showToast("手机已连接到车机热点：\(ssid)")
                        currentSystemWifiSsid = ssid
                        Task { await probeVehicleConnection(allowAutoStart: false) }
                    } else {
                        appState.showToast("连接车机热点提示：\(err.localizedDescription)")
                    }
                } else {
                    appState.showToast("已连接到车机热点：\(ssid)")
                    currentSystemWifiSsid = ssid
                    Task { await probeVehicleConnection(allowAutoStart: false) }
                }
            }
        }
    }
}

// MARK: - 2B. 统一画质设置页（CarPlay 重编码 · 手机镜像 · 投屏导航共用 5 档码率与 20~60 fps 帧率上限）

struct ProjectionQualitySettingsView: View {
    @ObservedObject private var settings = ProjectionSettingsStore.shared

    private var bitrateIndexBinding: Binding<Double> {
        Binding(
            get: { Double(settings.bitrateTier.rawValue) },
            set: { val in
                let idx = max(0, min(ProjectionSettingsStore.BitrateTier.allCases.count - 1, Int(val.rounded())))
                if let tier = ProjectionSettingsStore.BitrateTier(rawValue: idx), tier != settings.bitrateTier {
                    AppleHaptics.selection()
                    settings.bitrateTier = tier
                }
            }
        )
    }

    private var fpsIndexBinding: Binding<Double> {
        Binding(
            get: {
                Double(ProjectionSettingsStore.supportedFpsCaps.firstIndex(of: settings.fpsCap) ?? 2)
            },
            set: { val in
                let arr = ProjectionSettingsStore.supportedFpsCaps
                let idx = max(0, min(arr.count - 1, Int(val.rounded())))
                let target = arr[idx]
                if target != settings.fpsCap {
                    AppleHaptics.selection()
                    settings.fpsCap = target
                }
            }
        )
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                bitrateControlCard
                fpsCapControlCard
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle("画质")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var bitrateControlCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(settings.bitrateTier.mbpsText)
                        .font(.system(size: 46, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    Text("Mbps")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Text(settings.bitrateTier.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
            }

            Text(settings.bitrateTier.note)
                .font(.subheadline)
                .foregroundStyle(Color.secondary)

            Slider(value: bitrateIndexBinding, in: 0...4, step: 1)
                .tint(Color.accentColor)

            HStack {
                ForEach(ProjectionSettingsStore.BitrateTier.allCases) { tier in
                    Button {
                        AppleHaptics.selection()
                        settings.bitrateTier = tier
                    } label: {
                        Text(tier.title)
                            .font(.caption.weight(settings.bitrateTier == tier ? .bold : .regular))
                            .foregroundStyle(settings.bitrateTier == tier ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("每像素每帧")
                        .font(.subheadline.weight(.medium))
                    Text(bppQualityDescription)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Text(String(format: "%.3f bit", settings.bitsPerPixelPerFrame))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            }

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("相对实测基准")
                        .font(.subheadline.weight(.medium))
                    Text("1.75 Mbps 为车机硬解稳态基准码率")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                Text(String(format: "%.1f×", settings.relativeToBaseline))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("影响哪几路")
                    .font(.subheadline.weight(.medium))
                Text("CarPlay 重编码、手机镜像与投屏导航共用这一档。若 CarPlay 选「自动」且锁屏时自动改走直通，锁屏期间码流由 iPhone 原生控制，此处滑块仅在重编码期间生效。")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var fpsCapControlCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("帧率上限")
                    .font(.headline)
                Spacer()
                Text("\(settings.fpsCap) fps")
                    .font(.headline.monospacedDigit())
                    .foregroundStyle(Color.primary)
            }

            Slider(value: fpsIndexBinding, in: 0...5, step: 1)
                .tint(Color.accentColor)

            HStack {
                ForEach(ProjectionSettingsStore.supportedFpsCaps, id: \.self) { fps in
                    Button {
                        AppleHaptics.selection()
                        settings.fpsCap = fps
                    } label: {
                        Text("\(fps)")
                            .font(.caption.monospacedDigit().weight(settings.fpsCap == fps ? .bold : .regular))
                            .foregroundStyle(settings.fpsCap == fps ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("手机镜像、CarPlay 重编码与投屏导航共用这个上限。")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.primary)

                Text("30 fps 是默认推荐档，兼顾丝滑度与车机硬解稳态。往下调（20 / 25 fps）更省电，同等码率下每帧分配到的比特更多，静止界面文字更锐利；往上调（40~60 fps）若仪表出现拖影、花屏或发热加重，退回 30 fps 即可。")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("低于 30 fps 时，CarPlay 协议仍按 30 fps 与 iPhone 协商，由推流桥接侧按设定上限节流发送，避免协商失败。")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("改完后重新点击一次「开始投屏」即写入编码器生效。")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(18)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var bppQualityDescription: String {
        let bpp = settings.bitsPerPixelPerFrame
        if bpp < 0.075 { return "省电压缩档，快速画面可能略有压缩痕迹" }
        if bpp < 0.125 { return "车机标准清晰度，文字清楚、帧率稳定" }
        if bpp < 0.185 { return "高清锐利，小字与地图路名清晰易读" }
        return "极高比特密度，画质细腻，需良好 Wi-Fi 信号"
    }
}

// MARK: - 2C. CarPlay 高级设置页（上车自动投屏 · AE3 Pro 车把按键 · 画面缓冲自适应 · 本机预览）

struct CarPlayAdvancedSettingsView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var settings = ProjectionSettingsStore.shared
    @State private var keyMap = ZeehoHandlebarKeyMap.load()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                displayDensityCard
                autoStartCard
                handlebarSectionCard
                adaptiveBufferCard
                localPreviewDebugCard
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle("CarPlay 设置")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: keyMap) { _, newVal in
            NativeCarPlayDelegate.shared.updateHandlebarKeyMap(newVal)
        }
    }

    private var displayDensityCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("画面布局密度")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text("\(settings.carPlayDensity.pixelWidth)×\(settings.carPlayDensity.pixelHeight)")
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .foregroundStyle(Color.secondary)
            }

            Picker("画面布局密度", selection: $settings.carPlayDensity) {
                ForEach(ProjectionSettingsStore.CarPlayDisplayDensity.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: settings.carPlayDensity) { _, _ in
                AppleHaptics.selection()
            }

            Text(settings.carPlayDensity.summary)
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("切换后重新点击「开始投屏」即生效；仪表端固定全屏输出 1024×600，绝不出现黑边或拉伸。")
                .font(.caption2)
                .foregroundStyle(Color.secondary.opacity(0.85))
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var autoStartCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("自动")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.secondary)

            Toggle(isOn: $settings.autoStartOnVehicleWifi) {
                HStack(spacing: 12) {
                    Image(systemName: "wifi.circle.fill")
                        .font(.title2)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("上车自动投屏")
                            .font(.body.weight(.medium))
                        Text("手机连上车机热点且 10930 在线时，打开投屏页自动拉起")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var handlebarSectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("车把按键")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text("AE3 Pro")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .foregroundStyle(Color.secondary)
            }

            Picker("车把按键模式", selection: $settings.handlebarMode) {
                ForEach(ProjectionSettingsStore.CarPlayHandlebarMode.allCases) { m in
                    Text(m.title).tag(m)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: settings.handlebarMode) { _, _ in
                AppleHaptics.selection()
            }

            Text(settings.handlebarMode.summary)
                .font(.caption)
                .foregroundStyle(Color.secondary)

            if settings.handlebarMode == .carPlay {
                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AE3 Pro 左车把 6 键自定义映射")
                            .font(.subheadline.weight(.semibold))
                        Text("OK / BACK + 四向独立方向键 ▲▼◀▶（点击图示可试按）")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Button("恢复默认") {
                        AppleHaptics.light()
                        keyMap = .defaults
                        NativeCarPlayDelegate.shared.updateHandlebarKeyMap(keyMap)
                        appState.showToast("已恢复 AE3 Pro 默认车把按键映射")
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                ae3ProHandlebarDiagram

                Divider()
                handlebarKeyPickerRow("OK 确认键 · 短按", selection: $keyMap.okShort)
                handlebarKeyPickerRow("OK 确认键 · 双击", selection: $keyMap.okDouble)
                handlebarKeyPickerRow("OK 确认键 · 长按", selection: $keyMap.okLong)
                Divider()
                handlebarKeyPickerRow("BACK 返回键 · 短按", selection: $keyMap.backShort)
                handlebarKeyPickerRow("BACK 返回键 · 长按", selection: $keyMap.backLong)
                Divider()
                handlebarKeyPickerRow("▲ 上键（支持长按连发）", selection: $keyMap.upAction)
                handlebarKeyPickerRow("▼ 下键（支持长按连发）", selection: $keyMap.downAction)
                handlebarKeyPickerRow("◀ 左键", selection: $keyMap.leftAction)
                handlebarKeyPickerRow("▶ 右键", selection: $keyMap.rightAction)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var adaptiveBufferCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("画面缓冲")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.secondary)

            Toggle(isOn: $settings.adaptiveBufferEnabled) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "rectangle.stack.fill")
                        .font(.title3)
                        .foregroundStyle(Color.blue)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("自适应")
                            .font(.body.weight(.medium))
                        Text("锁屏或网络波动引起跳帧、花屏时自动加深缓冲深度，当前场次立刻生效；整场稳定后逐步收窄，学到的深度长期记住。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Divider()

            HStack {
                Text("已适配 \(settings.adaptedBufferDepth) 帧 · 学过 \(settings.learnedSessions) 场")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button("重置学到的深度") {
                    AppleHaptics.light()
                    settings.resetAdaptiveBuffer()
                    appState.showToast("已重置画面缓冲深度为默认 12 帧")
                }
                .font(.caption.weight(.semibold))
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var localPreviewDebugCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("调试")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.secondary)

            Toggle(isOn: $settings.localPreviewOnly) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "iphone.radiowaves.left.and.right")
                        .font(.title3)
                        .foregroundStyle(Color.orange)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("本机预览")
                            .font(.body.weight(.medium))
                        Text("只拉起「iPhone → 手机预览」这半段，不连接仪表、不判断车机网段；测完请关掉。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Divider()

            Button {
                AppleHaptics.medium()
                _ = NativeCarPlayDelegate.shared.stop()
                SameDeviceProbe.resetAccessoryIdentity()
                appState.showToast("已重置 CarPlay 配件身份与恢复缓存，请重新点「开始投屏」")
            } label: {
                HStack {
                    Label("重置 CarPlay 配件身份", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("解除卡死缓存")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.orange)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var ae3ProHandlebarDiagram: some View {
        HStack(spacing: 14) {
            VStack(spacing: 10) {
                ae3ProDiagramKeyButton(
                    keyTitle: "OK",
                    actionLabel: keyMap.okShort.shortLabel,
                    accent: .green,
                    action: keyMap.okShort
                )
                ae3ProDiagramKeyButton(
                    keyTitle: "BACK",
                    actionLabel: keyMap.backShort.shortLabel,
                    accent: .orange,
                    action: keyMap.backShort
                )
            }
            .frame(width: 82)

            VStack(spacing: 8) {
                ae3ProDiagramKeyButton(
                    keyTitle: "▲",
                    actionLabel: keyMap.upAction.shortLabel,
                    accent: .primary,
                    action: keyMap.upAction
                )
                .frame(width: 88)

                HStack(spacing: 10) {
                    ae3ProDiagramKeyButton(
                        keyTitle: "◀",
                        actionLabel: keyMap.leftAction.shortLabel,
                        accent: .blue,
                        action: keyMap.leftAction
                    )
                    ae3ProDiagramKeyButton(
                        keyTitle: "▶",
                        actionLabel: keyMap.rightAction.shortLabel,
                        accent: .blue,
                        action: keyMap.rightAction
                    )
                }

                ae3ProDiagramKeyButton(
                    keyTitle: "▼",
                    actionLabel: keyMap.downAction.shortLabel,
                    accent: .primary,
                    action: keyMap.downAction
                )
                .frame(width: 88)
            }
            .frame(maxWidth: .infinity)
        }
        .padding(12)
        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func ae3ProDiagramKeyButton(
        keyTitle: String,
        actionLabel: String,
        accent: Color,
        action: ZeehoHandlebarButtonAction
    ) -> some View {
        Button {
            AppleHaptics.rigid()
            if let ctrl = action.control {
                NativeCarPlayDelegate.shared.press(ctrl)
            }
        } label: {
            VStack(spacing: 2) {
                Text(keyTitle)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(accent)
                Text(actionLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .padding(.horizontal, 6)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(accent.opacity(0.28), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func handlebarKeyPickerRow(_ title: String, selection: Binding<ZeehoHandlebarButtonAction>) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
            Spacer()
            Picker(title, selection: selection) {
                ForEach(ZeehoHandlebarButtonAction.allCases) { act in
                    Text(act.title).tag(act)
                }
            }
            .labelsHidden()
        }
    }
}

/// CarPlay 全屏无滚动干扰多点触控视图（横竖屏皆可顺滑点击、拖拽、双指缩放地图）
private struct CarPlayFullscreenTouchView: View {
    @Binding var isPresented: Bool
    @State private var showControls = true

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            NativeUIViewHost {
                NativeCarPlayDelegate.shared.previewView
            }
            .ignoresSafeArea()

            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 8) {
                    if showControls {
                        fullscreenKeyButton(.home)
                        fullscreenKeyButton(.back)
                        fullscreenKeyButton(.select)
                        fullscreenKeyButton(.playPause)
                        fullscreenKeyButton(.siri)
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showControls.toggle()
                        }
                    } label: {
                        Image(systemName: showControls ? "chevron.right.circle.fill" : "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .frame(width: 34, height: 34)
                            .background(.ultraThinMaterial, in: Circle())
                            .foregroundStyle(.white)
                    }

                    Button {
                        AppOrientationManager.shared.unlockToPortrait()
                        isPresented = false
                    } label: {
                        Label("退出", systemImage: "xmark")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
            }
            .padding(.top, 12)
            .padding(.trailing, 14)
        }
        .statusBarHidden(true)
        .onAppear {
            AppOrientationManager.shared.lockLandscape()
        }
        .onDisappear {
            AppOrientationManager.shared.unlockToPortrait()
        }
    }

    private func fullscreenKeyButton(_ control: CarPlayControl) -> some View {
        Button {
            AppleHaptics.rigid()
            NativeCarPlayDelegate.shared.press(control)
        } label: {
            Image(systemName: control.symbol)
                .font(.caption.weight(.bold))
                .frame(width: 34, height: 34)
                .background(.ultraThinMaterial, in: Circle())
                .foregroundStyle(.white)
        }
        .accessibilityLabel(control.title)
    }
}

// MARK: - 4. 蓝牙孪生仪表页（支持横竖屏自适应极光 HUD + BLE/GPS 速度融合 + BMS 实时功率联动）

struct BluetoothTwinGaugeView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bleManager = ZeehoBleVehicleManager.shared
    @ObservedObject private var bmsManager = ExternalBmsManager.shared

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height
            let speed = bleManager.effectiveGaugeSpeedKph
            let liveBms = bmsManager.isConnected ? bmsManager.reading : nil
            let powerW = liveBms?.powerW ?? bleManager.telemetry.powerWatts
            let voltageV = liveBms?.voltageV ?? bleManager.telemetry.voltageV ?? appState.selectedVehicle?.voltage
            let currentA = liveBms?.currentA ?? appState.batteryStatus?.current
            let isBoost = abs(powerW) >= bleManager.gaugeBoostThresholdW

            ZStack {
                LinearGradient(
                    colors: isBoost
                        ? [Color(red: 0.16, green: 0.03, blue: 0.24), Color.black]
                        : [Color(red: 0.04, green: 0.08, blue: 0.16), Color.black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                if isLandscape {
                    HStack(spacing: 28) {
                        gaugeDialBlock(speed: speed, powerW: powerW, isBoost: isBoost)
                        gaugeTelemetryColumn(voltageV: voltageV, currentA: currentA, powerW: powerW)
                    }
                    .padding(24)
                } else {
                    ScrollView {
                        VStack(spacing: 22) {
                            gaugeDialBlock(speed: speed, powerW: powerW, isBoost: isBoost)
                            gaugeTelemetryColumn(voltageV: voltageV, currentA: currentA, powerW: powerW)
                            gaugeControlsCard
                        }
                        .padding(18)
                    }
                }
            }
            .onChange(of: isLandscape) { _, land in
                appState.isFullscreenOverlayPresented = land
            }
        }
        .navigationTitle("蓝牙孪生仪表")
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.colorScheme, .dark)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .background(FixedDarkInterfaceStyleAnchor())
        .onDisappear {
            appState.isFullscreenOverlayPresented = false
            bleManager.stopTwinGaugeSession()
        }
    }

    private func gaugeDialBlock(speed: Int, powerW: Int, isBoost: Bool) -> some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 14)
                    .frame(width: 230, height: 230)

                Circle()
                    .trim(from: 0, to: min(1.0, CGFloat(speed) / 100.0))
                    .stroke(
                        AngularGradient(
                            colors: isBoost ? [.orange, .pink, .purple] : [.cyan, .blue, .mint],
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: 14, lineCap: .round)
                    )
                    .rotationEffect(.degrees(135))
                    .frame(width: 230, height: 230)
                    .animation(.easeOut(duration: 0.16), value: speed)

                VStack(spacing: 2) {
                    Text("\(speed)")
                        .font(.system(size: 74, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .monospacedDigit()
                    Text("km/h")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.cyan)
                    Text("\(bleManager.telemetry.gearDisplayLabel) · \(bleManager.effectiveGaugeSpeedSourceLabel)")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.white.opacity(0.65))
                        .padding(.top, 4)
                }
            }

            Text(bleManager.statusMessage)
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.7))

            if bleManager.isGaugeStreaming {
                let rawHint: String = {
                    if !bleManager.telemetry.lastFieldSummary.isEmpty {
                        return "BLE 0xF3: \(bleManager.telemetry.lastFieldSummary)"
                    }
                    if !bleManager.telemetry.lastFdSummary.isEmpty {
                        return "BLE 0xFD: \(bleManager.telemetry.lastFdSummary)"
                    }
                    return "等待车机 0xF3 / 0xFD 遥测帧…"
                }()
                Text(rawHint)
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.42))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
        }
    }

    private func gaugeTelemetryColumn(voltageV: Double?, currentA: Double?, powerW: Int) -> some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
            darkHudTile(title: "实时功率", value: "\(powerW) W", tint: powerW < 0 ? .green : .cyan)
            darkHudTile(title: "剩余电量", value: "\(appState.displaySocPercent) %", tint: .green)
            darkHudTile(title: "母线电压", value: voltageV.map { String(format: "%.2f V", $0) } ?? "--", tint: .white)
            darkHudTile(title: "母线电流", value: currentA.map { String(format: "%.1f A", $0) } ?? "--", tint: .white)
            darkHudTile(title: "估算续航", value: String(format: "%.1f km", appState.displayRangeKm), tint: .mint)
            darkHudTile(title: "GPS 实测", value: String(format: "%.1f km/h", bleManager.gpsSpeedKph), tint: .orange)
        }
    }

    private func darkHudTile(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundStyle(Color.white.opacity(0.55))
            Text(value).font(.title3.bold().monospacedDigit()).foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var gaugeControlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                if bleManager.isGaugeStreaming {
                    Button(role: .destructive) {
                        bleManager.stopTwinGaugeSession()
                    } label: {
                        Label("停止孪生仪表", systemImage: "stop.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button {
                        guard let v = appState.selectedVehicle else { return }
                        Task { await bleManager.startTwinGaugeSession(vehicle: v) }
                    } label: {
                        Label("连接车机启动孪生仪表", systemImage: "bolt.horizontal.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Picker("速度源", selection: $bleManager.gpsSpeedMode) {
                ForEach(GaugeGpsSpeedMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .tint(.cyan)
        }
        .padding(16)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - 5. AE3 Pro 感应解锁 3.0 六步双蓝牙系统 HID 配对向导页

struct InductiveUnlock3WizardView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bleManager = ZeehoBleVehicleManager.shared

    private let stepTitles = [
        "1. 开启云端 airLock 无感配置开关",
        "2. 连接主控 BLE1 (ZEEHOK1) 完成 0x5A→0x5D 认证与 0x77 登记",
        "3. 访问 BLE1 0x1812 安全特征，唤起第一次 iOS 系统「蓝牙配对请求」",
        "4. 连接仪表 BLE2 (ZEEHOK2) 完成登记并唤起第二次 iOS 系统「蓝牙配对请求」",
        "5. 提交云端 airLock/save (type=3.0) 白名单备案",
        "6. 回连主控开启周期保活遥测",
    ]

    var body: some View {
        let prog = bleManager.pairingProgress

        ScrollView {
            VStack(spacing: 16) {
                // 进度主卡
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Image(systemName: prog.succeeded ? "checkmark.seal.fill" : "wave.3.forward.circle.fill")
                            .font(.largeTitle)
                            .foregroundStyle(prog.succeeded ? Color.green : Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(prog.stepTitle)
                                .font(.headline)
                            Text("本机固定钥匙 ID：\(bleManager.phoneIdentityBytes.hexString)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                    }

                    Text(prog.detailText)
                        .font(.footnote)
                        .foregroundStyle(Color.primary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Button {
                        guard let v = appState.selectedVehicle,
                              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
                        Task {
                            await bleManager.runInductiveUnlock3DualPairing(vehicle: v, token: acc.token, userId: acc.userId)
                        }
                    } label: {
                        HStack {
                            if prog.isRunning {
                                ProgressView().tint(.white)
                            }
                            Text(prog.isRunning ? "正在执行双蓝牙配对（请留意系统配对弹窗）…" : "一键配对 AE3 Pro 双蓝牙 3.0")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(prog.isRunning ? Color.gray : Color.accentColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(.white)
                    }
                    .disabled(prog.isRunning || appState.selectedVehicle == nil)

                    NavigationLink(value: NativeRoute.inductiveDistance) {
                        HStack(spacing: 10) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.headline)
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("解锁距离调节与自定义标定")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                Text("支持自定义现场标定 / 更近 / 默认 / 更远")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                        }
                        .padding(12)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                // 双通道状态核验卡
                VStack(alignment: .leading, spacing: 10) {
                    Text("双蓝牙与云端核验状态")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                    roleRow(title: "BLE1 (ZEEHOK1 主控)", status: prog.ble1Summary)
                    roleRow(title: "BLE2 (ZEEHOK2 仪表)", status: prog.ble2Summary)
                    roleRow(title: "极核云端 3.0 白名单", status: prog.cloudSummary)
                    if let v = appState.selectedVehicle {
                        Divider()
                        HStack {
                            Text("云端 MAC 记录")
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                            Spacer()
                            Text("BLE1: \(v.bluetoothMac ?? "无") · BLE2: \(v.hmiBluetoothMac ?? "无")")
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 附近车机蓝牙通道扫描与单路手动补配卡片
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("附近车机蓝牙通道（可单路手动配对）")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Button {
                            if bleManager.isScanning {
                                bleManager.stopScan()
                            } else {
                                bleManager.startScan(vehicle: appState.selectedVehicle)
                            }
                        } label: {
                            Label(bleManager.isScanning ? "停止" : "扫描", systemImage: bleManager.isScanning ? "stop.fill" : "magnifyingglass")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(prog.isRunning)
                    }

                    if bleManager.candidates.isEmpty {
                        Text(bleManager.isScanning ? "正在扫描 ZEEHOK1 / ZEEHOK2 / HMI 蓝牙通道…" : "点击右上角「扫描」可查看附近车机主控与仪表通道，并支持单路补配。")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    } else {
                        ForEach(bleManager.candidates) { cand in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(cand.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.primary)
                                    Text("\(cand.roleBadge) · 信号 \(cand.rssi) dBm\(cand.hasHID ? " · HID" : "")")
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                }
                                Spacer()
                                Button("单独配对") {
                                    guard let v = appState.selectedVehicle,
                                          let acc = appState.accountSnapshot.accounts.first(where: { $0.id == v.ownerAccountId }) ?? appState.activeAccount else { return }
                                    Task {
                                        await bleManager.pairSingleCandidateManually(
                                            candidate: cand,
                                            vehicle: v,
                                            token: acc.token,
                                            userId: acc.userId
                                        )
                                    }
                                }
                                .font(.caption.weight(.semibold))
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(prog.isRunning)
                            }
                            .padding(10)
                            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 六步可视化清单
                VStack(alignment: .leading, spacing: 12) {
                    Text("AE3 Pro 3.0 双蓝牙工作原理")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.secondary)

                    ForEach(Array(stepTitles.enumerated()), id: \.offset) { idx, title in
                        let stepNum = idx + 1
                        let done = prog.succeeded || prog.currentStep > stepNum
                        let active = prog.isRunning && prog.currentStep == stepNum
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: done ? "checkmark.circle.fill" : (active ? "dot.radiowaves.left.and.right" : "circle"))
                                .foregroundStyle(done ? Color.green : (active ? Color.accentColor : Color.secondary.opacity(0.4)))
                            Text(title)
                                .font(.footnote)
                                .foregroundStyle(done || active ? Color.primary : Color.secondary)
                        }
                    }

                    Divider()
                    Text("重要提示：配对前请务必【上滑彻底关闭其他控车 App 后台】（避免抢占车机单蓝牙连接）；若之前配对残留导致不弹系统配对框，请先到 iPhone「设置 → 蓝牙」点击 ZEEHOK1 / ZEEHOK2 右侧 ⓘ 选择「忽略此设备」后再点一键配对。")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("感应解锁 3.0")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func roleRow(title: String, status: String) -> some View {
        HStack {
            Text(title).font(.footnote.weight(.medium))
            Spacer()
            Text(status)
                .font(.caption)
                .foregroundStyle(status.contains("✓") ? Color.green : Color.secondary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 4)
    }
}

/// 通用 UIKit 视图桥接器
struct NativeUIViewHost: UIViewRepresentable {
    let builder: () -> UIView

    func makeUIView(context: Context) -> UIView {
        AutoSizingHostView(child: builder())
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if let host = uiView as? AutoSizingHostView {
            host.ensureAttached()
        }
    }
}

private final class AutoSizingHostView: UIView {
    private let child: UIView

    init(child: UIView) {
        self.child = child
        super.init(frame: .zero)
        backgroundColor = .clear
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        ensureAttached()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func ensureAttached() {
        if child.superview !== self {
            child.removeFromSuperview()
            child.translatesAutoresizingMaskIntoConstraints = true
            child.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            child.frame = bounds
            addSubview(child)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            ensureAttached()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ensureAttached()
        child.frame = bounds
    }
}

// MARK: - 6. 蓝牙解锁距离调节与自定义现场标定页

struct InductiveDistanceSettingsView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bleManager = ZeehoBleVehicleManager.shared

    private struct StopSpec: Equatable {
        let index: Int
        let wireValue: String
        let title: String
    }

    private let stops: [StopSpec] = [
        StopSpec(index: 0, wireValue: "0", title: "自定义"),
        StopSpec(index: 1, wireValue: "1", title: "更近"),
        StopSpec(index: 2, wireValue: "3", title: "默认"),
        StopSpec(index: 3, wireValue: "5", title: "更远"),
    ]

    @State private var selectedIndex: Int = 2
    @State private var dragFraction: CGFloat?
    @State private var isWriting = false
    @State private var showCalibration = false
    @State private var savedRecord: ZeehoBleVehicleManager.DistanceCalibrationRecord?

    private var currentWireValue: String {
        JSONValue.string(appState.vehicleSettingsMap["inductiveDistance"]) ?? ""
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 顶部说明卡片
                Text("蓝牙连接后，在设定的距离内可解锁车辆。如解锁慢或者解锁反应不灵敏，可适当调远解锁距离。")
                    .font(.subheadline)
                    .foregroundStyle(Color.primary)
                    .lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                // 解锁距离调节主卡片（4 档交互滑块 + 自定义入口）
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text("解锁距离调节")
                            .font(.headline)
                        Spacer()
                        if isWriting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text(stops[selectedIndex].title)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.blue.opacity(0.14), in: Capsule())
                                .foregroundStyle(.blue)
                        }
                    }

                    distanceSliderControl
                        .padding(.top, 8)

                    Divider()

                    Button {
                        AppleHaptics.light()
                        showCalibration = true
                    } label: {
                        HStack(spacing: 14) {
                            ZStack {
                                Circle()
                                    .fill(Color.blue.opacity(0.14))
                                    .frame(width: 44, height: 44)
                                Image(systemName: "lock.fill")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(.blue)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text("解锁距离不精准？")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                HStack(spacing: 2) {
                                    Text("建议")
                                        .foregroundStyle(Color.secondary)
                                    Text("自定义")
                                        .foregroundStyle(.blue)
                                        .fontWeight(.semibold)
                                    Text("解锁距离，提升适配率")
                                        .foregroundStyle(Color.secondary)
                                }
                                .font(.caption)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                if let rec = savedRecord {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("最近自定义标定记录", systemImage: "dot.radiowaves.left.and.right")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.blue)
                            Spacer()
                            Text(rec.calibratedAt, format: .dateTime.month().day().hour().minute())
                                .font(.caption2)
                                .foregroundStyle(Color.secondary)
                        }
                        HStack(spacing: 16) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("标定信号")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                                Text("\(rec.avgRssi) dBm")
                                    .font(.headline.monospacedDigit())
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text("参考距离")
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                                Text(String(format: "约 %.1f 米", rec.estimatedMeters))
                                    .font(.headline.monospacedDigit())
                            }
                            Spacer()
                            Button("重新标定") {
                                AppleHaptics.light()
                                showCalibration = true
                            }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle("解锁距离调节")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            syncSelectionFromCloud()
            reloadSavedRecord()
            bleManager.refreshBluetoothKeyConnectionStatus(vehicle: appState.selectedVehicle)
        }
        .onChange(of: currentWireValue) { _, _ in
            syncSelectionFromCloud()
        }
        .navigationDestination(isPresented: $showCalibration) {
            CustomInductiveDistanceCalibrationView {
                reloadSavedRecord()
                syncSelectionFromCloud()
            }
        }
    }

    private var distanceSliderControl: some View {
        let activeFraction: CGFloat = dragFraction ?? (CGFloat(selectedIndex) / 3.0)
        return VStack(spacing: 14) {
            // 顶部浮动状态文字（当前选中档位在滑块上方蓝色高亮）
            GeometryReader { geo in
                let usableW = max(1, geo.size.width - 44)
                let centerX = 22 + usableW * activeFraction
                let hoveredIdx = min(3, max(0, Int((activeFraction * 3.0).rounded())))
                Text(stops[hoveredIdx].title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.blue)
                    .position(x: min(max(30, centerX), geo.size.width - 30), y: 10)
            }
            .frame(height: 22)

            // 轨道 + 刻度点 + 双向箭头圆角滑块
            GeometryReader { geo in
                let trackW = geo.size.width
                let thumbW: CGFloat = 46
                let usableW = max(1, trackW - thumbW)
                let thumbX = usableW * activeFraction

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                        .frame(height: 10)

                    Capsule()
                        .fill(Color.blue)
                        .frame(width: max(thumbW * 0.5, thumbX + thumbW * 0.5), height: 10)

                    // 4 个档位刻度小圆点
                    ForEach(0..<4, id: \.self) { idx in
                        let dotX = thumbW * 0.5 + usableW * (CGFloat(idx) / 3.0)
                        Circle()
                            .fill(idx <= selectedIndex ? Color.white.opacity(0.85) : Color.blue.opacity(0.45))
                            .frame(width: 5, height: 5)
                            .position(x: dotX, y: 16)
                    }

                    // 白色双向箭头滑块手柄
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(.systemBackground))
                        .frame(width: thumbW, height: 32)
                        .shadow(color: Color.black.opacity(0.16), radius: 5, x: 0, y: 2)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )
                        .overlay(
                            HStack(spacing: 4) {
                                Image(systemName: "arrowtriangle.left.fill")
                                Image(systemName: "arrowtriangle.right.fill")
                            }
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color.primary)
                        )
                        .offset(x: thumbX)
                }
                .frame(height: 32)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !isWriting else { return }
                            let raw = (value.location.x - thumbW * 0.5) / usableW
                            dragFraction = min(1, max(0, raw))
                        }
                        .onEnded { value in
                            guard !isWriting else { return }
                            let raw = (value.location.x - thumbW * 0.5) / usableW
                            let clamped = min(1, max(0, raw))
                            let targetIdx = min(3, max(0, Int((clamped * 3.0).rounded())))
                            dragFraction = nil
                            handleSelectStop(targetIdx)
                        }
                )
            }
            .frame(height: 34)

            // 底部 4 个档位点击标签
            HStack {
                ForEach(0..<4, id: \.self) { idx in
                    Button {
                        guard !isWriting else { return }
                        handleSelectStop(idx)
                    } label: {
                        Text(stops[idx].title)
                            .font(.subheadline.weight(selectedIndex == idx ? .semibold : .regular))
                            .foregroundStyle(selectedIndex == idx ? Color.blue : Color.primary)
                            .frame(maxWidth: .infinity, alignment: idx == 0 ? .leading : (idx == 3 ? .trailing : .center))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func syncSelectionFromCloud() {
        let raw = currentWireValue
        if let matched = stops.first(where: { $0.wireValue == raw }) {
            selectedIndex = matched.index
        }
    }

    private func reloadSavedRecord() {
        if let vin = appState.selectedVehicle?.vinNo {
            savedRecord = ZeehoBleVehicleManager.loadCalibrationRecord(for: vin)
        }
    }

    private func handleSelectStop(_ targetIndex: Int) {
        AppleHaptics.selection()
        if targetIndex == 0 {
            showCalibration = true
            return
        }
        let target = stops[targetIndex]
        let prevIdx = selectedIndex
        selectedIndex = targetIndex
        applyPresetDistance(wireValue: target.wireValue, label: target.title, fallbackIndex: prevIdx)
    }

    private func applyPresetDistance(wireValue: String, label: String, fallbackIndex: Int) {
        guard let vehicle = appState.selectedVehicle,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? appState.activeAccount else {
            selectedIndex = fallbackIndex
            return
        }
        isWriting = true
        let item = VehicleSettingItem(
            key: "inductiveDistance",
            title: "蓝牙感应距离",
            subtitle: "",
            icon: "dot.radiowaves.left.and.right",
            cmd: "54",
            kind: .toggle,
            readKeys: ["inductiveDistance"]
        )
        Task {
            do {
                try await ZeehoCloudClient.shared.updateVehicleSetting(
                    vin: vehicle.vinNo,
                    item: item,
                    value: wireValue,
                    beforeSettings: appState.vehicleSettingsMap,
                    token: acc.token,
                    userId: acc.userId
                )
                await appState.reloadVehicleSettings()
                isWriting = false
                AppleHaptics.success()
                appState.showToast("解锁距离已切换为「\(label)」")
            } catch {
                isWriting = false
                selectedIndex = fallbackIndex
                AppleHaptics.error()
                appState.showToast(error.localizedDescription)
            }
        }
    }
}

struct CustomInductiveDistanceCalibrationView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bleManager = ZeehoBleVehicleManager.shared
    let onCompleted: () -> Void

    @State private var wavePulse = false
    @State private var measuredAvgRssi: Int?
    @State private var measuredBle1Rssi: Int?
    @State private var measuredBle2Rssi: Int?
    @State private var measuredSamples: Int = 0
    @State private var statusHint: String = ""
    @State private var isSubmitting = false

    private var hasMeasured: Bool { measuredAvgRssi != nil }

    private var waveStageView: some View {
        let imgUrlStr: String = {
            if let u = appState.selectedVehicle?.vehiclePicUrl, !u.isEmpty {
                return u
            }
            return Vehicle3DAssetManager.ae3ProOfficial2DURL
        }()
        return ZStack {
            ForEach(0..<4, id: \.self) { idx in
                let baseSize = CGFloat(130 + idx * 54)
                let strokeOpacity = bleManager.isCalibratingDistance
                    ? (0.38 - Double(idx) * 0.08)
                    : (0.18 - Double(idx) * 0.035)
                let anim: Animation = bleManager.isCalibratingDistance
                    ? .easeInOut(duration: 1.15).repeatForever(autoreverses: true).delay(Double(idx) * 0.16)
                    : .easeOut(duration: 0.25)
                Circle()
                    .stroke(Color.blue.opacity(strokeOpacity), lineWidth: idx == 0 ? 2.0 : 1.4)
                    .frame(width: baseSize, height: baseSize)
                    .scaleEffect(bleManager.isCalibratingDistance && wavePulse ? 1.07 : 1.0)
                    .animation(anim, value: wavePulse)
            }

            Circle()
                .fill(Color.blue.opacity(0.08))
                .frame(width: 118, height: 118)

            AsyncImage(url: URL(string: imgUrlStr)) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                        .frame(width: 126, height: 96)
                default:
                    Image(systemName: "scooter")
                        .font(.system(size: 52, weight: .semibold))
                        .foregroundStyle(.blue)
                }
            }
        }
        .frame(height: 310)
        .padding(.top, 8)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 24) {
                    // 顶部车辆与同心蓝牙感应波纹舞台
                    waveStageView

                    // 实时信号与标定读数胶囊
                    if bleManager.isCalibratingDistance {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            if let rssi = bleManager.calibrationLiveRssi {
                                Text("正在采样蓝牙信号：\(rssi) dBm（已采 \(bleManager.calibrationSamplesCount) 组）")
                                    .font(.caption.monospacedDigit().weight(.medium))
                            } else {
                                Text("正在连接并采样 AE3 Pro 蓝牙信号…")
                                    .font(.caption.weight(.medium))
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.blue.opacity(0.12), in: Capsule())
                        .foregroundStyle(.blue)
                    } else if let avg = measuredAvgRssi {
                        let meters = ZeehoBleVehicleManager.estimateDistanceMeters(fromRssi: avg)
                        VStack(spacing: 4) {
                            Label("已标定位置：\(avg) dBm（约 \(String(format: "%.1f", meters)) 米）", systemImage: "checkmark.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.green)
                            Text("采集样本 \(measuredSamples) 组 · BLE1 \(measuredBle1Rssi.map { "\($0) dBm" } ?? "--") · BLE2 \(measuredBle2Rssi.map { "\($0) dBm" } ?? "--")")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(Color.secondary)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    } else if !statusHint.isEmpty {
                        Text(statusHint)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 20)
                    }

                    // 两步引导文案（1:1 对齐交互流程）
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .top, spacing: 10) {
                            Text("1.")
                                .font(.title3.bold())
                                .foregroundStyle(hasMeasured ? Color.secondary : Color.primary)
                            Text("请站定理想的解锁位置\n点击开始标定")
                                .font(.title3.weight(hasMeasured ? .regular : .semibold))
                                .foregroundStyle(hasMeasured ? Color.secondary : Color.primary)
                                .lineSpacing(4)
                        }

                        HStack(alignment: .top, spacing: 10) {
                            Text("2.")
                                .font(.title3.bold())
                                .foregroundStyle(hasMeasured ? Color.primary : Color.secondary)
                            Text("点击确定，完成自定义设置")
                                .font(.title3.weight(hasMeasured ? .semibold : .regular))
                                .foregroundStyle(hasMeasured ? Color.primary : Color.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.top, 6)
                }
                .padding(.bottom, 24)
            }

            // 底部主操作区
            VStack(spacing: 10) {
                if hasMeasured {
                    Button {
                        AppleHaptics.medium()
                        commitCustomCalibration()
                    } label: {
                        HStack {
                            if isSubmitting { ProgressView().tint(Color(.systemBackground)) }
                            Text(isSubmitting ? "正在写入自定义解锁距离…" : "确定")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Color.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(Color(.systemBackground))
                    }
                    .disabled(isSubmitting)

                    Button("重新标定当前位置") {
                        AppleHaptics.light()
                        startCalibration()
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.blue)
                    .disabled(isSubmitting || bleManager.isCalibratingDistance)
                } else {
                    Button {
                        AppleHaptics.medium()
                        startCalibration()
                    } label: {
                        HStack {
                            if bleManager.isCalibratingDistance { ProgressView().tint(Color(.systemBackground)) }
                            Text(bleManager.isCalibratingDistance ? "正在标定…" : "开始标定")
                                .font(.headline)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(Color.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(Color(.systemBackground))
                    }
                    .disabled(bleManager.isCalibratingDistance || appState.selectedVehicle == nil)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 10)
            .padding(.bottom, 18)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("自定义解锁距离")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func startCalibration() {
        guard let vehicle = appState.selectedVehicle else { return }
        measuredAvgRssi = nil
        measuredBle1Rssi = nil
        measuredBle2Rssi = nil
        measuredSamples = 0
        statusHint = ""
        wavePulse = true

        Task {
            let result = await bleManager.measureLiveRssiForCalibration(vehicle: vehicle)
            wavePulse = false
            if let avg = result.avgRssi {
                measuredAvgRssi = avg
                measuredBle1Rssi = result.ble1Rssi
                measuredBle2Rssi = result.ble2Rssi
                measuredSamples = result.samples
                statusHint = result.detail
                AppleHaptics.success()
            } else {
                statusHint = result.detail
                AppleHaptics.warning()
            }
        }
    }

    private func commitCustomCalibration() {
        guard let vehicle = appState.selectedVehicle,
              let avg = measuredAvgRssi,
              let acc = appState.accountSnapshot.accounts.first(where: { $0.id == vehicle.ownerAccountId }) ?? appState.activeAccount else {
            return
        }
        isSubmitting = true
        let record = ZeehoBleVehicleManager.DistanceCalibrationRecord(
            vin: vehicle.vinNo,
            avgRssi: avg,
            ble1Rssi: measuredBle1Rssi,
            ble2Rssi: measuredBle2Rssi,
            estimatedMeters: ZeehoBleVehicleManager.estimateDistanceMeters(fromRssi: avg),
            calibratedAt: Date()
        )
        ZeehoBleVehicleManager.saveCalibrationRecord(record)

        let item = VehicleSettingItem(
            key: "inductiveDistance",
            title: "自定义解锁距离",
            subtitle: "",
            icon: "dot.radiowaves.left.and.right",
            cmd: "54",
            kind: .toggle,
            readKeys: ["inductiveDistance"]
        )
        Task {
            do {
                try await ZeehoCloudClient.shared.updateVehicleSetting(
                    vin: vehicle.vinNo,
                    item: item,
                    value: "0",
                    beforeSettings: appState.vehicleSettingsMap,
                    token: acc.token,
                    userId: acc.userId
                )
                await appState.reloadVehicleSettings()
                isSubmitting = false
                AppleHaptics.success()
                appState.showToast("自定义解锁距离标定已完成（\(avg) dBm）")
                onCompleted()
                dismiss()
            } catch {
                isSubmitting = false
                // 若车辆当前已处于自定义档（0），云端可能无需重复写 0，保留本地标定记录并给出清晰提示
                if JSONValue.string(appState.vehicleSettingsMap["inductiveDistance"]) == "0" {
                    AppleHaptics.success()
                    appState.showToast("已记录自定义标定信号（\(avg) dBm）")
                    onCompleted()
                    dismiss()
                } else {
                    AppleHaptics.warning()
                    statusHint = "标定信号（\(avg) dBm）已保存，但云端切换自定义档返回：\(error.localizedDescription)"
                }
            }
        }
    }
}

/// 蓝牙孪生仪表专属深色界面锁：将当前宿主 VC 与导航栏临时固定为 .dark，不受全局浅色/跟随系统设置影响；
/// 缓存弱引用 UINavigationBar 并在退栈动画期间（兼容点击返回按钮与侧滑返回）及离开/卸载时 100% 恢复 .unspecified，彻底杜绝设置页顶部发黑。
private struct FixedDarkInterfaceStyleAnchor: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> DarkLockViewController {
        DarkLockViewController()
    }

    func updateUIViewController(_ uiViewController: DarkLockViewController, context: Context) {}

    final class DarkLockViewController: UIViewController {
        private weak var lockedNavigationBar: UINavigationBar?

        override func willMove(toParent parent: UIViewController?) {
            super.willMove(toParent: parent)
            if parent == nil {
                restoreNavBarStyle()
            }
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyDarkLock()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            applyDarkLock()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if let coordinator = transitionCoordinator {
                // 使用 animate(alongsideTransition:completion:) 同时覆盖点击返回键与边缘侧滑返回，退栈瞬间平滑还原浅色/跟随系统导航栏
                coordinator.animate(alongsideTransition: { [weak self] _ in
                    self?.restoreNavBarStyle()
                }, completion: { [weak self] context in
                    if context.isCancelled {
                        self?.applyDarkLock()
                    } else {
                        self?.restoreNavBarStyle()
                    }
                })
            } else {
                restoreNavBarStyle()
            }
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            restoreNavBarStyle()
        }

        func applyDarkLock() {
            overrideUserInterfaceStyle = .dark
            var cursor = parent
            while let vc = cursor {
                if let nav = vc.navigationController, nav.viewControllers.last === vc || nav.viewControllers.contains(vc) {
                    lockedNavigationBar = nav.navigationBar
                    vc.overrideUserInterfaceStyle = .dark
                    nav.navigationBar.overrideUserInterfaceStyle = .dark
                    break
                }
                cursor = vc.parent
            }
        }

        func restoreNavBarStyle() {
            if let bar = lockedNavigationBar {
                if bar.overrideUserInterfaceStyle != .unspecified {
                    bar.overrideUserInterfaceStyle = .unspecified
                }
                return
            }
            var cursor = parent
            while let vc = cursor {
                if let nav = vc.navigationController {
                    nav.navigationBar.overrideUserInterfaceStyle = .unspecified
                    break
                }
                cursor = vc.parent
            }
        }
    }
}
