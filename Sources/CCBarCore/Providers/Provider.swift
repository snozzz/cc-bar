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
}

public enum ProviderError: Error, LocalizedError {
    case notLoggedIn
    case invalidCredential(String)
    case refreshFailed(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .notLoggedIn: return "未登录"
        case .invalidCredential(let m): return "凭据无效：\(m)"
        case .refreshFailed(let m): return "刷新 token 失败：\(m)"
        case .unsupported(let m): return m
        }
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
