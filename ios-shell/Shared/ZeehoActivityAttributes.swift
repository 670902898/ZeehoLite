import Foundation

public enum ZeehoActivityKind: String, Codable, Hashable, Sendable {
    case vehicle, charging, ride, gauge
}

#if os(iOS)
import ActivityKit

// 类型只由主 App/Widget 的 Apple target 编译；基础快照和存储不链接 KMP，也不要求 UIKit/SwiftUI。
@available(iOS 16.1, *)
public struct ZeehoActivityAttributes: ActivityAttributes, Sendable {
    public struct ContentState: Codable, Hashable, Sendable {
        public let snapshot: SystemSnapshot
        /// 充电段的开始时刻（epoch ms）。视图用系统计时器（Text(timerInterval:)）
        /// 让「已充电」时长在锁屏/灵动岛上自动走表，不依赖 App 进程存活。
        /// optional 保证旧版本写入的活动内容 decode 时缺字段落 nil，向后兼容。
        public let chargeStartedAt: Double?
        /// 灵动岛紧凑态左右两个数值指标；nil 时视图回退电量/续航。
        /// 放在 ContentState 而不是 attributes，才能在活动运行中热更新。
        public let compactLeading: WidgetStatField?
        public let compactTrailing: WidgetStatField?
        /// 展开态与锁屏横幅的统计格（日常或充电两套之一，最多 6 项）。
        public let stats: [WidgetStatField]?
        public init(snapshot: SystemSnapshot, chargeStartedAt: Double? = nil,
                    compactLeading: WidgetStatField? = nil, compactTrailing: WidgetStatField? = nil,
                    stats: [WidgetStatField]? = nil) {
            self.snapshot = snapshot
            self.chargeStartedAt = chargeStartedAt
            self.compactLeading = compactLeading
            self.compactTrailing = compactTrailing
            self.stats = stats
        }
    }
    public let owner: SystemSnapshotOwner
    public let kind: ZeehoActivityKind
    public init(owner: SystemSnapshotOwner, kind: ZeehoActivityKind) {
        self.owner = owner; self.kind = kind
    }
}
#endif
