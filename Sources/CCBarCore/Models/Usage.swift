import Foundation

public enum ProviderID: String, CaseIterable, Codable, Identifiable, Sendable {
    case claude, codex, antigravity

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    public var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    /// 用于新增账号时的登录命令提示
    public var loginHint: String {
        switch self {
        case .claude: return "claude  →  /login"
        case .codex: return "codex login"
        case .antigravity: return "agy  →  /login（或在 Antigravity Tools 中添加）"
        }
    }

    /// 在终端中执行的登录命令
    public var loginCommand: String {
        switch self {
        case .claude: return "claude /login"
        case .codex: return "codex login"
        case .antigravity: return "agy"
        }
    }
}

/// 一个额度窗口（例如 5 小时、每周、某个模型组）
public struct RateWindow: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    /// 已用百分比 0...100
    public var usedPercent: Double
    public var resetsAt: Date?
    /// 窗口总时长（秒），用于计算「理论进度」
    public var windowSeconds: TimeInterval?
    public var note: String?

    public init(id: String, title: String, usedPercent: Double, resetsAt: Date? = nil,
                windowSeconds: TimeInterval? = nil, note: String? = nil) {
        self.id = id
        self.title = title
        self.usedPercent = max(0, min(100, usedPercent))
        self.resetsAt = resetsAt
        self.windowSeconds = windowSeconds
        self.note = note
    }

    public var remainingPercent: Double { 100 - usedPercent }

    /// 匀速消耗时此刻应处于的百分比（用于在进度条上画「节奏线」）
    public func expectedPercent(now: Date = Date()) -> Double? {
        guard let resetsAt, let windowSeconds, windowSeconds > 0 else { return nil }
        let remaining = resetsAt.timeIntervalSince(now)
        guard remaining > 0, remaining <= windowSeconds else { return nil }
        return (windowSeconds - remaining) / windowSeconds * 100
    }
}

public struct UsageSection: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String?
    public var windows: [RateWindow]
    /// 默认折叠（例如 Antigravity 的全部模型明细）
    public var collapsed: Bool

    public init(id: String, title: String? = nil, windows: [RateWindow], collapsed: Bool = false) {
        self.id = id
        self.title = title
        self.windows = windows
        self.collapsed = collapsed
    }
}

public struct UsageSnapshot: Hashable, Sendable {
    public var sections: [UsageSection]
    public var plan: String?
    public var email: String?
    public var notes: [String]
    public var fetchedAt: Date

    public init(sections: [UsageSection], plan: String? = nil, email: String? = nil,
                notes: [String] = [], fetchedAt: Date = Date()) {
        self.sections = sections
        self.plan = plan
        self.email = email
        self.notes = notes
        self.fetchedAt = fetchedAt
    }

    /// 所有非折叠窗口
    public var primaryWindows: [RateWindow] {
        sections.filter { !$0.collapsed }.flatMap(\.windows)
    }

    /// 最短周期窗口（通常是 5 小时）
    public var sessionWindow: RateWindow? {
        primaryWindows.first { ($0.windowSeconds ?? .infinity) <= 6 * 3600 } ?? primaryWindows.first
    }

    /// 周窗口
    public var weeklyWindow: RateWindow? {
        primaryWindows.first { ($0.windowSeconds ?? 0) >= 6 * 86400 }
    }

    /// 最紧张的窗口已用百分比
    public var maxUsedPercent: Double {
        primaryWindows.map(\.usedPercent).max() ?? 0
    }
}

/// 某个账号的当前状态
public struct AccountUsage: Identifiable, Sendable {
    public var id: String { account.id }
    public var account: SavedAccount
    public var isActive: Bool
    public var snapshot: UsageSnapshot?
    public var error: String?
    /// 服务端已不认这份登录（例如在 CLI 里执行过 logout），需要重新登录
    public var needsRelogin: Bool
    public var updatedAt: Date?

    public init(account: SavedAccount, isActive: Bool, snapshot: UsageSnapshot? = nil,
                error: String? = nil, needsRelogin: Bool = false, updatedAt: Date? = nil) {
        self.account = account
        self.isActive = isActive
        self.snapshot = snapshot
        self.error = error
        self.needsRelogin = needsRelogin
        self.updatedAt = updatedAt
    }
}
