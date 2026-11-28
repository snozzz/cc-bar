import Foundation

/// 已保存账号的持久化：
/// - 元数据（邮箱、套餐、备注）：~/Library/Application Support/cc-bar/accounts.json
/// - 凭据：钥匙串 service=`cc-bar.accounts`，account=`<provider>.<id>`
public final class AccountStore: @unchecked Sendable {
    public static let keychainService = "cc-bar.accounts"

    private let file: URL
    private let lock = NSLock()
    private var accounts: [SavedAccount]
    private var secrets: [String: Credential] = [:]

    public init(file: URL = Paths.appSupport.appendingPathComponent("accounts.json")) {
        self.file = file
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        accounts = (try? Data(contentsOf: file)).flatMap { try? decoder.decode([SavedAccount].self, from: $0) } ?? []
    }

    public func all(_ provider: ProviderID? = nil) -> [SavedAccount] {
        lock.withLock { accounts.filter { provider == nil || $0.provider == provider } }
    }

    public func account(id: String) -> SavedAccount? {
        lock.withLock { accounts.first { $0.id == id } }
    }

    public func find(provider: ProviderID, identity: String) -> SavedAccount? {
        lock.withLock { accounts.first { $0.provider == provider && $0.identity == identity } }
    }

    public func upsert(_ account: SavedAccount) {
        lock.withLock {
            if let i = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[i] = account
            } else {
                accounts.append(account)
            }
            persist()
        }
    }

    public func remove(_ account: SavedAccount) {
        lock.withLock {
            accounts.removeAll { $0.id == account.id }
            secrets[account.id] = nil
            persist()
        }
        Keychain.delete(service: Self.keychainService, account: keychainKey(account))
    }

    public func move(_ provider: ProviderID, from source: IndexSet, to destination: Int) {
        lock.withLock {
            var list = accounts.filter { $0.provider == provider }
            let moving = source.map { list[$0] }
            for i in source.sorted(by: >) { list.remove(at: i) }
            let insertAt = destination - source.filter { $0 < destination }.count
            list.insert(contentsOf: moving, at: max(0, min(insertAt, list.count)))
            accounts = accounts.filter { $0.provider != provider } + list
            persist()
        }
    }

    // MARK: - 凭据

    private func keychainKey(_ account: SavedAccount) -> String { "\(account.provider.rawValue).\(account.id)" }

    public func secret(for account: SavedAccount) -> Credential? {
        if let cached = lock.withLock({ secrets[account.id] }) { return cached }
        guard let raw = Keychain.read(service: Self.keychainService, account: keychainKey(account)) else { return nil }
        let cred = Credential(data: Data(raw.utf8))
        lock.withLock { secrets[account.id] = cred }
        return cred
    }

    public func setSecret(_ credential: Credential, for account: SavedAccount) throws {
        if lock.withLock({ secrets[account.id] }) == credential { return }
        try Keychain.write(service: Self.keychainService, account: keychainKey(account), value: credential.string)
        lock.withLock { secrets[account.id] = credential }
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(accounts) {
            try? Paths.atomicWrite(data, to: file, permissions: 0o600)
        }
    }
}
