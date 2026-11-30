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
    /// 服务端没有给出该窗口的具体用量（只知道它存在），界面显示「—」与 note
    public var unknown: Bool

    public init(id: String, title: String, usedPercent: Double, resetsAt: Date? = nil,
                windowSeconds: TimeInterval? = nil, note: String? = nil, unknown: Bool = false) {
        self.id = id
        self.title = title
        self.usedPercent = max(0, min(100, usedPercent))
        self.resetsAt = resetsAt
        self.windowSeconds = windowSeconds
        self.note = note
        self.unknown = unknown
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
    /// 标题下的一行说明（例如该模型组包含哪些模型）
    public var subtitle: String?
    public var windows: [RateWindow]
    /// 默认折叠（例如 Antigravity 的全部模型明细）
    public var collapsed: Bool

    public init(id: String, title: String? = nil, subtitle: String? = nil, windows: [RateWindow], collapsed: Bool = false) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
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

    /// 所有非折叠、用量已知的窗口
    public var primaryWindows: [RateWindow] {
        sections.filter { !$0.collapsed }.flatMap(\.windows).filter { !$0.unknown }
    }

    /// 短周期窗口（通常是 5 小时）；有多个分组时取用得最多的那个（例如 Antigravity 的 Gemini 与 Claude/GPT）
    public var sessionWindow: RateWindow? {
        let short = primaryWindows.filter { ($0.windowSeconds ?? .infinity) <= 6 * 3600 }
        return short.max { $0.usedPercent < $1.usedPercent } ?? primaryWindows.first
    }

    /// 周窗口；有多个时取用得最多的那个
    public var weeklyWindow: RateWindow? {
        primaryWindows.filter { ($0.windowSeconds ?? 0) >= 6 * 86400 }.max { $0.usedPercent < $1.usedPercent }
    }

    /// 最紧张的窗口已用百分比
    public var maxUsedPercent: Double {
        primaryWindows.map(\.usedPercent).max() ?? 0
    }
}

/// 某个账号的当前状态
/// 同一个登录下可访问的工作区（例如 ChatGPT 的个人 Plus 与 Business 工作区），额度彼此独立
public struct Workspace: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String?
    public var plan: String?
    public var personal: Bool
    /// 能否用当前登录直接切换（不能的需要单独登录，例如强制 SSO 的企业工作区）
    public var switchable: Bool

    public init(id: String, name: String?, plan: String?, personal: Bool, switchable: Bool) {
        self.id = id
        self.name = name
        self.plan = plan
        self.personal = personal
        self.switchable = switchable
    }

    public var title: String { personal ? "个人" : (name?.isEmpty == false ? name! : "工作区") }
}

/// 一行账号额度。支持工作区的服务（Codex）会为同一登录的每个工作区各生成一行
public struct AccountUsage: Identifiable, Sendable {
    public var id: String { workspace.map { "\(account.id)#\($0.id)" } ?? account.id }
    public var account: SavedAccount
    public var workspace: Workspace?
    public var isActive: Bool
    public var snapshot: UsageSnapshot?
    public var error: String?
    /// 服务端已不认这份登录（例如在 CLI 里执行过 logout），需要重新登录
    public var needsRelogin: Bool
    public var updatedAt: Date?

    public init(account: SavedAccount, workspace: Workspace? = nil, isActive: Bool, snapshot: UsageSnapshot? = nil,
                error: String? = nil, needsRelogin: Bool = false, updatedAt: Date? = nil) {
        self.account = account
        self.workspace = workspace
        self.isActive = isActive
        self.snapshot = snapshot
        self.error = error
        self.needsRelogin = needsRelogin
        self.updatedAt = updatedAt
    }
}

public extension AccountUsage {
    /// 显示用的套餐：优先取本次查询结果，其次工作区、账号
    var plan: String? { snapshot?.plan ?? workspace?.plan ?? account.plan }

    /// 该登录有多个工作区时，区分各行的副标题
    var workspaceTitle: String? { workspace?.title }
}
