import CoreGraphics
import CoreLocation
import Foundation
import UIKit

/// 供 1024×600 离屏仪表渲染器使用的不可变快照（在主线程极速采集，避免跨线程竞态）
struct DashRenderSnapshot {
    let source: CastSessionManager.CastSource
    let vehicleName: String
    let soc: Int
    let rangeKm: Int
    let voltageV: Double?
    let currentA: Double?
    let powerW: Double?
    let cellDeltaMv: Int?
    let tempC: Double?
    let speedKph: Double
    let isOnline: Bool
    let bleAuthenticated: Bool
    let bmsConnected: Bool
    let destinationName: String?
    let turnSymbolName: String
    let instruction: String
    let roadName: String
    let distanceToNextTurnMeters: Int
    let remainingDistanceMeters: Int
    let polyline: [CLLocationCoordinate2D]
    let riderCoord: CLLocationCoordinate2D?
    let headingDeg: Double
    let clockText: String

    @MainActor
    static func capture(source: CastSessionManager.CastSource) -> DashRenderSnapshot {
        let app = AppState.shared
        let navi = AmapNavigationManager.shared
        let ble = BLEVehicleManager.shared
        let bms = AntBMSManager.shared
        let v = app.selectedVehicle

        // 优先使用车机 BLE 实时车速，否则使用 GPS 速度，并叠加后轮胎径修正系数
        let rawSpeed: Double = {
            if ble.isAuthenticated, let bleSpd = ble.telemetry.speedKph {
                return Double(bleSpd)
            }
            return max(0, navi.currentSpeedKph)
        }()

        let df = DateFormatter()
        df.dateFormat = "HH:mm"

        return DashRenderSnapshot(
            source: source,
            vehicleName: v?.name ?? "AE3 Pro",
            soc: v?.soc ?? 0,
            rangeKm: v?.rangeKm ?? 0,
            voltageV: bms.reading?.voltageV ?? v?.voltage,
            currentA: bms.reading?.currentA ?? v?.current,
            powerW: bms.reading?.powerW ?? v?.powerW,
            cellDeltaMv: bms.reading?.cellDeltaMv,
            tempC: bms.reading?.maxTempC ?? v?.batteryTempC,
            speedKph: app.corrected(rawSpeed),
            isOnline: v?.isOnline ?? false,
            bleAuthenticated: ble.isAuthenticated,
            bmsConnected: bms.isConnected,
            destinationName: navi.activePlan?.destinationName,
            turnSymbolName: navi.currentStep?.turnSymbolName ?? "arrow.up",
            instruction: navi.currentStep?.instruction ?? "",
            roadName: navi.currentStep?.roadName ?? "",
            distanceToNextTurnMeters: navi.distanceToNextTurnMeters,
            remainingDistanceMeters: navi.remainingDistanceMeters,
            polyline: navi.activePlan?.fullPolyline ?? [],
            riderCoord: navi.currentGcjCoord,
            headingDeg: navi.currentHeading,
            clockText: df.string(from: Date())
        )
    }
}

