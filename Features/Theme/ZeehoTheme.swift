import SwiftUI
import UIKit

/// Z-Link 风格苹果原生极简视觉规范（自动适配浅色白卡片与深色模式）
enum ZeehoTheme {
    /// 页面分组底色（浅色 #F2F2F7 / 深色纯黑）
    static let bg = Color(uiColor: .systemGroupedBackground)
    /// 卡片表面色（浅色纯白 / 深色深灰）
    static let card = Color(uiColor: .secondarySystemGroupedBackground)
    /// 卡片内嵌子块底色
    static let cardElevated = Color(uiColor: .tertiarySystemGroupedBackground)
    /// 细边框分割线
    static let border = Color(uiColor: .separator).opacity(0.32)

    /// Z-Link 主按钮蓝（#2563EB）
    static let blue = Color(red: 37/255, green: 99/255, blue: 235/255)
    static let cyan = Color(red: 37/255, green: 99/255, blue: 235/255)
    static let green = Color(red: 22/255, green: 163/255, blue: 74/255)
    static let amber = Color(red: 217/255, green: 119/255, blue: 6/255)
    static let red = Color(red: 220/255, green: 38/255, blue: 38/255)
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
                            .stroke(ZeehoTheme.border, lineWidth: 0.6)
                    )
                    .shadow(color: Color.black.opacity(0.04), radius: 8, y: 2)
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
            .background(Capsule().fill(color.opacity(0.14)))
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
