import Foundation

/// 多账号管理：自动保存 CLI 当前登录的账号、一键切换、新增账号。
///
/// 工作方式：每次刷新时读取 CLI 当前凭据（live），识别其身份并保存到 cc-bar 的钥匙串；
/// 切换时先把当前账号的最新凭据存好，再把目标账号的凭据写回 CLI。
public final class AccountManager: @unchecked Sendable {
    public let store: AccountStore
    public let providers: [ProviderID: UsageProvider]

    public init(store: AccountStore = AccountStore(), providers: [UsageProvider]? = nil) {
        self.store = store
        let list = providers ?? [ClaudeProvider(), CodexProvider(), AntigravityProvider()]
        self.providers = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
    }

    public func provider(_ id: ProviderID) -> UsageProvider { providers[id]! }

    public struct LiveState: Sendable {
        public var account: SavedAccount?
        public var credential: Credential?
        public var error: String?
    }

    /// 同步 CLI 当前账号：识别身份并保存/更新到账号库
    @discardableResult
    public func syncLive(_ id: ProviderID) async -> LiveState {
        let p = provider(id)
        guard let live = p.readLive() else { return LiveState(account: nil, credential: nil, error: nil) }
        do {
            let identity = try await p.identify(live)
            return LiveState(account: try await save(live, identity: identity, provider: id), credential: live, error: nil)
        } catch {
            return LiveState(account: nil, credential: live, error: error.localizedDescription)
        }
    }

    /// 保存凭据（已存在相同身份则更新）
    @discardableResult
    public func save(_ credential: Credential, identity: AccountIdentity, provider id: ProviderID) async throws -> SavedAccount {
        let prepared = await prepare(credential, identity: identity, provider: id)
        var account = store.find(provider: id, identity: identity.identity)
            ?? SavedAccount(provider: id, identity: identity.identity, email: identity.email, plan: identity.plan)
        var changed = store.account(id: account.id) == nil
        if let email = identity.email, account.email != email { account.email = email; changed = true }
        if let plan = identity.plan, account.plan != plan { account.plan = plan; changed = true }
        if store.secret(for: account) != prepared {
            try store.setSecret(prepared, for: account)
            account.updatedAt = Date()
            changed = true
        }
        if changed { store.upsert(account) }
        return account
    }

    /// Claude：若 ~/.claude.json 的 oauthAccount 与 token 不是同一个人（刚登录新账号时可能短暂不一致），用 profile 重建
    private func prepare(_ credential: Credential, identity: AccountIdentity, provider id: ProviderID) async -> Credential {
        guard id == .claude, let claude = providers[.claude] as? ClaudeProvider else { return credential }
        var blob = credential.json
        let uuid = identity.identity.split(separator: ":").first.map(String.init)
        if J.string(J.dict(blob["oauthAccount"])?["accountUuid"]) != uuid,
           let rebuilt = await claude.oauthAccount(for: credential) {
            blob["oauthAccount"] = rebuilt
            return Credential(json: blob) ?? credential
        }
        return credential
    }

    /// 切换到指定账号
    public func switchTo(_ account: SavedAccount) async throws {
        let p = provider(account.provider)
        let current = await syncLive(account.provider)   // 先保存当前账号的最新凭据
        if current.account?.id == account.id { return }
        // 当前登录的账号没能识别保存（例如断网）时，若它也不是已保存账号的同一份凭据，则拒绝切换，避免把它覆盖丢失
        if let live = current.credential, current.account == nil {
            let fp = p.fingerprint(live)
            let known = store.all(account.provider).contains { saved in
                store.secret(for: saved).map { p.fingerprint($0) == fp } ?? false
            }
            if !known {
                throw ProviderError.unsupported("无法识别并保存当前登录的账号（\(current.error ?? "未知原因")），为避免丢失已取消切换，请稍后重试")
            }
        }
        guard let secret = store.secret(for: account) else {
            throw ProviderError.invalidCredential("找不到该账号的凭据，请重新登录添加")
        }
        try p.activate(secret)
    }

    /// 查询某个账号的额度，自动持久化刷新后的 token
    public func fetchUsage(_ account: SavedAccount, liveCredential: Credential?) async -> AccountUsage {
        let isActive = liveCredential != nil
        guard let cred = liveCredential ?? store.secret(for: account) else {
            return AccountUsage(account: account, isActive: isActive, error: "缺少凭据")
        }
        do {
            let (snapshot, refreshed) = try await provider(account.provider).fetchUsage(cred, isLive: isActive)
            var updated = account
            if let refreshed { try? store.setSecret(refreshed, for: account) }
            if let plan = snapshot.plan, updated.plan != plan {
                updated.plan = plan
                store.upsert(updated)
            }
            return AccountUsage(account: updated, isActive: isActive, snapshot: snapshot, updatedAt: Date())
        } catch {
            return AccountUsage(account: account, isActive: isActive, error: error.localizedDescription, updatedAt: Date())
        }
    }

    public func remove(_ account: SavedAccount) { store.remove(account) }

    public func rename(_ account: SavedAccount, to label: String?) {
        var a = account
        a.label = (label?.trimmingCharacters(in: .whitespaces)).flatMap { $0.isEmpty ? nil : $0 }
        store.upsert(a)
    }

    // MARK: - 新增账号

    /// 当前 live 凭据指纹，用于检测「用户在终端里登录了新账号」
    public func liveFingerprint(_ id: ProviderID) -> String? {
        provider(id).readLive().map { provider(id).fingerprint($0) }
    }

    /// 在终端中运行官方登录命令（Claude / Codex）。登录完成后 cc-bar 会自动识别并保存新账号。
    public func openLoginInTerminal(_ id: ProviderID) throws -> URL {
        let command: String
        switch id {
        case .claude: command = "claude auth login"
        case .codex: command = "codex login"
        case .antigravity: command = "agy"
        }
        let script = """
        #!/bin/zsh -l
        clear
        echo "cc-bar：正在为 \(id.displayName) 登录新账号"
        echo "（不需要先退出旧账号，cc-bar 已经保存了它，登录完成后可在菜单栏一键切换）"
        echo
        \(command)
        echo
        echo "✅ 完成，可以关闭此窗口。cc-bar 会自动识别新账号。"
        """
        let url = Paths.caches.appendingPathComponent("login-\(id.rawValue).command")
        try Paths.atomicWrite(Data(script.utf8), to: url, permissions: 0o700)
        return url
    }

    /// 从 Antigravity Tools 导入账号，返回新增数量
    public func importAntigravityTools() async -> Int {
        guard let ag = providers[.antigravity] as? AntigravityProvider else { return 0 }
        var added = 0
        for cred in ag.importCandidates() {
            guard let identity = try? await ag.identify(cred) else { continue }
            let exists = store.find(provider: .antigravity, identity: identity.identity) != nil
            if exists { continue }
            if (try? await save(cred, identity: identity, provider: .antigravity)) != nil { added += 1 }
        }
        return added
    }

    /// 原生 Google 登录添加 Antigravity 账号（不影响 agy 当前账号）
    public func addAntigravityViaOAuth(_ login: GoogleOAuthLogin, openURL: @escaping (URL) -> Void) async throws -> SavedAccount {
        let cred = try await login.login(openURL: openURL)
        let identity = try await provider(.antigravity).identify(cred)
        return try await save(cred, identity: identity, provider: .antigravity)
    }
}