/// 极核 AE3 Pro 6.2 寸仪表专用离屏渲染器（原生输出 1024×600 或 800×480 纯黑 OLED 画面）
enum DashFrameRenderer {
    static func render(snapshot: DashRenderSnapshot, width: Int = 1024, height: Int = 600) -> UIImage {
        let size = CGSize(width: CGFloat(width), height: CGFloat(height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            // 纯黑 OLED 底色
            UIColor.black.setFill()
            cg.fill(CGRect(origin: .zero, size: size))

            // 统一以 1024×600 逻辑坐标系绘制，800×480 自动等比缩放
            cg.saveGState()
            cg.scaleBy(x: size.width / 1024.0, y: size.height / 600.0)
            switch snapshot.source {
            case .navigation:
                drawNavigationDashboard(cg: cg, snap: snapshot)
            case .twinDash, .screenMirror:
                drawTwinDashboard(cg: cg, snap: snapshot)
            }
            cg.restoreGState()
        }
    }

    // MARK: - 模式 1：高德自绘导航仪表画面（1024×600 左指引卡 + 右矢量轨迹图）

    private static func drawNavigationDashboard(cg: CGContext, snap: DashRenderSnapshot) {
        let cardBg = UIColor(red: 16/255, green: 20/255, blue: 28/255, alpha: 1)
        let cardStroke = UIColor(red: 56/255, green: 189/255, blue: 248/255, alpha: 0.28)
        let cyan = UIColor(red: 56/255, green: 189/255, blue: 248/255, alpha: 1)
        let blue = UIColor(red: 59/255, green: 130/255, blue: 246/255, alpha: 1)
        let green = UIColor(red: 34/255, green: 197/255, blue: 94/255, alpha: 1)
        let amber = UIColor(red: 245/255, green: 158/255, blue: 11/255, alpha: 1)

        // 左侧指引主卡（396×552）
        let leftRect = CGRect(x: 24, y: 24, width: 396, height: 552)
        fillRoundedRect(cg: cg, rect: leftRect, radius: 26, fill: cardBg, stroke: cardStroke, lineWidth: 1.5)

        // 顶部状态栏：车型名 + 时间
        drawText(snap.vehicleName, in: CGRect(x: 48, y: 44, width: 220, height: 32), font: .systemFont(ofSize: 22, weight: .bold), color: .white)
        drawText(snap.clockText, in: CGRect(x: 290, y: 44, width: 106, height: 32), font: .monospacedDigitSystemFont(ofSize: 22, weight: .semibold), color: UIColor(white: 0.72, alpha: 1), alignment: .right)

        if let dest = snap.destinationName, !dest.isEmpty {
            // 转向大图标
            let cfg = UIImage.SymbolConfiguration(pointSize: 78, weight: .bold)
            if let sym = UIImage(systemName: snap.turnSymbolName, withConfiguration: cfg)?.withTintColor(cyan, renderingMode: .alwaysOriginal) {
                let symSize = sym.size
                let sx = 48 + max(0, (112 - symSize.width) * 0.5)
                let sy = 104 + max(0, (112 - symSize.height) * 0.5)
                sym.draw(in: CGRect(x: sx, y: sy, width: symSize.width, height: symSize.height))
            }

            // 距下一路口距离
            let distText = formatMeters(snap.distanceToNextTurnMeters)
            drawText(distText, in: CGRect(x: 174, y: 120, width: 226, height: 64), font: .monospacedDigitSystemFont(ofSize: 50, weight: .bold), color: .white)
            drawText(snap.roadName.isEmpty ? "前方路口" : snap.roadName, in: CGRect(x: 174, y: 186, width: 226, height: 30), font: .systemFont(ofSize: 20, weight: .medium), color: cyan)

            // 中文转向提示（最多 2 行）
            let hint = snap.instruction.isEmpty ? "沿规划路线继续行驶" : snap.instruction
            drawText(hint, in: CGRect(x: 48, y: 244, width: 348, height: 84), font: .systemFont(ofSize: 26, weight: .semibold), color: .white, lines: 2)

            // 剩余里程与目的地
            let remainText = "剩余 \(formatMeters(snap.remainingDistanceMeters))"
            drawText(remainText, in: CGRect(x: 48, y: 344, width: 348, height: 32), font: .monospacedDigitSystemFont(ofSize: 23, weight: .semibold), color: green)
            drawText("终点：\(dest)", in: CGRect(x: 48, y: 382, width: 348, height: 28), font: .systemFont(ofSize: 18, weight: .regular), color: UIColor(white: 0.65, alpha: 1))
        } else {
            // 未选路线时的导航待命态：醒目实时车速 + 提示
            let spdStr = String(format: "%.0f", snap.speedKph)
            drawText(spdStr, in: CGRect(x: 48, y: 118, width: 348, height: 136), font: .monospacedDigitSystemFont(ofSize: 122, weight: .bold), color: .white, alignment: .center)
            drawText("km/h", in: CGRect(x: 48, y: 254, width: 348, height: 30), font: .systemFont(ofSize: 24, weight: .semibold), color: cyan, alignment: .center)
            drawText("高德导航直推已连接", in: CGRect(x: 48, y: 314, width: 348, height: 32), font: .systemFont(ofSize: 22, weight: .semibold), color: green, alignment: .center)
            drawText("在手机「导航」页搜索目的地即可同步路线", in: CGRect(x: 48, y: 354, width: 348, height: 54), font: .systemFont(ofSize: 17, weight: .regular), color: UIColor(white: 0.62, alpha: 1), alignment: .center, lines: 2)
        }

        // 左卡底部 3 联车况条：车速 / 电量 / 续航
        let dividerY: CGFloat = 446
        cg.setStrokeColor(UIColor(white: 1, alpha: 0.12).cgColor)
        cg.setLineWidth(1)
        cg.move(to: CGPoint(x: 48, y: dividerY))
        cg.addLine(to: CGPoint(x: 396, y: dividerY))
        cg.strokePath()

        let socColor = snap.soc <= 20 ? UIColor.systemRed : (snap.soc <= 50 ? amber : green)
        drawMetricColumn(title: "车速", value: "\(Int(snap.speedKph.rounded()))", unit: "km/h", x: 48, y: 466, width: 110, valueColor: .white)
        drawMetricColumn(title: "电量", value: "\(snap.soc)%", unit: "", x: 164, y: 466, width: 110, valueColor: socColor)
        drawMetricColumn(title: "续航", value: "\(snap.rangeKm)", unit: "km", x: 280, y: 466, width: 116, valueColor: blue)

        // 右侧矢量导航地图面板（560×552）
        let mapRect = CGRect(x: 440, y: 24, width: 560, height: 552)
        fillRoundedRect(cg: cg, rect: mapRect, radius: 26, fill: UIColor(red: 10/255, green: 14/255, blue: 22/255, alpha: 1), stroke: UIColor(white: 1, alpha: 0.1), lineWidth: 1)

        cg.saveGState()
        UIBezierPath(roundedRect: mapRect, cornerRadius: 26).addClip()
        drawMapGrid(cg: cg, rect: mapRect)

        if snap.polyline.count >= 2 {
            drawRouteVectorMap(cg: cg, rect: mapRect, snap: snap, cyan: cyan, green: green, amber: amber, blue: blue)
        } else {
            drawStandbyRadar(cg: cg, rect: mapRect, snap: snap, cyan: cyan, blue: blue)
        }
        cg.restoreGState()
    }

    // MARK: - 模式 2：AE3 Pro 孪生实时仪表（1024×600）

    private static func drawTwinDashboard(cg: CGContext, snap: DashRenderSnapshot) {
        let cyan = UIColor(red: 56/255, green: 189/255, blue: 248/255, alpha: 1)
        let blue = UIColor(red: 59/255, green: 130/255, blue: 246/255, alpha: 1)
        let green = UIColor(red: 34/255, green: 197/255, blue: 94/255, alpha: 1)
        let amber = UIColor(red: 245/255, green: 158/255, blue: 11/255, alpha: 1)
        let cardBg = UIColor(red: 16/255, green: 20/255, blue: 28/255, alpha: 1)

        // 顶部状态栏
        drawText("\(snap.vehicleName) · 孪生仪表", in: CGRect(x: 32, y: 24, width: 420, height: 34), font: .systemFont(ofSize: 24, weight: .bold), color: .white)
        drawStatusBadge(cg: cg, text: "4G", active: snap.isOnline, activeColor: green, x: 640, y: 26)
        drawStatusBadge(cg: cg, text: "BLE", active: snap.bleAuthenticated, activeColor: cyan, x: 716, y: 26)
        drawStatusBadge(cg: cg, text: "BMS", active: snap.bmsConnected, activeColor: blue, x: 798, y: 26)
        drawText(snap.clockText, in: CGRect(x: 880, y: 24, width: 112, height: 34), font: .monospacedDigitSystemFont(ofSize: 26, weight: .bold), color: .white, alignment: .right)

        // 中央速度表弧环
        let center = CGPoint(x: 512, y: 318)
        let radius: CGFloat = 178
        let startAngle = CGFloat.pi * 0.78
        let endAngle = CGFloat.pi * 2.22
        let speedRatio = min(1.0, max(0.0, snap.speedKph / 90.0))

        // 背景弧
        let bgArc = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        bgArc.lineWidth = 18
        bgArc.lineCapStyle = .round
        UIColor(white: 1, alpha: 0.1).setStroke()
        bgArc.stroke()

        // 进度发光弧
        let curEnd = startAngle + (endAngle - startAngle) * CGFloat(max(0.02, speedRatio))
        let glowArc = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle, endAngle: curEnd, clockwise: true)
        glowArc.lineWidth = 28
        glowArc.lineCapStyle = .round
        cyan.withAlphaComponent(0.24).setStroke()
        glowArc.stroke()

        let fgArc = UIBezierPath(arcCenter: center, radius: radius, startAngle: startAngle, endAngle: curEnd, clockwise: true)
        fgArc.lineWidth = 16
        fgArc.lineCapStyle = .round
        cyan.setStroke()
        fgArc.stroke()

        // 中央速度大字
        drawText("\(Int(snap.speedKph.rounded()))", in: CGRect(x: 332, y: 218, width: 360, height: 150), font: .monospacedDigitSystemFont(ofSize: 142, weight: .bold), color: .white, alignment: .center)
        drawText("km/h", in: CGRect(x: 332, y: 374, width: 360, height: 34), font: .systemFont(ofSize: 26, weight: .semibold), color: cyan, alignment: .center)

        // 左侧三张指标卡
        let socColor = snap.soc <= 20 ? UIColor.systemRed : (snap.soc <= 50 ? amber : green)
        drawSideCard(cg: cg, rect: CGRect(x: 28, y: 96, width: 252, height: 146), bg: cardBg, title: "剩余电量", value: "\(snap.soc)%", accent: socColor)
        drawSideCard(cg: cg, rect: CGRect(x: 28, y: 260, width: 252, height: 146), bg: cardBg, title: "预估续航", value: "\(snap.rangeKm) km", accent: blue)
        let pwrText = snap.powerW.map { String(format: "%.0f W", abs($0)) } ?? "-- W"
        drawSideCard(cg: cg, rect: CGRect(x: 28, y: 424, width: 252, height: 146), bg: cardBg, title: "实时功率", value: pwrText, accent: amber)

        // 右侧三张指标卡
        let voltText = snap.voltageV.map { String(format: "%.1f V", $0) } ?? "-- V"
        let currText = snap.currentA.map { String(format: "%.1f A", $0) } ?? "-- A"
        let subRight = snap.cellDeltaMv.map { "ANT 压差 \($0) mV" } ?? (snap.tempC.map { String(format: "电池温度 %.0f ℃", $0) } ?? "--")
        drawSideCard(cg: cg, rect: CGRect(x: 744, y: 96, width: 252, height: 146), bg: cardBg, title: "电池总压", value: voltText, accent: cyan)
        drawSideCard(cg: cg, rect: CGRect(x: 744, y: 260, width: 252, height: 146), bg: cardBg, title: "母线电流", value: currText, accent: .white)
        drawSideCard(cg: cg, rect: CGRect(x: 744, y: 424, width: 252, height: 146), bg: cardBg, title: "保护板健康", value: subRight, accent: green, smallValue: true)
    }

