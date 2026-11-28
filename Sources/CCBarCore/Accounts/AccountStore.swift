import Foundation

/// 已保存账号的持久化：
/// - 元数据（邮箱、套餐、备注）：~/Library/Application Support/cc-bar/accounts.json
/// - 凭据：~/Library/Application Support/cc-bar/secrets/<provider>.<id>.bin（AES-GCM 加密，主密钥在钥匙串 `cc-bar.master`）
public final class AccountStore: @unchecked Sendable {
    /// 旧版本把凭据直接存在钥匙串里，读取时自动迁移
    static let legacyKeychainService = "cc-bar.accounts"

    private let file: URL
    private let secretsDir: URL
    private let lock = NSLock()
    private var accounts: [SavedAccount]
    private var secrets: [String: Credential] = [:]

    public init(file: URL = Paths.appSupport.appendingPathComponent("accounts.json")) {
        self.file = file
        secretsDir = file.deletingLastPathComponent().appendingPathComponent("secrets", isDirectory: true)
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
        try? FileManager.default.removeItem(at: secretFile(account))
        Keychain.delete(service: Self.legacyKeychainService, account: keychainKey(account))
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

    private func secretFile(_ account: SavedAccount) -> URL {
        secretsDir.appendingPathComponent("\(keychainKey(account)).bin")
    }

    public func secret(for account: SavedAccount) -> Credential? {
        if let cached = lock.withLock({ secrets[account.id] }) { return cached }
        var cred: Credential?
        if let sealed = try? Data(contentsOf: secretFile(account)), let data = try? SecretBox.open(sealed) {
            cred = Credential(data: data)
        } else if let raw = Keychain.read(service: Self.legacyKeychainService, account: keychainKey(account)) {
            cred = Credential(data: Data(raw.utf8))
            if let cred, (try? writeSecretFile(cred, for: account)) != nil {
                Keychain.delete(service: Self.legacyKeychainService, account: keychainKey(account))
            }
        }
        if let cred { lock.withLock { secrets[account.id] = cred } }
        return cred
    }

    public func setSecret(_ credential: Credential, for account: SavedAccount) throws {
        if lock.withLock({ secrets[account.id] }) == credential { return }
        try writeSecretFile(credential, for: account)
        lock.withLock { secrets[account.id] = credential }
    }

    private func writeSecretFile(_ credential: Credential, for account: SavedAccount) throws {
        try FileManager.default.createDirectory(at: secretsDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try Paths.atomicWrite(SecretBox.seal(credential.data), to: secretFile(account), permissions: 0o600)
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
