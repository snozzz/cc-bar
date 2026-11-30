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
        /// 正在运行的旧会话把登录改回了这个账号，cc-bar 已恢复为用户选定的账号
        public var reverted: SavedAccount?
    }

    /// 同步 CLI 当前账号：识别身份并保存/更新到账号库
    @discardableResult
    public func syncLive(_ id: ProviderID) async -> LiveState {
        let p = provider(id)
        let reverted = restorePinIfReverted(id)?.from
        guard let live = p.readLive() else { return LiveState(account: nil, credential: nil, error: nil, reverted: reverted) }
        let fp = p.fingerprint(live)
        let isNewLogin = !store.all(id).contains { store.secret(for: $0).map { p.fingerprint($0) == fp } ?? false }
        do {
            let identity = try await p.identify(live)
            let account = try await save(live, identity: identity, provider: id)
            // 新的登录（凭据与所有已保存账号都不同）说明是用户在 CLI 里主动登录的，选定账号跟着它走
            if Self.restoresEnabled && Self.pinnable.contains(id) && (isNewLogin || pin(id) == nil) { setPin(id, account.id) }
            return LiveState(account: account, credential: live, error: nil, reverted: reverted)
        } catch {
            return LiveState(account: nil, credential: live, error: error.localizedDescription, reverted: reverted)
        }
    }

    // MARK: - 选定账号

    /// 切换后记住用户选定的账号，以及从哪个账号切过来，用来识别「仍在运行的旧会话刷新 token 时把登录写回去」。
    /// 只对 Antigravity 生效：Google 刷新不会轮换 refresh token，旧会话写回的凭据与已保存的那份完全相同，
    /// 能可靠识别，恢复也不会让任何 token 失效。（Claude / Codex 的 refresh token 会轮换，不做自动恢复）
    static let pinnable: Set<ProviderID> = [.antigravity]

    /// 调试命令 / 截图模式下关闭，避免与正在运行的 cc-bar 互相覆盖
    public static var restoresEnabled = true

    struct Pin: Codable {
        var account: String
        /// 从哪个账号切换过来：只有 CLI 被改回成这个账号时才恢复（其它工具切到别的账号不干预）
        var from: String?
        var at: Date
    }

    /// 选定账号存在 Application Support 的文件里，所有 cc-bar 实例共用同一份
    private var pinsFile: URL { store.directory.appendingPathComponent("pins.json") }
    private let pinsLock = NSLock()

    private func loadPins() -> [String: Pin] {
        guard let data = try? Data(contentsOf: pinsFile) else { return [:] }
        return (try? JSONDecoder().decode([String: Pin].self, from: data)) ?? [:]
    }

    func pin(_ id: ProviderID) -> Pin? {
        pinsLock.withLock { loadPins()[id.rawValue] }
    }

    public func pinnedAccountID(_ id: ProviderID) -> String? { pin(id)?.account }

    func setPin(_ id: ProviderID, _ accountID: String?, from: String? = nil) {
        pinsLock.withLock {
            var pins = loadPins()
            pins[id.rawValue] = accountID.map { Pin(account: $0, from: from, at: Date()) }
            if let data = try? JSONEncoder().encode(pins) { try? Paths.atomicWrite(data, to: pinsFile, permissions: 0o600) }
        }
    }

    /// CLI 的当前登录若被旧会话改回了「切换前的那个账号」，恢复为用户选定的账号。只做本地读写，可以频繁调用
    @discardableResult
    public func restorePinIfReverted(_ id: ProviderID) -> (restored: SavedAccount, from: SavedAccount)? {
        guard Self.restoresEnabled, Self.pinnable.contains(id), let pin = pin(id), let fromID = pin.from,
              let pinned = store.account(id: pin.account), let pinnedSecret = store.secret(for: pinned),
              let previous = store.account(id: fromID), let previousSecret = store.secret(for: previous) else { return nil }
        let p = provider(id)
        guard let live = p.readLive() else { return nil }
        let fp = p.fingerprint(live)
        guard fp != p.fingerprint(pinnedSecret), fp == p.fingerprint(previousSecret),
              (try? p.activate(pinnedSecret)) != nil else { return nil }
        return (pinned, previous)
    }

    /// 保存凭据（已存在相同身份则更新）
    @discardableResult
    public func save(_ credential: Credential, identity: AccountIdentity, provider id: ProviderID) async throws -> SavedAccount {
        let prepared = await prepare(credential, identity: identity, provider: id)
        var migrated = false
        var existing = store.find(provider: id, identity: identity.identity)
        // 旧版本 Codex 身份为「用户ID:工作区ID」，现在只用用户ID：沿用原条目，避免出现两份相同的 refresh token
        if existing == nil, let legacy = store.all(id).first(where: { $0.identity.hasPrefix(identity.identity + ":") }) {
            existing = legacy
            existing?.identity = identity.identity
            migrated = true
        }
        var account = existing
            ?? SavedAccount(provider: id, identity: identity.identity, email: identity.email, plan: identity.plan)
        var changed = migrated || store.account(id: account.id) == nil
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

    /// 切换到指定账号（可指定工作区；同一登录内切换工作区不需要重新登录）
    public func switchTo(_ account: SavedAccount, workspace: String? = nil) async throws {
        let p = provider(account.provider)
        let current = await syncLive(account.provider)   // 先保存当前账号的最新凭据
        if current.account?.id == account.id {
            guard let workspace, let wp = p as? WorkspaceProvider, let live = current.credential,
                  wp.selectedWorkspace(live) != workspace else { return }
            let switched = try await wp.credential(live, selecting: workspace)
            // 换取期间 CLI 若刚好刷新了 token，不能用旧的 refresh token 覆盖它
            guard let now = p.readLive(), p.fingerprint(now) == p.fingerprint(live) else {
                throw ProviderError.unsupported("\(account.provider.displayName) 刚刚刷新了登录，请再试一次")
            }
            try p.activate(switched)
            try? store.setSecret(switched, for: account)
            return
        }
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
        guard var secret = store.secret(for: account) else {
            throw ProviderError.invalidCredential("找不到该账号的凭据，请重新登录添加")
        }
        // 先确认目标账号的登录还有效（顺便刷新 token），避免把一份已被吊销的凭据写给 CLI
        do {
            let (_, refreshed) = try await p.fetchUsage(secret, isLive: false)
            if let refreshed {
                try? store.setSecret(refreshed, for: account)
                secret = refreshed
            }
        } catch {
            if ProviderError.isLoginExpired(error) { throw error }
            // 网络问题等：不影响切换
        }
        if let workspace, let wp = p as? WorkspaceProvider {
            secret = try await wp.credential(secret, selecting: workspace)
            try? store.setSecret(secret, for: account)
        }
        try p.activate(secret)
        if Self.pinnable.contains(account.provider) { setPin(account.provider, account.id, from: current.account?.id) }
    }

    /// 正在运行的 CLI 会话数（它们仍在使用切换前的账号）
    public func runningSessions(_ id: ProviderID) -> Int {
        let name: String
        switch id {
        case .antigravity: name = "agy"
        case .codex: name = "codex"
        case .claude: name = "claude"
        }
        guard let r = try? Shell.run("/usr/bin/pgrep", ["-x", name], timeout: 5), r.status == 0 else { return 0 }
        return r.stdoutString.split(separator: "\n").count
    }

    /// 查询某个账号的额度，自动持久化刷新后的 token。
    /// 支持工作区的服务会为该登录的每个工作区各返回一行（当前选中的工作区排在服务端给出的位置）
    public func fetchUsage(_ account: SavedAccount, liveCredential: Credential?) async -> [AccountUsage] {
        let isLive = liveCredential != nil
        guard var cred = liveCredential ?? store.secret(for: account) else {
            return [AccountUsage(account: account, isActive: isLive, error: "缺少凭据")]
        }
        let p = provider(account.provider)
        var updated = account
        let primary: AccountUsage
        do {
            let (snapshot, refreshed) = try await p.fetchUsage(cred, isLive: isLive)
            if let refreshed {
                try? store.setSecret(refreshed, for: account)
                cred = refreshed
            }
            if let plan = snapshot.plan, updated.plan != plan {
                updated.plan = plan
                store.upsert(updated)
            }
            primary = AccountUsage(account: updated, isActive: isLive, snapshot: snapshot, updatedAt: Date())
        } catch {
            return [AccountUsage(account: account, isActive: isLive, error: error.localizedDescription,
                                 needsRelogin: ProviderError.isLoginExpired(error), updatedAt: Date())]
        }

        guard let wp = p as? WorkspaceProvider, let list = try? await wp.workspaces(for: cred), list.count > 1 else {
            return [primary]
        }
        let selected = wp.selectedWorkspace(cred)
        let others = await withTaskGroup(of: AccountUsage.self) { group in
            for ws in list where ws.id != selected {
                group.addTask { [cred] in
                    do {
                        let (snapshot, _) = try await wp.fetchUsage(cred, isLive: false, workspace: ws.id)
                        return AccountUsage(account: updated, workspace: ws, isActive: false, snapshot: snapshot, updatedAt: Date())
                    } catch {
                        let message = ws.switchable ? error.localizedDescription : "该工作区需要单独登录（SSO）"
                        return AccountUsage(account: updated, workspace: ws, isActive: false, error: message, updatedAt: Date())
                    }
                }
            }
            var out: [String: AccountUsage] = [:]
            for await usage in group { out[usage.workspace?.id ?? ""] = usage }
            return out
        }
        var rows: [AccountUsage] = []
        for ws in list {
            if ws.id == selected {
                var row = primary
                row.workspace = ws
                rows.append(row)
            } else if let row = others[ws.id] {
                rows.append(row)
            }
        }
        if selected == nil || !list.contains(where: { $0.id == selected }) { rows.insert(primary, at: 0) }
        return rows
    }

    public func remove(_ account: SavedAccount) { store.remove(account) }

    public func rename(_ account: SavedAccount, to label: String?) {
        var a = account
        a.label = (label?.trimmingCharacters(in: .whitespaces)).flatMap { $0.isEmpty ? nil : $0 }
        store.upsert(a)
    }

    // MARK: - 新增账号

    /// 一次进行中的隔离登录：在临时目录里运行官方登录命令
    public struct IsolatedLogin: Sendable {
        public let provider: ProviderID
        public let dir: URL
        public let script: URL
    }

    public func supportsIsolatedLogin(_ id: ProviderID) -> Bool {
        provider(id).isolatedLoginCommand(dir: Paths.caches) != nil
    }

    /// 准备隔离登录：新账号登录到临时目录，CLI 当前的登录完全不受影响（也就不会被吊销）。
    /// 返回的 script 用「终端」打开即可。
    public func beginIsolatedLogin(_ id: ProviderID) throws -> IsolatedLogin {
        let dir = Paths.caches.appendingPathComponent("login-\(id.rawValue)-\(UUID().uuidString.prefix(8).lowercased())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard let (env, command) = provider(id).isolatedLoginCommand(dir: dir) else {
            throw ProviderError.unsupported("\(id.displayName) 不支持在终端中添加账号")
        }
        let exports = env.sorted { $0.key < $1.key }.map { "export \($0.key)=\(Self.shellQuote($0.value))" }
        let script = """
        #!/bin/zsh -l
        clear
        echo "cc-bar：正在为 \(id.displayName) 登录新账号"
        echo "（在独立的临时目录中登录，不会影响也不会退出你当前的账号）"
        echo
        \(exports.joined(separator: "\n"))
        \(command)
        echo
        echo "✅ 完成，可以关闭此窗口。cc-bar 会自动识别并保存新账号。"
        """
        let url = dir.appendingPathComponent("login.command")
        try Paths.atomicWrite(Data(script.utf8), to: url, permissions: 0o700)
        return IsolatedLogin(provider: id, dir: dir, script: url)
    }

    /// 检查隔离登录是否完成：完成则识别并保存账号（已存在的同一账号会更新凭据），否则返回 nil
    public func collectIsolatedLogin(_ login: IsolatedLogin) async throws -> SavedAccount? {
        let p = provider(login.provider)
        guard let cred = p.readIsolated(dir: login.dir) else { return nil }
        let identity = try await p.identify(cred)
        let account = try await save(cred, identity: identity, provider: login.provider)
        // 该账号恰好也是 CLI 当前账号（CLI 的登录已失效时的「重新登录」），顺便把新凭据交给 CLI
        if let live = p.readLive(), (try? await p.identify(live))?.identity == identity.identity,
           let saved = store.secret(for: account) {
            try? p.activate(saved)
        }
        return account
    }

    /// 清理隔离登录的临时目录与临时凭据
    public func finishIsolatedLogin(_ login: IsolatedLogin) {
        provider(login.provider).cleanupIsolated(dir: login.dir)
    }

    /// 清理被取消或中断的隔离登录（超过 30 分钟的临时目录及其临时凭据），以及旧版本留下的登录脚本
    public func sweepStaleLogins(olderThan age: TimeInterval = 1800) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.creationDateKey, .isDirectoryKey]
        guard let items = try? fm.contentsOfDirectory(at: Paths.caches, includingPropertiesForKeys: keys) else { return }
        for url in items where url.lastPathComponent.hasPrefix("login-") {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isDirectory == true else {
                if url.pathExtension == "command" { try? fm.removeItem(at: url) }
                continue
            }
            guard let created = values?.creationDate, Date().timeIntervalSince(created) > age else { continue }
            let parts = url.lastPathComponent.split(separator: "-")
            if parts.count >= 2, let id = ProviderID(rawValue: String(parts[1])) {
                if let p = providers[id] { p.cleanupIsolated(dir: url) } else { try? fm.removeItem(at: url) }
            } else {
                try? fm.removeItem(at: url)
            }
        }
    }

    static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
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