    // MARK: - 矢量轨迹与雷达绘制辅助

    private static func drawMapGrid(cg: CGContext, rect: CGRect) {
        cg.setStrokeColor(UIColor(white: 1, alpha: 0.05).cgColor)
        cg.setLineWidth(1)
        var x = rect.minX + 40
        while x < rect.maxX {
            cg.move(to: CGPoint(x: x, y: rect.minY))
            cg.addLine(to: CGPoint(x: x, y: rect.maxY))
            x += 56
        }
        var y = rect.minY + 40
        while y < rect.maxY {
            cg.move(to: CGPoint(x: rect.minX, y: y))
            cg.addLine(to: CGPoint(x: rect.maxX, y: y))
            y += 56
        }
        cg.strokePath()
    }

    private static func drawRouteVectorMap(
        cg: CGContext,
        rect: CGRect,
        snap: DashRenderSnapshot,
        cyan: UIColor,
        green: UIColor,
        amber: UIColor,
        blue: UIColor
    ) {
        let coords = snap.polyline
        let lats = coords.map(\.latitude)
        let lons = coords.map(\.longitude)
        guard let minLat = lats.min(), let maxLat = lats.max(),
              let minLon = lons.min(), let maxLon = lons.max() else { return }

        let midLatRad = ((minLat + maxLat) * 0.5) * .pi / 180.0
        let cosLat = max(0.2, cos(midLatRad))
        let spanX = max((maxLon - minLon) * cosLat, 1e-5)
        let spanY = max(maxLat - minLat, 1e-5)

        let pad: CGFloat = 54
        let availW = rect.width - pad * 2
        let availH = rect.height - pad * 2
        let scale = min(availW / CGFloat(spanX), availH / CGFloat(spanY))
        let drawW = CGFloat(spanX) * scale
        let drawH = CGFloat(spanY) * scale
        let ox = rect.minX + (rect.width - drawW) * 0.5
        let oy = rect.minY + (rect.height - drawH) * 0.5

        func mapPoint(_ c: CLLocationCoordinate2D) -> CGPoint {
            let x = ox + CGFloat((c.longitude - minLon) * cosLat) * scale
            let y = oy + (drawH - CGFloat(c.latitude - minLat) * scale)
            return CGPoint(x: x, y: y)
        }

        let pts = coords.map(mapPoint)
        let path = UIBezierPath()
        path.move(to: pts[0])
        for p in pts.dropFirst() { path.addLine(to: p) }
        path.lineCapStyle = .round
        path.lineJoinStyle = .round

        // 外层发光青色路径
        path.lineWidth = 16
        cyan.withAlphaComponent(0.25).setStroke()
        path.stroke()

        // 核心青色主路径
        path.lineWidth = 6
        cyan.setStroke()
        path.stroke()

        // 起点绿点 + 终点橙点
        drawDot(cg: cg, at: pts[0], radius: 8, color: green)
        drawDot(cg: cg, at: pts[pts.count - 1], radius: 9, color: amber)

        // 当前位置光圈
        if let rider = snap.riderCoord {
            let rp = mapPoint(rider)
            if rect.insetBy(dx: 10, dy: 10).contains(rp) {
                drawDot(cg: cg, at: rp, radius: 16, color: blue.withAlphaComponent(0.32))
                drawDot(cg: cg, at: rp, radius: 8, color: .white)
                drawDot(cg: cg, at: rp, radius: 5, color: blue)
            }
        }
    }

