import CoreLocation
import MapKit
import NetworkExtension
import SwiftUI
import UIKit

// MARK: - 1. Z-Link 离屏地图投屏导航页（对接 NativeScreenCastDelegate / OffscreenNavigationCastEngine）

struct OffscreenNavCastView: View {
    @EnvironmentObject private var appState: NativeAppState
    @StateObject private var locHelper = NavOriginLocationHelper()

    @State private var searchQuery = ""
    @State private var searchResults: [MKMapItem] = []
    @State private var selectedDestination: MKMapItem?
    @State private var routeCoordinates: [CLLocationCoordinate2D] = []
    @State private var routeSummaryText = ""
    @State private var firstStepTitle = "沿道路直行"
    @State private var firstStepDistText = ""

    @State private var darkMap = true
    @State private var headingMode = "Route"
    @State private var overviewMode = false
    @State private var meterResolutionId = "ZEEHO_AE3"
    @State private var isStreaming = NativeScreenCastDelegate.shared.isNavigationCastRunning()

    private let resolutionProfiles: [(id: String, title: String, width: Int, height: Int)] = [
        ("ZEEHO_AE3", "AE3 / AE3 Pro (1600×770)", 1600, 770),
        ("HD_16_9", "标准 720p (1280×720)", 1280, 720),
        ("ZEEHO_AE5I", "AE5i (1024×600)", 1024, 600),
        ("ZEEHO_AE4I", "AE4i / AE6 (2048×968)", 2048, 968),
        ("ZEEHO_SEPLUS", "SE+ (800×480)", 800, 480),
    ]
    @State private var isVehicleLinked = NativeScreenCastDelegate.shared.isNavigationVehicleConnected()
    @State private var logs: [String] = NativeScreenCastDelegate.shared.navigationLogs()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                // 实时离屏渲染帧预览窗口
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isVehicleLinked ? Color.green : (isStreaming ? Color.orange : Color.secondary.opacity(0.4)))
                                .frame(width: 9, height: 9)
                            Text(isVehicleLinked ? "车机仪表已连接推流" : (isStreaming ? "离屏推流监听中（请连车机热点）" : "离屏导航未启动"))
                                .font(.subheadline.weight(.semibold))
                        }
                        Spacer()
                        if let ip = NativeMeterApps.shared.wifiAddress() {
                            Text(ip)
                                .font(.caption2.monospaced())
                                .foregroundStyle(Color.secondary)
                        }
                    }

                    NativeUIViewHost {
                        NativeScreenCastDelegate.shared.navigationPreviewView
                    }
                    .frame(height: 196)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                    HStack(spacing: 10) {
                        if let v = appState.selectedVehicle, let ssid = v.wifiSsid, !ssid.isEmpty {
                            Button {
                                joinVehicleHotspot(ssid: ssid, password: v.wifiPassword ?? "")
                            } label: {
                                Label("连接车机 Wi-Fi", systemImage: "wifi")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                        }

                        Spacer()

                        if isStreaming {
                            Button(role: .destructive) {
                                _ = NativeScreenCastDelegate.shared.stopNavigationCast()
                                syncEngineState()
                            } label: {
                                Label("停止推流", systemImage: "stop.fill")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                        } else {
                            Button {
                                startCast(cruiseOnly: selectedDestination == nil)
                            } label: {
                                Label(selectedDestination == nil ? "启动自由巡航投屏" : "开始路线导航投屏", systemImage: "play.fill")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                // 目的地搜索与路线规划
                VStack(alignment: .leading, spacing: 12) {
                    Text("目的地搜索与路线规划")
                        .font(.headline)

                    HStack(spacing: 8) {
                        TextField("输入目的地名称或地址…", text: $searchQuery)
                            .submitLabel(.search)
                            .onSubmit { performPoiSearch() }
                            .padding(11)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))

                        Button("搜索") {
                            performPoiSearch()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    if let dest = selectedDestination {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("已选终点：\(dest.name ?? "目的地")")
                                    .font(.subheadline.weight(.semibold))
                                if !routeSummaryText.isEmpty {
                                    Text(routeSummaryText)
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Spacer()
                            Button("清除") {
                                selectedDestination = nil
                                routeCoordinates.removeAll()
                                routeSummaryText = ""
                            }
                            .font(.caption)
                        }
                        .padding(10)
                        .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
                    }

                    ForEach(Array(searchResults.prefix(5).enumerated()), id: \.offset) { _, item in
                        Button {
                            selectAndCalculateRoute(to: item)
                        } label: {
                            HStack {
                                Image(systemName: "mappin.circle.fill").foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name ?? "地点").font(.subheadline.weight(.medium)).foregroundStyle(Color.primary)
                                    Text(item.placemark.title ?? "").font(.caption2).foregroundStyle(Color.secondary).lineLimit(1)
                                }
                                Spacer()
                                Text("规划")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 投屏画面偏好、车型画幅与全览视角
                VStack(alignment: .leading, spacing: 12) {
                    Text("仪表画面与车型画幅")
                        .font(.headline)

                    Picker("仪表分辨率档位", selection: $meterResolutionId) {
                        ForEach(resolutionProfiles, id: \.id) { prof in
                            Text(prof.title).tag(prof.id)
                        }
                    }

                    Toggle("深色夜间高对比底图", isOn: $darkMap)
                    Toggle("路线全览视角", isOn: $overviewMode)
                        .onChange(of: overviewMode) { _, _ in pushHudUpdate() }

                    Picker("车头朝向模式", selection: $headingMode) {
                        Text("沿路线朝向").tag("Route")
                        Text("正北朝上").tag("North")
                        Text("跟随手机罗盘").tag("Phone")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: headingMode) { _, _ in pushHudUpdate() }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                if !logs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("推流会话日志")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                        ForEach(Array(logs.suffix(6).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("离屏投屏导航")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            locHelper.requestLocation()
            syncEngineState()
        }
        .task {
            while !Task.isCancelled {
                syncEngineState()
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
    }

    private func syncEngineState() {
        isStreaming = NativeScreenCastDelegate.shared.isNavigationCastRunning()
        isVehicleLinked = NativeScreenCastDelegate.shared.isNavigationVehicleConnected()
        logs = NativeScreenCastDelegate.shared.navigationLogs()
    }

    private func performPoiSearch() {
        let req = MKLocalSearch.Request()
        req.naturalLanguageQuery = searchQuery
        if let orig = locHelper.coordinate ?? vehicleFallbackCoord {
            req.region = MKCoordinateRegion(center: orig, span: MKCoordinateSpan(latitudeDelta: 0.25, longitudeDelta: 0.25))
        }
        MKLocalSearch(request: req).start { resp, _ in
            searchResults = resp?.mapItems ?? []
        }
    }

    private func selectAndCalculateRoute(to item: MKMapItem) {
        selectedDestination = item
        searchResults.removeAll()
        guard let orig = locHelper.coordinate ?? vehicleFallbackCoord else { return }

        let req = MKDirections.Request()
        req.source = MKMapItem(placemark: MKPlacemark(coordinate: orig))
        req.destination = item
        req.transportType = .automobile

        MKDirections(request: req).calculate { resp, _ in
            guard let route = resp?.routes.first else { return }
            let count = route.polyline.pointCount
            var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: count)
            route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
            routeCoordinates = coords.filter { CLLocationCoordinate2DIsValid($0) }
            let km = route.distance / 1000.0
            let mins = max(1, Int((route.expectedTravelTime / 60.0).rounded()))
            routeSummaryText = String(format: "全程 %.1f km · 预计 %d 分钟", km, mins)
            if let step = route.steps.dropFirst().first ?? route.steps.first {
                firstStepTitle = step.instructions.isEmpty ? "沿规划路线行驶" : step.instructions
                firstStepDistText = step.distance >= 1000 ? String(format: "%.1f km", step.distance / 1000.0) : String(format: "%.0f m", step.distance)
            }
            if isStreaming {
                startCast(cruiseOnly: false)
            }
        }
    }

    private var vehicleFallbackCoord: CLLocationCoordinate2D? {
        guard let v = appState.selectedVehicle,
              let lat = v.latitude, let lon = v.longitude,
              lat.isFinite, lon.isFinite,
              (-85.0...85.0).contains(lat), (-180.0...180.0).contains(lon),
              (abs(lat) > 0.001 || abs(lon) > 0.001) else { return nil }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    private func startCast(cruiseOnly: Bool) {
        guard let orig = locHelper.coordinate ?? vehicleFallbackCoord else {
            appState.showToast("正在获取手机定位，请稍候重试")
            locHelper.requestLocation()
            return
        }
        let prof = resolutionProfiles.first(where: { $0.id == meterResolutionId }) ?? resolutionProfiles[0]
        var payload: [String: Any] = [
            "width": prof.width,
            "height": prof.height,
            "dark": darkMap,
            "cruise": cruiseOnly,
            "headingMode": headingMode,
            "origin": ["lat": orig.latitude, "lon": orig.longitude],
            "guidanceTitle": cruiseOnly ? "自由巡航模式" : firstStepTitle,
            "guidanceDistance": cruiseOnly ? "" : firstStepDistText,
            "tripTitle": cruiseOnly ? "实时巡航" : (selectedDestination?.name ?? "导航中"),
            "tripDetail": routeSummaryText,
            "action": "STRAIGHT",
        ]
        if let dest = selectedDestination?.placemark.coordinate {
            payload["destination"] = ["lat": dest.latitude, "lon": dest.longitude]
        }
        if !routeCoordinates.isEmpty {
            payload["route"] = routeCoordinates.map { ["lat": $0.latitude, "lon": $0.longitude] }
        }
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let json = String(data: data, encoding: .utf8) {
            let ok = NativeScreenCastDelegate.shared.startNavigationCast(argsJson: json)
            syncEngineState()
            appState.showToast(ok ? "离屏地图推流已启动，锁屏仍可后台持续投屏" : "离屏推流启动失败")
        }
    }

    private func pushHudUpdate() {
        guard isStreaming else { return }
        let payload: [String: Any] = [
            "headingMode": headingMode,
            "overview": overviewMode,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let json = String(data: data, encoding: .utf8) {
            NativeScreenCastDelegate.shared.updateNavigationHud(argsJson: json)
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
                    appState.showToast("热点连接提示：\(err.localizedDescription)")
                } else {
                    appState.showToast("已请求连接车机热点 \(ssid)")
                }
            }
        }
    }
}

// MARK: - 2. ReplayKit 全屏屏幕镜像页（对接 ScreenCastBridge.swift + BroadcastUpload.appex）

struct ScreenMirrorCastView: View {
    @State private var bridgeState: ScreenCastBridgeState = ScreenCastBridge.shared.status()
    @State private var hasFrame: Bool = ScreenCastBridge.shared.hasPreviewFrame()

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("ReplayKit 系统级屏幕镜像")
                            .font(.headline)
                        Spacer()
                        Text(statusLabel)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background((bridgeState == .active ? Color.green : Color.secondary).opacity(0.15), in: Capsule())
                            .foregroundStyle(bridgeState == .active ? Color.green : Color.secondary)
                    }

                    Text("连接极核车机 Wi-Fi 热点后，点击下方系统广播按钮即可将高德地图或任意手机画面实时编码为 H.264 推送至 6.2 寸仪表。")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)

                    if hasFrame {
                        NativeUIViewHost {
                            ScreenCastBridge.shared.makePreviewView()
                        }
                        .frame(height: 190)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    NativeUIViewHost {
                        ScreenCastBridge.shared.makePickerView()
                    }
                    .frame(height: 54)

                    if bridgeState == .active || bridgeState == .starting {
                        Button(role: .destructive) {
                            _ = ScreenCastBridge.shared.stop()
                        } label: {
                            Text("停止屏幕镜像")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("屏幕镜像投屏")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            while !Task.isCancelled {
                bridgeState = ScreenCastBridge.shared.status()
                hasFrame = ScreenCastBridge.shared.hasPreviewFrame()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    private var statusLabel: String {
        switch bridgeState {
        case .active: return "正在投屏"
        case .starting: return "准备启动"
        case .paused: return "已暂停"
        case .stopping: return "正在停止"
        case .failed: return "连接失败"
        case .unavailable: return "App Group 未就绪"
        default: return "待机"
        }
    }
}

// MARK: - 3. Apple MFi CarPlay 桥接页（对接 NativeCarPlayDelegate / CarPlaySessionController）

struct CarPlayHostView: View {
    @EnvironmentObject private var appState: NativeAppState
    @State private var phaseText = "Idle"
    @State private var statusDetail = "等待启动本机 CarPlay 虚拟配件服务"
    @State private var logs: [String] = []
    @State private var fps = "60"
    @State private var codec = "h264"
    @State private var ssid = ""
    @State private var wifiPassword = ""
    @State private var detectedSourceText = ""
    @State private var currentSystemWifiSsid = ""
    @State private var currentWifiIp = ""
    @State private var showPasswordPlain = false
    @State private var isDetectingWifi = false

    private var vehicleWifiSyncKey: String {
        "\(appState.selectedVehicle?.vinNo ?? "")|\(appState.selectedVehicle?.wifiSsid ?? "")|\(appState.selectedVehicle?.wifiPassword ?? "")"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Apple CarPlay 画面桥接")
                            .font(.headline)
                        Spacer()
                        Text(phaseText)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }

                    Text(statusDetail)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)

                    NativeUIViewHost {
                        NativeCarPlayDelegate.shared.previewView
                    }
                    .frame(height: 210)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

                    HStack(spacing: 12) {
                        Button {
                            let cleanSsid = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
                            let cleanPwd = wifiPassword.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !cleanSsid.isEmpty && !cleanPwd.isEmpty {
                                _ = NativeCarPlayDelegate.shared.saveWifiPassword(ssid: cleanSsid, password: cleanPwd)
                            }
                            let ok = NativeCarPlayDelegate.shared.start(options: [
                                "fps": fps,
                                "codec": codec,
                                "ssid": cleanSsid,
                                "password": cleanPwd,
                                "width": "1280",
                                "height": "720",
                            ])
                            if !ok {
                                appState.showToast("启动失败：请确认已连接车机或同一局域网 Wi-Fi")
                            }
                        } label: {
                            Label("启动 CarPlay", systemImage: "play.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)

                        Button(role: .destructive) {
                            _ = NativeCarPlayDelegate.shared.stop()
                        } label: {
                            Label("停止", systemImage: "stop.circle.fill")
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("车机 Wi-Fi 自动识别与编码")
                            .font(.headline)
                        Spacer()
                        Button {
                            Task { await autoDetectWifiCredentials(forceRefreshCloud: true) }
                        } label: {
                            Label(isDetectingWifi ? "识别中…" : "重新识别", systemImage: "arrow.clockwise")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isDetectingWifi)
                    }

                    // 自动识别状态提示条
                    HStack(spacing: 8) {
                        Image(systemName: !ssid.isEmpty && !wifiPassword.isEmpty ? "checkmark.circle.fill" : "wifi.exclamationmark")
                            .foregroundStyle(!ssid.isEmpty && !wifiPassword.isEmpty ? .green : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(
                                detectedSourceText.isEmpty
                                    ? (!ssid.isEmpty ? "已识别车机 Wi-Fi：\(ssid)" : "暂未读取到车机 Wi-Fi 名称与密码")
                                    : detectedSourceText
                            )
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.primary)
                            HStack(spacing: 8) {
                                if !currentSystemWifiSsid.isEmpty {
                                    Text("当前手机 Wi-Fi：\(currentSystemWifiSsid)")
                                }
                                if !currentWifiIp.isEmpty {
                                    Text("IP：\(currentWifiIp)")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(10)
                    .background((!ssid.isEmpty && !wifiPassword.isEmpty ? Color.green : Color.orange).opacity(0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    Picker("帧率上限", selection: $fps) {
                        Text("30 FPS").tag("30")
                        Text("60 FPS").tag("60")
                    }
                    .pickerStyle(.segmented)

                    Picker("视频编码", selection: $codec) {
                        Text("H.264").tag("h264")
                        Text("H.265 / HEVC").tag("h265")
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("车机 Wi-Fi 名称 (SSID)").font(.caption2).foregroundStyle(Color.secondary)
                        TextField("自动识别或手动输入车机 Wi-Fi 名称", text: $ssid)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .padding(10)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("车机 Wi-Fi 密码").font(.caption2).foregroundStyle(Color.secondary)
                        HStack(spacing: 8) {
                            Group {
                                if showPasswordPlain {
                                    TextField("自动识别或手动输入车机 Wi-Fi 密码", text: $wifiPassword)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled(true)
                                } else {
                                    SecureField("自动识别或手动输入车机 Wi-Fi 密码", text: $wifiPassword)
                                }
                            }
                            Button {
                                showPasswordPlain.toggle()
                            } label: {
                                Image(systemName: showPasswordPlain ? "eye.slash" : "eye")
                                    .foregroundStyle(Color.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                    }

                    if !ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            joinVehicleHotspot(
                                ssid: ssid.trimmingCharacters(in: .whitespacesAndNewlines),
                                password: wifiPassword.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                        } label: {
                            Label("一键连接车机 Wi-Fi（\(ssid)）", systemImage: "wifi")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                if !logs.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("CarPlay 协议日志").font(.caption.weight(.semibold)).foregroundStyle(Color.secondary)
                        ForEach(Array(logs.suffix(8).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(.caption2, design: .monospaced)).foregroundStyle(Color.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Apple CarPlay")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            NativeCarPlayDelegate.shared.onState = { phase, msg in
                DispatchQueue.main.async {
                    phaseText = phase
                    statusDetail = msg
                }
            }
            NativeCarPlayDelegate.shared.onLog = { line in
                DispatchQueue.main.async {
                    logs.append(line)
                    if logs.count > 30 { logs.removeFirst(logs.count - 30) }
                }
            }
        }
        .task {
            await autoDetectWifiCredentials(forceRefreshCloud: (appState.selectedVehicle?.wifiSsid ?? "").isEmpty)
        }
        .onChange(of: vehicleWifiSyncKey) { _, _ in
            applyVehicleCloudWifiIfAvailable()
        }
    }

    private func applyVehicleCloudWifiIfAvailable() {
        guard let v = appState.selectedVehicle else { return }
        if let vSsid = v.wifiSsid, !vSsid.isEmpty {
            ssid = vSsid
            if let vPwd = v.wifiPassword, !vPwd.isEmpty {
                wifiPassword = vPwd
                _ = NativeCarPlayDelegate.shared.saveWifiPassword(ssid: vSsid, password: vPwd)
                detectedSourceText = "已从车机云端配置自动识别 Wi-Fi 名称与密码"
            } else {
                let saved = NativeCarPlayDelegate.shared.wifiPassword(ssid: vSsid)
                if !saved.isEmpty {
                    wifiPassword = saved
                    detectedSourceText = "已识别车机 Wi-Fi 并从钥匙串自动填充密码"
                } else {
                    detectedSourceText = "已识别车机 Wi-Fi 名称（请核对或补填密码）"
                }
            }
        }
    }

    private func autoDetectWifiCredentials(forceRefreshCloud: Bool) async {
        isDetectingWifi = true
        defer { isDetectingWifi = false }

        currentWifiIp = ReceiverConfiguration.wifiIPv4Address() ?? NativeMeterApps.shared.wifiAddress() ?? ""

        // 1. 优先从极核云端 vehicleHomePageV2.wifiAddress 解码车机热点名称与密码
        if forceRefreshCloud {
            await appState.refreshCurrentVehicleDetail(silent: true)
        }
        applyVehicleCloudWifiIfAvailable()

        // 2. 同时向 iOS 系统查询当前已连接的 Wi-Fi SSID（需开启定位或热点权限）
        let sysSsid = await fetchCurrentSystemWifiSsid()
        currentSystemWifiSsid = sysSsid

        // 若云端未返回车机 SSID，则自动回填当前系统已连 Wi-Fi 及钥匙串里保存过的密码
        if ssid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !sysSsid.isEmpty {
            ssid = sysSsid
            let saved = NativeCarPlayDelegate.shared.wifiPassword(ssid: sysSsid)
            if !saved.isEmpty {
                wifiPassword = saved
                detectedSourceText = "已自动识别当前 Wi-Fi 并填充已存密码"
            } else {
                detectedSourceText = "已识别当前手机 Wi-Fi：\(sysSsid)（首次需填密码并自动保存）"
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
                        appState.showToast("手机已连接到车机 Wi-Fi：\(ssid)")
                        currentSystemWifiSsid = ssid
                        currentWifiIp = ReceiverConfiguration.wifiIPv4Address() ?? NativeMeterApps.shared.wifiAddress() ?? ""
                    } else {
                        appState.showToast("连接车机 Wi-Fi 提示：\(err.localizedDescription)")
                    }
                } else {
                    appState.showToast("已连接到车机 Wi-Fi：\(ssid)")
                    currentSystemWifiSsid = ssid
                    currentWifiIp = ReceiverConfiguration.wifiIPv4Address() ?? NativeMeterApps.shared.wifiAddress() ?? ""
                }
            }
        }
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
                    Text("GEAR \(bleManager.telemetry.gearMode) · \(bleManager.gpsSpeedMode == .off ? "BLE" : "BLE+GPS")")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color.white.opacity(0.55))
                        .padding(.top, 4)
                }
            }

            Text(bleManager.statusMessage)
                .font(.caption)
                .foregroundStyle(Color.white.opacity(0.7))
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
                    Text("重要提示：配对前请务必【上滑彻底关闭官方极核 App 后台】（避免抢占车机单蓝牙连接）；若之前配对残留导致不弹系统配对框，请先到 iPhone「设置 → 蓝牙」点击 ZEEHOK1 / ZEEHOK2 右侧 ⓘ 选择「忽略此设备」后再点一键配对。")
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
        let container = AutoSizingHostView(child: builder())
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

private final class AutoSizingHostView: UIView {
    private let child: UIView

    init(child: UIView) {
        self.child = child
        super.init(frame: .zero)
        backgroundColor = .clear
        child.removeFromSuperview()
        child.translatesAutoresizingMaskIntoConstraints = true
        child.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        child.frame = bounds
        addSubview(child)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        child.frame = bounds
    }
}

@MainActor
private final class NavOriginLocationHelper: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var coordinate: CLLocationCoordinate2D?
    private var manager: CLLocationManager?

    func requestLocation() {
        if manager == nil {
            let mgr = CLLocationManager()
            mgr.delegate = self
            mgr.desiredAccuracy = kCLLocationAccuracyBest
            manager = mgr
        }
        if manager?.authorizationStatus == .notDetermined {
            manager?.requestWhenInUseAuthorization()
        }
        manager?.requestLocation()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in
            self.coordinate = loc.coordinate
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

/// 蓝牙孪生仪表专属深色界面锁：将当前宿主 VC 与导航栏临时固定为 .dark，不受全局浅色/跟随系统设置影响，退出时自动恢复全局外观。
private struct FixedDarkInterfaceStyleAnchor: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> DarkLockViewController {
        DarkLockViewController()
    }

    func updateUIViewController(_ uiViewController: DarkLockViewController, context: Context) {
        uiViewController.applyDarkLock()
    }

    final class DarkLockViewController: UIViewController {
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
                coordinator.notifyWhenInteractionChanges { [weak self] context in
                    if context.isCancelled {
                        self?.applyDarkLock()
                    } else {
                        self?.restoreNavBarStyle()
                    }
                }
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
                    vc.overrideUserInterfaceStyle = .dark
                    nav.navigationBar.overrideUserInterfaceStyle = .dark
                    break
                }
                cursor = vc.parent
            }
        }

        func restoreNavBarStyle() {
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
