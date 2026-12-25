import SwiftUI

/// 每日签到、盲盒与积分明细中心（仅个人合法接口，任务清单为只读进度展示）
struct CheckInPointsView: View {
    @EnvironmentObject private var appState: AppState

    private var board: PointsDashboard { appState.pointsDashboard }
    private var signIn: SignInStatusInfo { board.signIn }
    private var today: String { SignInStatusInfo.todayString() }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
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
    }

    private var signInHeroCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("可用总积分")
                        .font(.caption)
                        .foregroundStyle(ZeehoTheme.textSecondary)
                    Text("\(board.totalPoints)")
                        .font(.system(size: 42, weight: .heavy, design: .rounded))
                        .foregroundStyle(ZeehoTheme.cyan)
                        .monospacedDigit()
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 6) {
                    StatusPill(text: signIn.signedToday ? "今日已签到" : "今日未签到", color: signIn.signedToday ? ZeehoTheme.green : ZeehoTheme.amber)
                    Text("连续签到 \(signIn.continueDays) 天")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(signIn.canOpenBlindBox(today: today) ? "今日可开 30 天盲盒！" : "距下次盲盒约 \(signIn.daysUntilBlindBox) 天")
                        .font(.caption2)
                        .foregroundStyle(ZeehoTheme.textSecondary)
                }
            }

            HStack(spacing: 10) {
                Button {
                    Task { await appState.signInToday() }
                } label: {
                    Label(signIn.signedToday ? "今日已签" : "立即每日签到", systemImage: signIn.signedToday ? "checkmark.circle.fill" : "hand.tap.fill")
                        .font(.subheadline.weight(.bold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(signIn.signedToday ? ZeehoTheme.cardElevated : ZeehoTheme.cyan)
                        .foregroundStyle(signIn.signedToday ? ZeehoTheme.green : .black)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(appState.isLoadingPoints || signIn.signedToday)

                Button {
                    Task { await appState.openBlindBox() }
                } label: {
                    Label("开启盲盒", systemImage: "gift.fill")
                        .font(.subheadline.weight(.bold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(ZeehoTheme.amber.opacity(0.22))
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
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(ZeehoTheme.textSecondary)
                Spacer()
                if let total = signIn.totalSignCount {
                    Text("累计 \(total) 天")
                        .font(.caption2)
                        .foregroundStyle(ZeehoTheme.textSecondary)
                }
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 7), spacing: 6) {
                ForEach(signIn.days) { day in
                    let dayNumber = String(day.date.suffix(2))
                    let isToday = (day.date == today)
                    VStack(spacing: 2) {
                        Text(dayNumber)
                            .font(.caption.weight(isToday ? .heavy : .semibold))
                            .foregroundStyle(day.isSigned ? .black : (isToday ? ZeehoTheme.cyan : ZeehoTheme.textSecondary))
                        if day.score > 0 {
                            Text("+\(day.score)")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(day.isSigned ? .black.opacity(0.75) : ZeehoTheme.textSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(day.isSigned ? ZeehoTheme.green : ZeehoTheme.cardElevated)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(isToday ? ZeehoTheme.cyan : Color.clear, lineWidth: 1.5)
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
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(ZeehoTheme.textSecondary)
                Spacer()
                Text("仅查看状态")
                    .font(.caption2)
                    .foregroundStyle(ZeehoTheme.textSecondary)
            }

            if board.tasks.isEmpty {
                Text("暂未获取到任务进度（需自动探测到 userId 后显示）。")
                    .font(.caption)
                    .foregroundStyle(ZeehoTheme.textSecondary)
            } else {
                ForEach(board.tasks) { task in
                    HStack {
                        Image(systemName: task.isDone ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(task.isDone ? ZeehoTheme.green : ZeehoTheme.textSecondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(task.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            if !task.remarks.isEmpty {
                                Text(task.remarks)
                                    .font(.caption2)
                                    .foregroundStyle(ZeehoTheme.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        if !task.pointsText.isEmpty {
                            Text("+\(task.pointsText)")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(ZeehoTheme.amber)
                        }
                        StatusPill(text: task.isDone ? "已完成" : "待完成", color: task.isDone ? ZeehoTheme.green : ZeehoTheme.textSecondary)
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
                .font(.subheadline.weight(.bold))
                .foregroundStyle(ZeehoTheme.textSecondary)

            if board.records.isEmpty {
                Text("暂无积分变动记录")
                    .font(.caption)
                    .foregroundStyle(ZeehoTheme.textSecondary)
            } else {
                ForEach(board.records.prefix(20)) { rec in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rec.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            Text(rec.timeText)
                                .font(.caption2)
                                .foregroundStyle(ZeehoTheme.textSecondary)
                        }
                        Spacer()
                        Text(rec.delta >= 0 ? "+\(rec.delta)" : "\(rec.delta)")
                            .font(.subheadline.weight(.bold).monospacedDigit())
                            .foregroundStyle(rec.delta >= 0 ? ZeehoTheme.green : ZeehoTheme.red)
                    }
                    .padding(.vertical, 4)
                    Divider().overlay(ZeehoTheme.border)
                }
            }
        }
        .dashboardCard()
    }
}
