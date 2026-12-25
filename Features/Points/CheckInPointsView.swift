import SwiftUI

/// 每日签到、30 天盲盒与积分明细页（Z-Link 苹果极简白卡风，仅合法个人接口）
struct CheckInPointsView: View {
    @EnvironmentObject private var appState: AppState

    private var board: PointsDashboard { appState.pointsDashboard }
    private var signIn: SignInStatusInfo { board.signIn }
    private var today: String { SignInStatusInfo.todayString() }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                signInHeroCard
                if !signIn.days.isEmpty {
                    calendarCard
                }
                readOnlyTasksCard
                pointsHistoryCard
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(ZeehoTheme.bg.ignoresSafeArea())
        .refreshable {
            await appState.refreshPoints()
        }
        .navigationTitle("签到与积分")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await appState.refreshPoints() }
                } label: {
                    if appState.isLoadingPoints { ProgressView() }
                    else { Image(systemName: "arrow.clockwise") }
                }
            }
        }
    }

    private var signInHeroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("可用总积分")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(board.totalPoints)")
                        .font(.system(size: 40, weight: .bold, design: .rounded))
                        .foregroundStyle(ZeehoTheme.blue)
                        .monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    StatusPill(text: signIn.signedToday ? "今日已签到" : "今日未签到", color: signIn.signedToday ? ZeehoTheme.green : ZeehoTheme.amber)
                    Text("连续签到 \(signIn.continueDays) 天")
                        .font(.caption.weight(.semibold))
                    Text(signIn.canOpenBlindBox(today: today) ? "今日可开 30 天盲盒！" : "距下次盲盒约 \(signIn.daysUntilBlindBox) 天")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await appState.signInToday() }
                } label: {
                    Label(signIn.signedToday ? "今日已签" : "立即每日签到", systemImage: signIn.signedToday ? "checkmark.circle.fill" : "hand.tap.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(signIn.signedToday ? ZeehoTheme.cardElevated : ZeehoTheme.blue)
                        .foregroundStyle(signIn.signedToday ? ZeehoTheme.green : .white)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(appState.isLoadingPoints || signIn.signedToday)

                Button {
                    Task { await appState.openBlindBox() }
                } label: {
                    Label("开盲盒", systemImage: "gift.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(ZeehoTheme.amber.opacity(0.16))
                        .foregroundStyle(ZeehoTheme.amber)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(appState.isLoadingPoints)
            }
        }
        .dashboardCard()
    }

    private var calendarCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本月签到日历（\(SignInStatusInfo.currentMonthString())）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let total = signIn.totalSignCount {
                    Text("累计 \(total) 天")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 6) {
                ForEach(signIn.days) { day in
                    let dayNumber = String(day.date.suffix(2))
                    let isToday = (day.date == today)
                    VStack(spacing: 2) {
                        Text(dayNumber)
                            .font(.caption.weight(isToday ? .bold : .medium))
                            .foregroundStyle(day.isSigned ? .white : (isToday ? ZeehoTheme.blue : .secondary))
                        if day.score > 0 {
                            Text("+\(day.score)")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(day.isSigned ? .white.opacity(0.85) : .secondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(day.isSigned ? ZeehoTheme.green : ZeehoTheme.cardElevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isToday ? ZeehoTheme.blue : Color.clear, lineWidth: 1.5)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .dashboardCard()
    }

    private var readOnlyTasksCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("积分任务进度（只读）")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("仅查看状态")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if board.tasks.isEmpty {
                Text("暂未获取到任务进度。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(board.tasks) { task in
                    HStack {
                        Image(systemName: task.isDone ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(task.isDone ? ZeehoTheme.green : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(task.name)
                                .font(.subheadline.weight(.medium))
                            if !task.remarks.isEmpty {
                                Text(task.remarks)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        if !task.pointsText.isEmpty {
                            Text("+\(task.pointsText)")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(ZeehoTheme.amber)
                        }
                        StatusPill(text: task.isDone ? "已完成" : "待完成", color: task.isDone ? ZeehoTheme.green : .secondary)
                    }
                    .padding(10)
                    .background(ZeehoTheme.cardElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .dashboardCard()
    }

    private var pointsHistoryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("近期积分明细")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            if board.records.isEmpty {
                Text("暂无积分变动记录")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(board.records.prefix(20)) { rec in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rec.title).font(.subheadline.weight(.medium))
                            Text(rec.timeText).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(rec.delta >= 0 ? "+\(rec.delta)" : "\(rec.delta)")
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(rec.delta >= 0 ? ZeehoTheme.green : ZeehoTheme.red)
                    }
                    .padding(.vertical, 4)
                    Divider()
                }
            }
        }
        .dashboardCard()
    }
}
