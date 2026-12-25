import SwiftUI
import UIKit

/// 1:1 复刻 Z-Link 0.8.24 独立「投屏」页（首页第一行进入）
/// 支持：主 App 1024×600 高德导航/孪生仪表一键直推（免 ReplayKit/免 App Group/单包版可用）+ ReplayKit 屏幕镜像
struct CastHubView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var cast = CastSessionManager.shared
    @ObservedObject private var navi = AmapNavigationManager.shared
    @State private var showNavi = false

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                livePreviewStage
                connectionStatusCard
                primaryActionSection
                sourcePickerSection
                qualityAndOptionsSection
                if let hb = cast.heartbeat, (cast.isDirectCasting || hb.isFresh) {
                    telemetryCard(hb)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ZeehoTheme.bg.ignoresSafeArea())
        .navigationTitle("仪表投屏")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showNavi) {
            AmapNavigationView()
        }
        .onAppear {
            cast.startMonitoring()
            cast.refreshPreviewFrame()
        }
        .onDisappear {
            cast.stopMonitoring()
        }
    }

    // MARK: - 1. 1024×600 仪表画面实时预览窗

    private var livePreviewStage: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                if let img = cast.previewImage, cast.selectedSource.isDirectMode {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                } else {
                    ZStack {
                        Color.black
                        VStack(spacing: 10) {
                            Image(systemName: cast.selectedSource.iconName)
                                .font(.system(size: 38))
                                .foregroundStyle(ZeehoTheme.cyan)
                            Text("AE3 Pro 6.2 寸仪表 · \(cast.selectedPreset.profile.width)×\(cast.selectedPreset.profile.height)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text(cast.selectedSource == .screenMirror ? "屏幕镜像模式将实时同步当前手机画面" : "点击下方「开始投屏」将画面直推至车机仪表")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(16)
                    }
                }
            }
            .aspectRatio(1024.0 / 600.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(cast.isCastingLive ? ZeehoTheme.green.opacity(0.7) : ZeehoTheme.border, lineWidth: 1)
            )

            HStack(spacing: 6) {
                Circle()
                    .fill(cast.isCastingLive ? ZeehoTheme.green : (cast.probeState.isReady ? ZeehoTheme.cyan : ZeehoTheme.amber))
                    .frame(width: 7, height: 7)
                Text(cast.homeStatusText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .padding(10)
        }
    }

    // MARK: - 2. 车机热点与 10930 端口在线诊断

    private var connectionStatusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("车机连接状态", systemImage: "wifi")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button {
                    cast.refreshWiFiStatus()
                } label: {
                    Label("重新检测", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(ZeehoTheme.blue)
                }
            }

            HStack(spacing: 10) {
                Circle()
                    .fill(probeDotColor)
                    .frame(width: 9, height: 9)
                Text(cast.isCastingLive ? cast.statusText : cast.probeState.text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                infoBadge(title: "本机 IP", value: cast.localWiFiIP.isEmpty ? "未连车机网段" : cast.localWiFiIP)
                infoBadge(title: "车机仪表", value: "\(cast.targetIP):10930")
            }

            if !cast.isRouteReady {
                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("前往系统设置连接车机热点（ZEEHO-xxxx）", systemImage: "gear")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(ZeehoTheme.cardElevated)
                        .foregroundStyle(ZeehoTheme.blue)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
        .dashboardCard()
    }

    private var probeDotColor: Color {
        if cast.isCastingLive { return ZeehoTheme.green }
        switch cast.probeState {
        case .ready: return ZeehoTheme.green
        case .probing: return ZeehoTheme.cyan
        case .notListening: return ZeehoTheme.amber
        case .idle, .wrongNetwork: return ZeehoTheme.red
        }
    }

    private func infoBadge(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(ZeehoTheme.cardElevated)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - 3. 一键开投 / 停止按钮区

    private var primaryActionSection: some View {
        VStack(spacing: 10) {
            if cast.selectedSource.isDirectMode {
                Button {
                    if cast.isDirectCasting {
                        cast.stopDirectCast()
                    } else {
                        cast.startDirectCast()
                    }
                } label: {
                    Label(
                        cast.isDirectCasting ? "停止投屏" : "一键开始\(cast.selectedSource.rawValue)",
                        systemImage: cast.isDirectCasting ? "stop.fill" : "play.fill"
                    )
                    .font(.headline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(cast.isDirectCasting ? ZeehoTheme.red : ZeehoTheme.blue)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }

                if cast.selectedSource == .navigation {
                    Button {
                        showNavi = true
                    } label: {
                        HStack {
                            Image(systemName: "magnifyingglass")
                            Text(navi.activePlan.map { "导航中：\($0.destinationName)（点击切换路线）" } ?? "打开高德导航选择目的地")
                                .lineLimit(1)
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(ZeehoTheme.card)
                        .foregroundStyle(ZeehoTheme.cyan)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(ZeehoTheme.cyan.opacity(0.35), lineWidth: 0.8)
                        )
                    }
                }
            } else {
                // 模式 3：ReplayKit 手机全屏镜像
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            _ = cast.prepareBroadcastGrant()
                        } label: {
                            Label("1. 准备镜像票据", systemImage: "checkmark.shield.fill")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(ZeehoTheme.blue)
                                .foregroundStyle(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if cast.activeGrant != nil {
                            Button("停止") { cast.stopBroadcast() }
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                                .background(ZeehoTheme.red.opacity(0.16))
                                .foregroundStyle(ZeehoTheme.red)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }

                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("2. 启动系统屏幕直播")
                                .font(.subheadline.weight(.semibold))
                            Text("点右侧圆形按钮并选择「ZeehoLite 投屏」（需安装完整包）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        BroadcastPickerRepresentable(preferredExtension: cast.broadcastExtensionBundleID)
                            .frame(width: 44, height: 44)
                            .background(ZeehoTheme.blue.opacity(0.16))
                            .clipShape(Circle())
                    }
                    .padding(12)
                    .background(ZeehoTheme.cardElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .dashboardCard()
            }
        }
    }

    // MARK: - 4. 投屏源选择（对齐 Z-Link CastSourcePicker）

    private var sourcePickerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("投屏源")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                ForEach(Array(CastSessionManager.CastSource.allCases.enumerated()), id: \.element.id) { idx, src in
                    let isSelected = cast.selectedSource == src
                    Button {
                        if cast.isDirectCasting && !src.isDirectMode {
                            cast.stopDirectCast(silent: true)
                        }
                        cast.selectedSource = src
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: src.iconName)
                                .font(.system(size: 19))
                                .foregroundStyle(isSelected ? ZeehoTheme.blue : Color.secondary)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(src.rawValue)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(src.subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(ZeehoTheme.blue)
                            }
                        }
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if idx < CastSessionManager.CastSource.allCases.count - 1 {
                        Divider().opacity(0.22)
                    }
                }
            }
            .dashboardCard(padding: 14)
        }
    }

    // MARK: - 5. 画质帧率与常亮保活

    private var qualityAndOptionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("画质与运行")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 14) {
                HStack {
                    Text("分辨率与帧率")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Menu {
                        ForEach(CastSessionManager.Preset.allCases) { p in
                            Button {
                                cast.selectedPreset = p
                            } label: {
                                Label(p.rawValue, systemImage: cast.selectedPreset == p ? "checkmark" : "film")
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(cast.selectedPreset.rawValue)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(ZeehoTheme.blue)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                Divider().opacity(0.22)

                Toggle("投屏期间保持手机屏幕常亮", isOn: $cast.keepScreenAwake)
                    .font(.subheadline)
                    .tint(ZeehoTheme.blue)
            }
            .dashboardCard()
        }
    }

    // MARK: - 6. 实时三通道推流监控

    private func telemetryCard(_ hb: CastHeartbeat) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("实时推流链路")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            VStack(spacing: 10) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    MetricTile(title: "阶段", value: hb.phase, unit: "", accent: hb.isActive ? ZeehoTheme.green : .secondary)
                    MetricTile(title: "已推帧数", value: "\(hb.sentFrames)", unit: "帧", accent: ZeehoTheme.cyan)
                    MetricTile(title: "累计流量", value: "\(hb.sentBytes / 1024)", unit: "KB", accent: ZeehoTheme.blue)
                }

                HStack(spacing: 8) {
                    portBadge(port: 10922, name: "控制", connected: hb.connectedPorts.contains(10922))
                    portBadge(port: 10711, name: "协商", connected: hb.connectedPorts.contains(10711))
                    portBadge(port: 10710, name: "视频", connected: hb.connectedPorts.contains(10710))
                }
            }
            .dashboardCard()
        }
    }

    private func portBadge(port: UInt16, name: String, connected: Bool) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(connected ? ZeehoTheme.green : Color.secondary.opacity(0.4))
                .frame(width: 6, height: 6)
            Text("\(port) \(name)")
                .font(.caption2.monospaced())
                .foregroundStyle(connected ? Color.primary : Color.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(ZeehoTheme.cardElevated)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
