import SwiftUI
import UIKit

/// Z-Link 0.8.24 极简视觉规范（深色纯黑 OLED Tesla 风格 + 浅色原生白卡片自适应）
enum ZeehoTheme {
    /// 页面底色：深色纯黑 #000000 / 浅色 #F2F2F7
    static let bg = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark ? .black : .systemGroupedBackground
    })
    /// 卡片表面：深色 #121419 / 浅色纯白
    static let card = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 18/255, green: 20/255, blue: 25/255, alpha: 1)
            : .secondarySystemGroupedBackground
    })
    /// 卡片内嵌子块底色
    static let cardElevated = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 28/255, green: 31/255, blue: 38/255, alpha: 1)
            : .tertiarySystemGroupedBackground
    })
    static let border = Color(uiColor: .separator).opacity(0.28)

    /// Z-Link 经典亮蓝（#3B82F6）与青色轨迹光（#38BDF8）
    static let blue = Color(red: 59/255, green: 130/255, blue: 246/255)
    static let cyan = Color(red: 56/255, green: 189/255, blue: 248/255)
    static let green = Color(red: 34/255, green: 197/255, blue: 94/255)
    static let amber = Color(red: 245/255, green: 158/255, blue: 11/255)
    static let red = Color(red: 239/255, green: 68/255, blue: 68/255)
    static let textPrimary = Color.primary
    static let textSecondary = Color.secondary

    static func socColor(_ soc: Int) -> Color {
        if soc <= 20 { return red }
        if soc <= 50 { return amber }
        return green
    }
}

struct DashboardCardModifier: ViewModifier {
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(ZeehoTheme.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(ZeehoTheme.border, lineWidth: 0.5)
                    )
            )
    }
}

extension View {
    func dashboardCard(padding: CGFloat = 16) -> some View {
        modifier(DashboardCardModifier(padding: padding))
    }
}

struct StatusPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(color.opacity(0.16)))
    }
}

struct MetricTile: View {
    let title: String
    let value: String
    let unit: String
    var accent: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(ZeehoTheme.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ZeehoTheme.textSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ZeehoTheme.cardElevated)
        )
    }
}
