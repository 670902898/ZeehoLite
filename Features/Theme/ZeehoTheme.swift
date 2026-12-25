import SwiftUI

/// 极核深色仪表风视觉规范
enum ZeehoTheme {
    static let bg = Color(red: 10/255, green: 15/255, blue: 30/255)
    static let card = Color(red: 17/255, green: 25/255, blue: 44/255)
    static let cardElevated = Color(red: 23/255, green: 34/255, blue: 58/255)
    static let border = Color(red: 146/255, green: 170/255, blue: 205/255).opacity(0.18)
    static let cyan = Color(red: 43/255, green: 212/255, blue: 242/255)
    static let green = Color(red: 61/255, green: 220/255, blue: 151/255)
    static let amber = Color(red: 247/255, green: 185/255, blue: 85/255)
    static let red = Color(red: 249/255, green: 112/255, blue: 106/255)
    static let textSecondary = Color(red: 147/255, green: 160/255, blue: 184/255)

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
                            .stroke(ZeehoTheme.border, lineWidth: 1)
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
    var accent: Color = .white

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
