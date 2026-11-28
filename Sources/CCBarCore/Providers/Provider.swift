import Foundation

/// 每个 AI 服务的适配器：负责读写 CLI 凭据、识别账号、查询额度。
public protocol UsageProvider: AnyObject, Sendable {
    var id: ProviderID { get }

    /// 读取 CLI 当前正在使用的凭据；未登录返回 nil
    func readLive() -> Credential?

    /// 识别凭据属于哪个账号
    func identify(_ credential: Credential) async throws -> AccountIdentity

    /// 查询额度。若过程中刷新了 token，返回新的凭据（调用方负责持久化）
    func fetchUsage(_ credential: Credential, isLive: Bool) async throws -> (UsageSnapshot, Credential?)

    /// 把凭据写回 CLI，使其成为当前账号
    func activate(_ credential: Credential) throws

    /// 凭据中用于判断「是否同一份 token」的指纹
    func fingerprint(_ credential: Credential) -> String

    /// 隔离登录：在独立的配置目录里运行官方登录命令，不触碰（也不会吊销）CLI 当前的登录。
    /// 返回需要设置的环境变量与命令；不支持时返回 nil
    func isolatedLoginCommand(dir: URL) -> (env: [String: String], command: String)?

    /// 读取隔离登录完成后得到的凭据；尚未完成返回 nil
    func readIsolated(dir: URL) -> Credential?

    /// 清理隔离登录留下的临时凭据
    func cleanupIsolated(dir: URL)
}

/// 工作区支持（目前仅 Codex）：同一个登录可以在多个工作区之间切换，各自有独立额度
public protocol WorkspaceProvider: UsageProvider {
    /// 该登录可访问的工作区（按服务端顺序）
    func workspaces(for credential: Credential) async throws -> [Workspace]
    /// 凭据当前选中的工作区
    func selectedWorkspace(_ credential: Credential) -> String?
    /// 查询指定工作区的额度
    func fetchUsage(_ credential: Credential, isLive: Bool, workspace: String) async throws -> (UsageSnapshot, Credential?)
    /// 返回切换到指定工作区后的凭据（refresh token 不变）
    func credential(_ credential: Credential, selecting workspace: String) async throws -> Credential
}

public extension UsageProvider {
    func isolatedLoginCommand(dir: URL) -> (env: [String: String], command: String)? { nil }
    func readIsolated(dir: URL) -> Credential? { nil }
    func cleanupIsolated(dir: URL) {}
}

public enum ProviderError: Error, LocalizedError {
    case notLoggedIn
    case invalidCredential(String)
    case refreshFailed(String)
    /// 服务端已不认这份登录（token 被吊销 / 过期 / 已被使用），只能重新登录
    case loginExpired(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .notLoggedIn: return "未登录"
        case .invalidCredential(let m): return "凭据无效：\(m)"
        case .refreshFailed(let m): return "刷新 token 失败：\(m)"
        case .loginExpired: return "登录已失效，需要重新登录该账号"
        case .unsupported(let m): return m
        }
    }

    /// 该错误是否意味着必须重新登录
    public static func isLoginExpired(_ error: Error) -> Bool {
        if case ProviderError.loginExpired = error { return true }
        return false
    }

    /// 刷新 token 时服务端返回的 4xx（除 404 / 408 / 429）表示 refresh token 本身已失效
    static func classifyRefresh(_ error: Error) -> ProviderError {
        if let http = error as? HTTPError, let code = http.statusCode,
           (400..<500).contains(code), ![404, 408, 429].contains(code) {
            if case .status(_, let body) = http { return .loginExpired(String(body.prefix(200))) }
            return .loginExpired("HTTP \(code)")
        }
        if let p = error as? ProviderError { return p }
        return .refreshFailed(error.localizedDescription)
    }
}

/// 简单的线程安全缓存
final class LockedCache<Key: Hashable, Value>: @unchecked Sendable {
    private var storage: [Key: Value] = [:]
    private let lock = NSLock()

    subscript(key: Key) -> Value? {
        get { lock.lock(); defer { lock.unlock() }; return storage[key] }
        set { lock.lock(); storage[key] = newValue; lock.unlock() }
    }
}
