import Foundation

/// 每日签到日历单日记录
struct SignInDayEntry: Identifiable, Equatable {
    let date: String
    /// 3 / 5 = 已签到，0 = 盲盒已开启日，4 = 漏签，2 = 未来
    let status: Int
    let score: Int

    var id: String { date }

    var isSigned: Bool {
        status == 3 || status == 5 || status == 0
    }
}

/// 签到状态总览
struct SignInStatusInfo: Equatable {
    var continueDays: Int = 0
    var signCount: Int = 0
    var totalSignCount: Int?
    var signPrizeDate: String?
    var lastTime: String?
    var days: [SignInDayEntry] = []
    var signedToday: Bool = false

    /// 今日是否满足开盲盒条件（signPrizeDate == 今日，或连签满 30 天）
    func canOpenBlindBox(today: String) -> Bool {
        if let prize = signPrizeDate, !prize.isEmpty {
            return prize == today
        }
        return signCount >= 30 || continueDays >= 30
    }

    var daysUntilBlindBox: Int {
        max(0, 30 - max(signCount, continueDays))
    }

    static func todayString() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
        df.dateFormat = "yyyy-MM-dd"
        return df.string(from: Date())
    }

    static func currentMonthString() -> String {
        String(todayString().prefix(7))
    }
}

/// 积分明细流水
struct PointsRecord: Identifiable, Equatable {
    let id: String
    let title: String
    let delta: Int
    let timeText: String
}

/// 每日任务项（仅作个人任务进度只读展示，不执行社区自动发帖/点赞/转发）
struct DailyTaskItem: Identifiable, Equatable {
    let code: String
    let name: String
    let pointsText: String
    let remarks: String
    let isDone: Bool

    var id: String { code }
}

/// 积分与签到中心汇总数据
struct PointsDashboard: Equatable {
    var totalPoints: Int = 0
    var expiringInfo: String?
    var signIn: SignInStatusInfo = SignInStatusInfo()
    var records: [PointsRecord] = []
    var tasks: [DailyTaskItem] = []
}