    private static func drawStandbyRadar(cg: CGContext, rect: CGRect, snap: DashRenderSnapshot, cyan: UIColor, blue: UIColor) {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        for r in [70.0, 130.0, 190.0] {
            let circle = UIBezierPath(arcCenter: center, radius: CGFloat(r), startAngle: 0, endAngle: .pi * 2, clockwise: true)
            circle.lineWidth = 1.5
            cyan.withAlphaComponent(0.18).setStroke()
            circle.stroke()
        }
        drawDot(cg: cg, at: center, radius: 14, color: blue.withAlphaComponent(0.3))
        drawDot(cg: cg, at: center, radius: 7, color: cyan)

        let volt = snap.voltageV.map { String(format: "%.1fV", $0) } ?? "--V"
        let pwr = snap.powerW.map { String(format: "%.0fW", abs($0)) } ?? "--W"
        drawText("AE3 Pro 实时遥测 · \(volt) · \(pwr)", in: CGRect(x: rect.minX + 20, y: rect.maxY - 52, width: rect.width - 40, height: 30), font: .monospacedDigitSystemFont(ofSize: 20, weight: .semibold), color: UIColor(white: 0.72, alpha: 1), alignment: .center)
    }

    // MARK: - 通用绘制工具

    private static func fillRoundedRect(cg: CGContext, rect: CGRect, radius: CGFloat, fill: UIColor, stroke: UIColor? = nil, lineWidth: CGFloat = 1) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        fill.setFill()
        path.fill()
        if let stroke {
            stroke.setStroke()
            path.lineWidth = lineWidth
            path.stroke()
        }
    }

    private static func drawDot(cg: CGContext, at pt: CGPoint, radius: CGFloat, color: UIColor) {
        color.setFill()
        cg.fillEllipse(in: CGRect(x: pt.x - radius, y: pt.y - radius, width: radius * 2, height: radius * 2))
    }

    private static func drawSideCard(cg: CGContext, rect: CGRect, bg: UIColor, title: String, value: String, accent: UIColor, smallValue: Bool = false) {
        fillRoundedRect(cg: cg, rect: rect, radius: 22, fill: bg, stroke: UIColor(white: 1, alpha: 0.08), lineWidth: 1)
        drawText(title, in: CGRect(x: rect.minX + 20, y: rect.minY + 18, width: rect.width - 40, height: 26), font: .systemFont(ofSize: 19, weight: .medium), color: UIColor(white: 0.62, alpha: 1))
        drawText(value, in: CGRect(x: rect.minX + 20, y: rect.minY + 58, width: rect.width - 40, height: 64), font: .monospacedDigitSystemFont(ofSize: smallValue ? 28 : 42, weight: .bold), color: accent)
    }

    private static func drawMetricColumn(title: String, value: String, unit: String, x: CGFloat, y: CGFloat, width: CGFloat, valueColor: UIColor) {
        let combined = unit.isEmpty ? value : "\(value) \(unit)"
        drawText(combined, in: CGRect(x: x, y: y, width: width, height: 34), font: .monospacedDigitSystemFont(ofSize: 24, weight: .bold), color: valueColor, alignment: .center)
        drawText(title, in: CGRect(x: x, y: y + 38, width: width, height: 22), font: .systemFont(ofSize: 16, weight: .regular), color: UIColor(white: 0.58, alpha: 1), alignment: .center)
    }

    private static func drawStatusBadge(cg: CGContext, text: String, active: Bool, activeColor: UIColor, x: CGFloat, y: CGFloat) {
        let rect = CGRect(x: x, y: y, width: 66, height: 30)
        let bg = active ? activeColor.withAlphaComponent(0.22) : UIColor(white: 1, alpha: 0.08)
        fillRoundedRect(cg: cg, rect: rect, radius: 15, fill: bg, stroke: active ? activeColor.withAlphaComponent(0.6) : nil, lineWidth: 1)
        drawText(text, in: CGRect(x: x, y: y + 4, width: 66, height: 22), font: .systemFont(ofSize: 15, weight: .bold), color: active ? activeColor : UIColor(white: 0.45, alpha: 1), alignment: .center)
    }

    private static func drawText(
        _ text: String,
        in rect: CGRect,
        font: UIFont,
        color: UIColor,
        alignment: NSTextAlignment = .left,
        lines: Int = 1
    ) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        if lines > 1 {
            (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs, context: nil)
        } else {
            (text as NSString).draw(in: rect, withAttributes: attrs)
        }
    }

    private static func formatMeters(_ meters: Int) -> String {
        if meters >= 1000 {
            return String(format: "%.1f km", Double(meters) / 1000.0)
        }
        return "\(max(0, meters)) 米"
    }
}
