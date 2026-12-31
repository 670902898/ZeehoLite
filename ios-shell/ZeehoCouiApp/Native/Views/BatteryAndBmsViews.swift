import SwiftUI

// MARK: - Z-Link 风格「电池」实时详情页（首页常驻电池状态栏点入：顶部胶囊 + 超大电量 + 渐变发光进度条 + 无框双列遥测 + 中控电池 + 本月充放电记录 + 健康度）

struct ZLinkBatteryDetailView: View {
    @Binding var path: [NativeRoute]
    @EnvironmentObject private var appState: NativeAppState
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var bmsManager = ExternalBmsManager.shared
    @ObservedObject private var batteryStore = BatteryAndRangeStore.shared

    private struct MonthlyLedgerSummary {
        var chargeSessions: Int = 0
        var dischargeTrips: Int = 0
        var chargedKwh: Double = 0
        var dischargedKwh: Double = 0
    }

    private func computeMonthlySummary() -> MonthlyLedgerSummary {
        guard let v = appState.selectedVehicle else { return MonthlyLedgerSummary() }
        let all = batteryStore.records(
            for: v.vinNo,
            accountId: appState.activeAccount?.id ?? "",
            ownerAccountId: v.ownerAccountId
        )
        let cal = Calendar.current
        let now = Date()
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: now)) ?? now
        let cutoffMs = Int64(monthStart.timeIntervalSince1970 * 1000)
        let recs = all.filter { $0.t >= cutoffMs }.sorted { $0.t < $1.t }
        let ratedKwh = appState.currentBatteryPrefs.ratedKwh

        var chargeCount = 0
        var dischargeCount = 0
        var chargedPct = 0.0
        var dischargedPct = 0.0
        var inCharge = false
        var inDischarge = false
        var segStartSoc = 0.0
        var segEndSoc = 0.0
        var lastT: Int64 = 0

        for r in recs {
            let isChg = r.chg == 1 || (r.a ?? 0) < -0.5 || (r.w ?? 0) < -25
            if isChg {
                if inDischarge {
                    let drop = segStartSoc - segEndSoc
                    if drop >= 1.5 {
                        dischargeCount += 1
                        dischargedPct += drop
                    }
                    inDischarge = false
                }
                if !inCharge || (r.t - lastT > 2 * 3_600_000) {
                    if inCharge {
                        let gain = segEndSoc - segStartSoc
                        if gain >= 1.0 {
                            chargeCount += 1
                            chargedPct += gain
                        }
                    }
                    inCharge = true
                    segStartSoc = r.soc
                    segEndSoc = r.soc
                } else {
                    segEndSoc = max(segEndSoc, r.soc)
                }
            } else {
                if inCharge {
                    let gain = segEndSoc - segStartSoc
                    if gain >= 1.0 {
                        chargeCount += 1
                        chargedPct += gain
                    }
                    inCharge = false
                }
                if !inDischarge {
                    inDischarge = true
                    segStartSoc = r.soc
                    segEndSoc = r.soc
                } else if r.soc < segEndSoc {
                    segEndSoc = r.soc
                } else if r.soc > segEndSoc + 2.0 {
                    let drop = segStartSoc - segEndSoc
                    if drop >= 1.5 {
                        dischargeCount += 1
                        dischargedPct += drop
                    }
                    segStartSoc = r.soc
                    segEndSoc = r.soc
                }
            }
            lastT = r.t
        }
        if inCharge {
            let gain = segEndSoc - segStartSoc
            if gain >= 1.0 {
                chargeCount += 1
                chargedPct += gain
            }
        }
        if inDischarge {
            let drop = segStartSoc - segEndSoc
            if drop >= 1.5 {
                dischargeCount += 1
                dischargedPct += drop
            }
        }
        // 本月云端行程笔数与台账互为兜底
        let finalDischargeTrips = max(dischargeCount, appState.monthRides.count)
        return MonthlyLedgerSummary(
            chargeSessions: chargeCount,
            dischargeTrips: finalDischargeTrips,
            chargedKwh: max(0, ratedKwh * chargedPct / 100.0),
            dischargedKwh: max(0, ratedKwh * dischargedPct / 100.0)
        )
    }

    var body: some View {
        let vehicle = appState.selectedVehicle
        let liveBms = bmsManager.isConnected ? bmsManager.reading : nil
        let isCharging = liveBms?.isCharging ?? vehicle?.isCharging ?? false
        let soc = appState.displaySocPercent
        let lowThreshold = appState.surfacePrefs.lowSocThreshold
        let voltage = liveBms?.voltageV ?? appState.batteryStatus?.voltage ?? vehicle?.voltage
        let current = liveBms?.currentA ?? appState.batteryStatus?.current ?? vehicle?.current
        let powerW: Double? = {
            if let r = liveBms { return Double(abs(r.powerW)) }
            if let p = appState.batteryStatus?.powerW ?? vehicle?.powerW { return abs(p) }
            return nil
        }()
        let tempC = liveBms?.maxTempC ?? appState.batteryStatus?.tempC ?? vehicle?.batteryTempC
        let eta = appState.currentChargeEta
        let centralSoc = appState.batteryStatus?.centralBatterySoc ?? vehicle?.centralBatterySoc
        let healthPct = liveBms?.sohPercent ?? appState.batteryStatus?.healthPercent ?? vehicle?.healthPercent ?? 100
        let summary = computeMonthlySummary()
        let greenAccent = Color(red: 0.22, green: 0.88, blue: 0.52)
        let cyanAccent = Color(red: 0.30, green: 0.88, blue: 0.78)
        let pageBg = colorScheme == .dark ? Color.black : Color(.systemGroupedBackground)

        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                // 1. 顶部居中：状态胶囊 + 超大电量数字 + 宽幅渐变发光进度条 + 一行摘要（1:1 复刻 Z-Link 电池页）
                VStack(spacing: 16) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(isCharging ? greenAccent : (soc <= lowThreshold ? Color.red : Color.blue))
                            .frame(width: 7, height: 7)
                        Text(isCharging ? "充电中" : (soc <= lowThreshold ? "电量偏低" : "未充电"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(Color(.secondarySystemFill), in: Capsule())

                    HStack(alignment: .top, spacing: 4) {
                        Text("\(soc)")
                            .font(.system(size: 76, weight: .light, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.primary)
                        Text("%")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(Color.secondary)
                            .padding(.top, 14)
                    }

                    // 立体发光胶囊进度条 + 0% / 100% 刻度
                    VStack(spacing: 8) {
                        GeometryReader { geo in
                            let ratio = CGFloat(min(100, max(4, soc))) / 100.0
                            let fillW = max(24, geo.size.width * ratio)
                            let barColors: [Color] = isCharging
                                ? [greenAccent, cyanAccent]
                                : (soc <= lowThreshold ? [Color.red, Color.orange] : [Color.blue, Color.cyan])
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
                                    .overlay(
                                        Capsule()
                                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                                    )

                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: barColors,
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(width: fillW)
                                    .shadow(color: barColors[0].opacity(colorScheme == .dark ? 0.55 : 0.30), radius: 10, x: 0, y: 2)
                                    .overlay(alignment: .trailing) {
                                        Circle()
                                            .fill(Color.white.opacity(0.45))
                                            .frame(width: 14, height: 14)
                                            .blur(radius: 3)
                                            .padding(.trailing, 5)
                                    }
                            }
                        }
                        .frame(height: 28)

                        HStack {
                            Text("0%")
                            Spacer()
                            Text("100%")
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                    }

                    // 进度条下方一行核心摘要
                    if isCharging {
                        let pStr = powerW.map { String(format: "%.0f W", $0) } ?? "-- W"
                        let etaStr = eta.map { "约 \($0.formattedRemaining)后充满" } ?? "充满时间计算中"
                        Text("\(pStr) · \(etaStr)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    } else {
                        let fullStr = appState.currentRangeEstimate.fullKm.map { String(format: " · 满电约 %.0f km", $0) } ?? ""
                        Text(String(format: "预估剩余 %.1f km%@", appState.displayRangeKm, fullStr))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(Color.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 10)

                // 2. 无框双列核心指标矩阵（对齐图 2：电压/充电电流、充电功率/电池温度、预计充满）
                LazyVGrid(
                    columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                    spacing: 24
                ) {
                    metricBlock(
                        title: "电压",
                        value: voltage.map { String(format: "%.1f", $0) } ?? "--",
                        unit: "V",
                        tint: .primary
                    )
                    metricBlock(
                        title: isCharging ? "充电电流" : "实时电流",
                        value: current.map { String(format: "%.1f", abs($0)) } ?? "0.0",
                        unit: "A",
                        tint: .primary
                    )
                    metricBlock(
                        title: isCharging ? "充电功率" : "实时功率",
                        value: powerW.map { String(format: "%.0f", $0) } ?? "0",
                        unit: "W",
                        tint: isCharging ? greenAccent : .primary
                    )
                    metricBlock(
                        title: "电池温度",
                        value: tempC.map { String(format: "%.0f", $0) } ?? "--",
                        unit: "°C",
                        tint: .primary
                    )
                    if isCharging {
                        metricBlock(
                            title: "预计充满",
                            value: eta?.formattedRemaining ?? "计算中",
                            unit: "",
                            tint: .primary
                        )
                    } else {
                        metricBlock(
                            title: "预估续航",
                            value: String(format: "%.1f", appState.displayRangeKm),
                            unit: "km",
                            tint: .blue
                        )
                    }
                    if let delta = liveBms?.cellDeltaMv {
                        metricBlock(
                            title: "电芯压差",
                            value: "\(delta)",
                            unit: "mV",
                            tint: delta > 50 ? .orange : greenAccent
                        )
                    }
                }
                .padding(.horizontal, 4)

                Divider().opacity(0.35)

                // 3. 中控电池
                VStack(alignment: .leading, spacing: 12) {
                    Text("中控电池")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                    HStack {
                        Text("电量")
                            .font(.body)
                            .foregroundStyle(Color.primary)
                        Spacer()
                        Text(centralSoc.map { "\($0)%" } ?? (vehicle?.isOnline == true ? "100%" : "--"))
                            .font(.body.weight(.medium).monospacedDigit())
                            .foregroundStyle(Color.primary)
                    }
                }
                .padding(.horizontal, 4)

                Divider().opacity(0.35)

                // 4. 充放电记录（点「全部 >」进入完整曲线与历史台账）
                VStack(alignment: .leading, spacing: 12) {
                    Text("充放电记录")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                    Button {
                        AppleHaptics.light()
                        path.append(.batteryHistory)
                    } label: {
                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("充电 \(summary.chargeSessions) 次 · 放电 \(summary.dischargeTrips) 趟")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                Text(String(format: "本月充入 %.1f kWh · 放出 %.1f kWh", summary.chargedKwh, summary.dischargedKwh))
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(Color.secondary)
                            }
                            Spacer()
                            HStack(spacing: 4) {
                                Text("全部")
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                            }
                            .font(.subheadline)
                            .foregroundStyle(Color.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)

                Divider().opacity(0.35)

                // 5. 健康度
                HStack {
                    Text("健康度")
                        .font(.body)
                        .foregroundStyle(Color.primary)
                    Spacer()
                    Text("\(healthPct)%")
                        .font(.body.weight(.medium).monospacedDigit())
                        .foregroundStyle(Color.primary)
                }
                .padding(.horizontal, 4)

                Divider().opacity(0.35)

                // 6. 快捷入口：电池参数设置 & 蓝牙 BMS 20S 单体
                VStack(spacing: 10) {
                    Button {
                        AppleHaptics.light()
                        path.append(.batteryParameters)
                    } label: {
                        HStack {
                            Label("电池铭牌参数与续航/充电校准", systemImage: "slider.horizontal.3")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        AppleHaptics.light()
                        path.append(.bmsDetail)
                    } label: {
                        HStack {
                            Label(bmsManager.isConnected ? "查看蓝牙 BMS 20S 单体实时数据" : "连接蓝牙电池 BMS 保护板", systemImage: "bolt.horizontal.circle")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(bmsManager.isConnected ? greenAccent : Color.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 40)
        }
        .background(pageBg.ignoresSafeArea())
        .appleScrollEdgeHaptics()
        .navigationTitle("电池")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            AppleHaptics.light()
            await Task { await appState.refreshCurrentVehicleDetail(silent: false) }.value
        }
    }

    private func metricBlock(title: String, value: String, unit: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.footnote)
                .foregroundStyle(Color.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value)
                    .font(.system(size: 30, weight: .regular, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                }
            }
        }
    }
}

/// 1:1 复刻 Z-Link 电池 BMS 实时详情页（20S 单体电压四列矩阵、MOS/均衡胶囊、6 路温度、剩余/总容量/循环/SOH）与外设扫描管理页
struct BmsHubAndDetailView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bmsManager = ExternalBmsManager.shared
    @State private var showScannerSheet = false

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                if bmsManager.isConnected, let r = bmsManager.reading {
                    zlinkBmsHeroCard(r)
                    zlinkCurrentPowerEtaRow(r)
                    zlinkMosAndCapacitySection(r)
                    zlinkTemperatureSection(r)
                    zlinkCellVoltagesMatrixSection(r)
                } else {
                    disconnectedHubCard
                }

                bmsDeviceManagementCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle(bmsManager.connectedDeviceName ?? "电池 BMS")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if bmsManager.isConnected {
                    Button("断开") {
                        bmsManager.disconnect(manual: true)
                    }
                    .font(.subheadline.weight(.semibold))
                } else {
                    Button("扫描") {
                        showScannerSheet = true
                        bmsManager.startScan()
                    }
                }
            }
        }
        .sheet(isPresented: $showScannerSheet) {
            BmsScannerSheet()
                .environmentObject(appState)
        }
    }

    // MARK: - 1. 顶部总压 + SOC + 容量进度主卡（对齐 ANT~BLE24EKCB-3A8L 截图）

    private func zlinkBmsHeroCard(_ r: ExternalBmsLiveReading) -> some View {
        let secAgo = max(0, Int(Date().timeIntervalSince(r.updatedAt)))
        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("\(r.familyName) · \(r.cellCount)S · \(r.chemistryName)")
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text("• \(r.stateBadgeText)")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        (r.isCharging ? Color.green : (r.isDischarging ? Color.orange : Color.secondary)).opacity(0.16),
                        in: Capsule()
                    )
                    .foregroundStyle(r.isCharging ? Color.green : (r.isDischarging ? Color.orange : Color.secondary))
            }

            HStack(alignment: .lastTextBaseline) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.2f", r.voltageV))
                        .font(.system(size: 46, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.primary)
                    Text("V")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(r.socPercent)")
                        .font(.system(size: 32, weight: .bold, design: .rounded))
                        .foregroundStyle(.green)
                    Text("%")
                        .font(.headline)
                        .foregroundStyle(Color.secondary)
                }
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule()
                        .fill(Color.green)
                        .frame(width: max(8, geo.size.width * CGFloat(min(100, max(0, r.socPercent))) / 100.0))
                }
            }
            .frame(height: 8)

            HStack {
                Text(String(format: "剩余 %.1f / %.1f Ah", r.remainingAh, r.capacityAh))
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                Spacer()
                Text("收 \(bmsManager.rxFrameCount) 帧 · 发 \(bmsManager.txFrameCount) 帧 · \(secAgo) 秒前")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(18)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    // MARK: - 2. 电流 / 功率 / 剩余充电时间三格

    private func zlinkCurrentPowerEtaRow(_ r: ExternalBmsLiveReading) -> some View {
        let eta = appState.currentChargeEta
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                Text("电流").font(.caption).foregroundStyle(Color.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(String(format: "%.2f", r.currentA))
                        .font(.title2.bold())
                        .foregroundStyle(r.currentA <= 0 ? Color.green : Color.primary)
                    Text("A").font(.caption).foregroundStyle(Color.secondary)
                }
                Text(r.currentA < -0.05 ? "充电" : (r.currentA > 0.05 ? "放电" : "静置"))
                    .font(.caption2).foregroundStyle(Color.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text("功率").font(.caption).foregroundStyle(Color.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(r.powerW)")
                        .font(.title2.bold())
                        .foregroundStyle(Color.primary)
                    Text("W").font(.caption).foregroundStyle(Color.secondary)
                }
                Text(r.powerW < 0 ? "回充/充入" : "输出")
                    .font(.caption2).foregroundStyle(Color.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text("剩余充电").font(.caption).foregroundStyle(Color.secondary)
                Text(eta?.formattedRemaining ?? "--")
                    .font(.headline.bold())
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                Text(eta.map { "预计 \($0.formattedFinishClock) 满" } ?? "未在充电")
                    .font(.caption2).foregroundStyle(Color.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    // MARK: - 3. MOS 状态胶囊 + 剩余容量 / 总容量 / 循环 / 健康度四格

    private func zlinkMosAndCapacitySection(_ r: ExternalBmsLiveReading) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("状态")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.secondary)

            HStack(spacing: 8) {
                mosPill(title: "充电 MOS", isOn: r.chargeMosOn)
                mosPill(title: "放电 MOS", isOn: r.dischargeMosOn)
                mosPill(title: "均衡", isOn: r.balanceOn, activeTint: .orange)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                smallStatBox(title: "剩余容量", value: String(format: "%.1f", r.remainingAh), unit: "Ah")
                smallStatBox(title: "总容量", value: String(format: "%.1f", r.capacityAh), unit: "Ah")
                smallStatBox(title: "循环", value: r.cycleCount.map { "≈\($0)" } ?? "--", unit: "次")
                smallStatBox(title: "健康度", value: "\(r.sohPercent ?? 100)", unit: "%")
            }
        }
    }

    private func mosPill(title: String, isOn: Bool?, activeTint: Color = .green) -> some View {
        let on = isOn == true
        let text = isOn == nil ? "\(title) --" : "\(title) \(on ? "开" : "关")"
        return Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background((on ? activeTint : Color.secondary).opacity(0.15), in: Capsule())
            .foregroundStyle(on ? activeTint : Color.secondary)
    }

    private func smallStatBox(title: String, value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption2).foregroundStyle(Color.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.headline.bold()).foregroundStyle(Color.primary).lineLimit(1)
                Text(unit).font(.caption2).foregroundStyle(Color.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: - 4. 温度矩阵（MOS / 均衡 / T1 ~ T4）

    private func zlinkTemperatureSection(_ r: ExternalBmsLiveReading) -> some View {
        var items: [(String, Double?)] = [
            ("MOS", r.mosTempC),
            ("均衡", r.balanceTempC ?? r.mosTempC),
        ]
        for (idx, t) in r.probeTempsC.prefix(4).enumerated() {
            items.append(("T\(idx + 1)", t))
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("温度")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if let maxT = r.maxTempC {
                    Text(String(format: "最高 %.0f°", maxT))
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, pair in
                    VStack(spacing: 4) {
                        Text(pair.0).font(.caption2).foregroundStyle(Color.secondary)
                        Text(pair.1.map { String(format: "%.0f°", $0) } ?? "--")
                            .font(.headline.bold())
                            .foregroundStyle(Color.primary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }

    // MARK: - 5. 20S 单体电压四列矩阵（最高单体橙色高亮，最低单体蓝色高亮，显示均压与压差 mV）

    private func zlinkCellVoltagesMatrixSection(_ r: ExternalBmsLiveReading) -> some View {
        let hiIdx = r.maxCellIndex
        let loIdx = r.minCellIndex

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("单体电压")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                Spacer()
                if let avg = r.avgCellV, let delta = r.cellDeltaMv {
                    Text(String(format: "平均 %.3f V · 压差 %d mV", avg, delta))
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                ForEach(Array(r.cellVoltages.enumerated()), id: \.offset) { idx, volts in
                    let color: Color = {
                        if idx == hiIdx && r.cellDeltaMv ?? 0 > 0 { return .orange }
                        if idx == loIdx && r.cellDeltaMv ?? 0 > 0 { return .blue }
                        return .primary
                    }()
                    VStack(spacing: 4) {
                        Text("\(idx + 1)")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                        Text(String(format: "%.3f", volts))
                            .font(.system(.subheadline, design: .rounded).weight(.bold))
                            .foregroundStyle(color)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }

    // MARK: - 未连接引导与设备关联卡片

    private var disconnectedHubCard: some View {
        VStack(spacing: 14) {
            Image(systemName: "bolt.horizontal.circle.fill")
                .font(.system(size: 46))
                .foregroundStyle(Color.accentColor)
            Text(bmsManager.isConnecting ? "正在连接保护板…" : "尚未连接蓝牙电池 BMS")
                .font(.headline)
            Text(bmsManager.statusText)
                .font(.caption)
                .foregroundStyle(Color.secondary)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                if let rem = bmsManager.rememberedDevice {
                    Button {
                        bmsManager.connect(device: rem, bindVin: appState.selectedVehicle?.vinNo)
                    } label: {
                        Label("重连 \(rem.name)", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button {
                    showScannerSheet = true
                    bmsManager.startScan()
                } label: {
                    Label("扫描添加设备", systemImage: "plus.circle.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(22)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var bmsDeviceManagementCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("已绑定设备与说明")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.secondary)

            if let rem = bmsManager.rememberedDevice {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(bmsManager.isConnected ? .green : .blue)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(rem.name).font(.subheadline.weight(.semibold))
                        Text("\(rem.familyLabel) · 归属 VIN …\(String((rem.boundVin ?? appState.selectedVehicle?.vinNo ?? "当前车辆").suffix(6)))")
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Menu {
                        if let vin = appState.selectedVehicle?.vinNo {
                            Button("关联到当前车 (…\(vehicleSuffix(vin)))") {
                                bmsManager.bindRememberedToVin(vin)
                                appState.showToast("已绑定至当前车辆")
                            }
                        }
                        Button("更换其它保护板") {
                            showScannerSheet = true
                            bmsManager.startScan()
                        }
                        Button("删除已保存保护板", role: .destructive) {
                            bmsManager.forgetRemembered()
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                    }
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }

            Text("连接保护板收到真实串数与总容量（如 20S · 70.0Ah）后，会自动覆盖并持久化「电池参数」中的额定电压与容量，打开 App 或回到前台时自动静默重连。全程仅发送只读遥测帧，绝不改动保护板参数。")
                .font(.caption2)
                .foregroundStyle(Color.secondary)
        }
    }

    private func vehicleSuffix(_ vin: String) -> String {
        String(vin.suffix(6))
    }
}

private struct BmsScannerSheet: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var bmsManager = ExternalBmsManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text(bmsManager.statusText)
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        if bmsManager.isScanning {
                            ProgressView()
                        }
                    }
                }

                Section("附近的保护板") {
                    if bmsManager.discoveredDevices.isEmpty {
                        Text("正在搜索 ANT / JK / JBD 蓝牙保护板…")
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                    } else {
                        ForEach(bmsManager.discoveredDevices) { item in
                            Button {
                                bmsManager.connect(device: item, bindVin: appState.selectedVehicle?.vinNo)
                                dismiss()
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name)
                                            .font(.body.weight(.semibold))
                                            .foregroundStyle(Color.primary)
                                        Text("\(item.familyLabel) · 信号 \(item.rssi) dBm")
                                            .font(.caption)
                                            .foregroundStyle(Color.secondary)
                                    }
                                    Spacer()
                                    Text("连接")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("添加电池 BMS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        bmsManager.stopScan()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(bmsManager.isScanning ? "停止" : "重新扫描") {
                        if bmsManager.isScanning { bmsManager.stopScan() } else { bmsManager.startScan() }
                    }
                }
            }
        }
    }
}

/// 1:1 复刻 Z-Link「电池参数」页（额定能量 kWh、软件估算续航学习进度条、铭牌 V×Ah 自动覆盖持久化、充电时间自学习修正、时间校准滑块与清空参数）
struct BatteryParametersAndLedgerView: View {
    @EnvironmentObject private var appState: NativeAppState
    @ObservedObject private var batteryStore = BatteryAndRangeStore.shared

    @State private var draft = VehicleBatteryPreferences()
    @State private var voltageText = "72"
    @State private var capacityText = "70"
    @State private var cellsText = "20"
    @State private var customRangeText = "120"
    @State private var showClearConfirm = false
    @State private var hasLoaded = false

    var body: some View {
        let est = appState.currentRangeEstimate
        let cal = appState.currentChargeCalibration
        let vin = appState.selectedVehicle?.vinNo ?? ""

        ScrollView {
            LazyVStack(spacing: 16) {
                // 1. 额定能量 kWh 主卡
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(String(format: "%.2f", draft.ratedKwh))
                                .font(.system(size: 46, weight: .bold, design: .rounded))
                            Text("kWh")
                                .font(.title3.weight(.medium))
                                .foregroundStyle(Color.secondary)
                        }
                        Spacer()
                        Text(
                            draft.userLockedNominalVoltage
                                ? (draft.autoSyncedFromBms ? "BMS 已同步 · 电压锁定" : "额定电压已锁定")
                                : (draft.autoSyncedFromBms ? "BMS 已自动校准" : "额定能量")
                        )
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }
                    Text("总能量同时供「充电剩余时间」与「软件估算续航冷启动基准」使用；连接蓝牙保护板后会自动按真实串数与总容量覆盖并持久化。")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 2. 软件估算续航精准自学习进度卡
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("续航来源与自学习进度")
                            .font(.headline)
                        Spacer()
                        Picker("续航来源", selection: $draft.rangeMode) {
                            ForEach(RangeDisplayMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .labelsHidden()
                    }

                    if draft.rangeMode == .custom {
                        HStack {
                            Text("自定义满电续航 (km)")
                                .font(.subheadline)
                            Spacer()
                            TextField("120", text: $customRangeText)
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                                .padding(8)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    // 自学习进度条
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("软件续航自学习完成度")
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                            Spacer()
                            Text("\(est.learningProgressPct)%（累计实测放电 \(String(format: "%.1f", est.totalLearnedSocDrop))% / 40%）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        ProgressView(value: Double(est.learningProgressPct), total: 100.0)
                            .tint(est.learningProgressPct >= 100 ? .green : .blue)
                    }

                    HStack(spacing: 12) {
                        miniInfo("估算满电", est.fullKm.map { String(format: "%.1f km", $0) } ?? "--")
                        miniInfo("实测能耗", est.whPerKm.map { String(format: "%.1f Wh/km", $0) } ?? "42.0 Wh/km")
                        miniInfo("每 10% 电", est.kmPerTenPercent.map { String(format: "%.1f km", $0) } ?? "--")
                        miniInfo("学习段数", "\(est.segmentCount) 段")
                    }

                    Text("注：主页面与灵动岛/桌面小组件严格共享同一续航来源并预留 5% 护池底电；单段骑行满 1.2 km 且掉电 ≥1.5% 即自动推进学习并动态修正续航。")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 3. 铭牌参数（额定电压 × 容量 + 串数 + 双电）
                VStack(alignment: .leading, spacing: 12) {
                    Text("铭牌参数")
                        .font(.headline)

                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("额定电压").font(.caption).foregroundStyle(Color.secondary)
                            HStack {
                                TextField("72", text: $voltageText)
                                    .keyboardType(.decimalPad)
                                    .font(.title3.bold())
                                Text("V").foregroundStyle(Color.secondary)
                            }
                            .padding(12)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        }

                        Text("×").font(.headline).foregroundStyle(Color.secondary).padding(.top, 18)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("额定容量").font(.caption).foregroundStyle(Color.secondary)
                            HStack {
                                TextField("70", text: $capacityText)
                                    .keyboardType(.decimalPad)
                                    .font(.title3.bold())
                                Text("Ah").foregroundStyle(Color.secondary)
                            }
                            .padding(12)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }

                    HStack {
                        Text("电芯串数（1–40）")
                            .font(.subheadline)
                        Spacer()
                        TextField("20", text: $cellsText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 72)
                            .padding(8)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10))
                    }

                    Toggle("模拟双电（功率与能量按 2 倍展示）", isOn: $draft.dualBatteryDisplay)
                        .font(.subheadline)

                    Button {
                        applyTextInputsAndSave(vin: vin)
                    } label: {
                        Text("保存电池铭牌参数")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(.white)
                    }
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 4. Z-Link 同款充电时间修正 + 时间校准滑块
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: $draft.chargeCorrectionEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("充电时间修正").font(.headline)
                            Text("按本机历史充电记录自学习推算").font(.caption).foregroundStyle(Color.secondary)
                        }
                    }

                    Text(
                        cal.calibratedSpanPct > 0
                            ? "已校准 \(cal.calibratedSpanPct)% 的电量区间，充入效率约 \(cal.efficiencyPct ?? 105)%。\(cal.hasCvCurve ? "已学习 85% 以上恒压涓流降功率曲线。" : "暂未覆盖 85% 以上恒压段，末端暂用默认涓流曲线。")"
                            : "开启后将在充电期间自动记录充入功率与电量爬升速率，越充越准。"
                    )
                    .font(.caption)
                    .foregroundStyle(Color.secondary)

                    Divider()

                    HStack {
                        Text("时间校准")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text(String(format: "× %.2f", draft.chargeTimeScale))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    }

                    Slider(value: $draft.chargeTimeScale, in: 0.50...2.00, step: 0.05)

                    Text("默认 ×1.00 原值显示；若预计时间比实际偏短往右拖，偏长往左拖。")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .padding(18)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous))

                // 5. 充放电台账与历史趋势入口 + 清空参数按钮
                NavigationLink(value: NativeRoute.batteryHistory) {
                    HStack {
                        Label("查看充放电历史与电压/温度曲线", systemImage: "chart.xyaxis.line")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    }
                    .padding(16)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Text("清空电池参数")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 40)
        }
        .background(Color(.systemGroupedBackground))
        .appleScrollEdgeHaptics()
        .navigationTitle("电池参数")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadFromStore()
        }
        .onChange(of: voltageText) { _, newValue in
            guard hasLoaded else { return }
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let v = Double(trimmed), (12.0...200.0).contains(v),
                  abs(v - draft.nominalVoltageV) >= 0.05 else { return }
            draft.nominalVoltageV = v
            draft.userLockedNominalVoltage = true
            saveImmediately()
        }
        .onChange(of: capacityText) { _, newValue in
            guard hasLoaded else { return }
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let ah = Double(trimmed), (5.0...400.0).contains(ah),
                  abs(ah - draft.capacityAh) >= 0.05 else { return }
            draft.capacityAh = ah
            saveImmediately()
        }
        .onChange(of: cellsText) { _, newValue in
            guard hasLoaded else { return }
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let c = Int(trimmed), (1...40).contains(c),
                  c != draft.seriesCells else { return }
            draft.seriesCells = c
            saveImmediately()
        }
        .onChange(of: customRangeText) { _, newValue in
            guard hasLoaded else { return }
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let cr = Double(trimmed), (15.0...500.0).contains(cr),
                  abs(cr - draft.customFullRangeKm) >= 0.05 else { return }
            draft.customFullRangeKm = cr
            saveImmediately()
        }
        .onChange(of: draft.rangeMode) { _, _ in
            guard hasLoaded else { return }
            AppleHaptics.selection()
            saveImmediately()
        }
        .onChange(of: draft.dualBatteryDisplay) { _, _ in
            guard hasLoaded else { return }
            AppleHaptics.light()
            saveImmediately()
        }
        .onChange(of: draft.chargeCorrectionEnabled) { _, _ in
            guard hasLoaded else { return }
            AppleHaptics.light()
            saveImmediately()
        }
        .onChange(of: draft.chargeTimeScale) { _, _ in
            guard hasLoaded else { return }
            AppleHaptics.selection()
            saveImmediately()
        }
        .alert("确认清空电池参数？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空并恢复默认", role: .destructive) {
                guard let v = appState.selectedVehicle else { return }
                batteryStore.clearBatteryParameters(for: v.vinNo)
                loadFromStore()
                appState.recomputeDerivedMetrics()
                appState.synchronizeWidgetsAndLiveActivity()
                appState.showToast("已恢复默认电池参数")
            }
        } message: {
            Text("将恢复 72V × 70Ah 默认铭牌与 ×1.00 时间校准倍率（下次连接蓝牙 BMS 时仍会自动同步真实数据）。")
        }
    }

    private func miniInfo(_ label: String, _ val: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(Color.secondary)
            Text(val).font(.caption.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func loadFromStore() {
        hasLoaded = false
        let p = appState.currentBatteryPrefs
        draft = p
        voltageText = String(format: p.nominalVoltageV.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f" : "%.1f", p.nominalVoltageV)
        capacityText = String(format: p.capacityAh.truncatingRemainder(dividingBy: 1) == 0 ? "%.0f" : "%.1f", p.capacityAh)
        cellsText = p.seriesCells.map(String.init) ?? ""
        customRangeText = String(format: "%.0f", p.customFullRangeKm)
        DispatchQueue.main.async {
            hasLoaded = true
        }
    }

    private func applyTextInputsAndSave(vin: String) {
        guard !vin.isEmpty else { return }
        AppleHaptics.medium()
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if let v = Double(voltageText.trimmingCharacters(in: .whitespacesAndNewlines)), (12.0...200.0).contains(v) {
            draft.nominalVoltageV = v
            draft.userLockedNominalVoltage = true
        }
        if let ah = Double(capacityText.trimmingCharacters(in: .whitespacesAndNewlines)), (5.0...400.0).contains(ah) {
            draft.capacityAh = ah
        }
        if let c = Int(cellsText.trimmingCharacters(in: .whitespacesAndNewlines)), (1...40).contains(c) {
            draft.seriesCells = c
        }
        if let cr = Double(customRangeText.trimmingCharacters(in: .whitespacesAndNewlines)), (15.0...500.0).contains(cr) {
            draft.customFullRangeKm = cr
        }
        saveImmediately()
        appState.showToast("电池参数已保存并锁定，不会被蓝牙改写")
    }

    private func saveImmediately() {
        guard let v = appState.selectedVehicle else { return }
        if let cr = Double(customRangeText.trimmingCharacters(in: .whitespacesAndNewlines)), (15.0...500.0).contains(cr) {
            draft.customFullRangeKm = cr
        }
        batteryStore.savePreferences(draft, for: v.vinNo, currentEstimate: appState.currentRangeEstimate)
        appState.recomputeDerivedMetrics()
        appState.synchronizeWidgetsAndLiveActivity()
    }
}
