import XCTest
@testable import CCBarCore

/// 用假的 Provider 验证账号同步/切换逻辑（不触碰真实 CLI 凭据）
final class FakeProvider: UsageProvider, @unchecked Sendable {
    let id: ProviderID
    var live: Credential?
    init(_ id: ProviderID) { self.id = id }
    func readLive() -> Credential? { live }
    func identify(_ c: Credential) async throws -> AccountIdentity {
        let email = J.string(c.json["email"]) ?? "?"
        return AccountIdentity(identity: email, email: email, plan: "Pro")
    }
    /// 这些 token 已被服务端吊销
    var revoked: Set<String> = []
    func fetchUsage(_ c: Credential, isLive: Bool) async throws -> (UsageSnapshot, Credential?) {
        if revoked.contains(J.string(c.json["token"]) ?? "") { throw ProviderError.loginExpired("revoked") }
        return (UsageSnapshot(sections: [UsageSection(id: "x", windows: [RateWindow(id: "w", title: "5 小时", usedPercent: 10)])]), nil)
    }
    func activate(_ c: Credential) throws { live = c }
    func fingerprint(_ c: Credential) -> String { J.string(c.json["token"]) ?? "" }

    // 隔离登录：登录结果写在 dir/cred.json
    func isolatedLoginCommand(dir: URL) -> (env: [String: String], command: String)? {
        (["FAKE_HOME": dir.path], "fake login")
    }
    func readIsolated(dir: URL) -> Credential? {
        (try? Data(contentsOf: dir.appendingPathComponent("cred.json"))).flatMap { $0.jsonObject() }.flatMap(Credential.init(json:))
    }
    func cleanupIsolated(dir: URL) { try? FileManager.default.removeItem(at: dir) }
}

final class AccountTests: XCTestCase {
    var store: AccountStore!
    var fake: FakeProvider!
    var manager: AccountManager!
    var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-test-\(UUID().uuidString).json")
        store = AccountStore(file: file)
        fake = FakeProvider(.codex)
        manager = AccountManager(store: store, providers: [fake])
    }

    override func tearDown() {
        for a in store.all() { store.remove(a) }
        try? FileManager.default.removeItem(at: file)
    }

    func cred(_ email: String, _ token: String) -> Credential { Credential(json: ["email": email, "token": token])! }

    func testAutoCaptureAndSwitch() async throws {
        try skipWithoutKeychain()
        fake.live = cred("a@x.com", "t1")
        let s1 = await manager.syncLive(.codex)
        XCTAssertEqual(s1.account?.email, "a@x.com")

        // 用户在终端登录了 b
        fake.live = cred("b@x.com", "t2")
        let s2 = await manager.syncLive(.codex)
        XCTAssertEqual(store.all(.codex).count, 2)
        XCTAssertEqual(s2.account?.email, "b@x.com")

        // CLI 刷新了 b 的 token → 同步时更新保存的凭据
        fake.live = cred("b@x.com", "t3")
        await manager.syncLive(.codex)
        let b = store.find(provider: .codex, identity: "b@x.com")!
        XCTAssertEqual(J.string(store.secret(for: b)?.json["token"]), "t3")

        // 切回 a
        let a = store.find(provider: .codex, identity: "a@x.com")!
        try await manager.switchTo(a)
        XCTAssertEqual(J.string(fake.live?.json["email"]), "a@x.com")
        XCTAssertEqual(J.string(fake.live?.json["token"]), "t1")

        // 元数据持久化
        let reloaded = AccountStore(file: file)
        XCTAssertEqual(reloaded.all(.codex).map(\.email), ["a@x.com", "b@x.com"])
    }
}

final class IsolatedLoginTests: XCTestCase {
    var store: AccountStore!
    var fake: FakeProvider!
    var manager: AccountManager!
    var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-test-\(UUID().uuidString).json")
        store = AccountStore(file: file)
        fake = FakeProvider(.codex)
        manager = AccountManager(store: store, providers: [fake])
    }

    override func tearDown() {
        for a in store.all() { store.remove(a) }
        try? FileManager.default.removeItem(at: file)
    }

    func cred(_ email: String, _ token: String) -> Credential { Credential(json: ["email": email, "token": token])! }

    func write(_ c: Credential, to login: AccountManager.IsolatedLogin) throws {
        try JSONSerialization.data(withJSONObject: c.json).write(to: login.dir.appendingPathComponent("cred.json"))
    }

    /// 新增账号在独立目录里登录，CLI 当前账号保持不变
    func testAddAccountDoesNotTouchLiveLogin() async throws {
        try skipWithoutKeychain()
        fake.live = cred("a@x.com", "t1")
        await manager.syncLive(.codex)

        let login = try manager.beginIsolatedLogin(.codex)
        let script = try String(contentsOf: login.script, encoding: .utf8)
        XCTAssertTrue(script.contains("export FAKE_HOME='\(login.dir.path)'"))
        XCTAssertTrue(script.contains("fake login"))

        let pending = try await manager.collectIsolatedLogin(login)
        XCTAssertNil(pending, "尚未登录完成")

        try write(cred("b@x.com", "t2"), to: login)
        let added = try await manager.collectIsolatedLogin(login)
        XCTAssertEqual(added?.email, "b@x.com")
        XCTAssertEqual(J.string(fake.live?.json["email"]), "a@x.com", "CLI 当前账号不应改变")
        XCTAssertEqual(store.all(.codex).count, 2)

        manager.finishIsolatedLogin(login)
        XCTAssertFalse(FileManager.default.fileExists(atPath: login.dir.path))
    }

    /// 登录已失效的账号重新登录后更新原条目（备注名保留）
    func testReloginUpdatesExistingAccount() async throws {
        try skipWithoutKeychain()
        fake.live = cred("a@x.com", "t1")
        await manager.syncLive(.codex)
        let a = store.find(provider: .codex, identity: "a@x.com")!
        manager.rename(a, to: "主号")
        fake.live = cred("b@x.com", "t2")   // CLI 换成了 b

        let login = try manager.beginIsolatedLogin(.codex)
        defer { manager.finishIsolatedLogin(login) }
        try write(cred("a@x.com", "t9"), to: login)
        let updated = try await manager.collectIsolatedLogin(login)
        XCTAssertEqual(updated?.id, a.id)
        XCTAssertEqual(store.account(id: a.id)?.label, "主号")
        XCTAssertEqual(J.string(store.secret(for: a)?.json["token"]), "t9")
        XCTAssertEqual(J.string(fake.live?.json["email"]), "b@x.com")
    }

    /// 切换到已被吊销的账号时拒绝，CLI 保持原样
    func testSwitchRefusesRevokedAccount() async throws {
        try skipWithoutKeychain()
        fake.live = cred("a@x.com", "t1")
        await manager.syncLive(.codex)
        fake.live = cred("b@x.com", "t2")
        await manager.syncLive(.codex)
        fake.revoked = ["t1"]   // a 在 CLI 里 logout 过

        let a = store.find(provider: .codex, identity: "a@x.com")!
        do {
            try await manager.switchTo(a)
            XCTFail("应拒绝切换")
        } catch {
            XCTAssertTrue(ProviderError.isLoginExpired(error))
        }
        XCTAssertEqual(J.string(fake.live?.json["token"]), "t2")

        let usage = await manager.fetchUsage(a, liveCredential: nil)
        XCTAssertEqual(usage.map(\.needsRelogin), [true])
    }

    func testSweepRemovesStaleLoginDirs() throws {
        let login = try manager.beginIsolatedLogin(.codex)
        manager.sweepStaleLogins(olderThan: 3600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: login.dir.path), "新的登录目录不应被清理")
        manager.sweepStaleLogins(olderThan: -1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: login.dir.path))
    }
}

final class LoginErrorTests: XCTestCase {
    func testClassifyRefresh() {
        XCTAssertTrue(ProviderError.isLoginExpired(ProviderError.classifyRefresh(HTTPError.status(400, "{\"error\":\"invalid_grant\"}"))))
        XCTAssertTrue(ProviderError.isLoginExpired(ProviderError.classifyRefresh(HTTPError.status(401, ""))))
        XCTAssertFalse(ProviderError.isLoginExpired(ProviderError.classifyRefresh(HTTPError.status(429, ""))))
        XCTAssertFalse(ProviderError.isLoginExpired(ProviderError.classifyRefresh(HTTPError.status(503, ""))))
        XCTAssertFalse(ProviderError.isLoginExpired(ProviderError.classifyRefresh(URLError(.notConnectedToInternet))))
    }

    /// 与 Claude Code 的规则一致：`Claude Code-credentials-` + sha256(目录) 前 8 位
    func testClaudeIsolatedKeychainService() {
        XCTAssertEqual(ClaudeProvider.isolatedService(dir: URL(fileURLWithPath: "/tmp/cc-bar-test")),
                       "Claude Code-credentials-d695a1e6")
    }

    func testCodexIsolatedLogin() throws {
        let codex = CodexProvider()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-codex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cmd = codex.isolatedLoginCommand(dir: dir)
        XCTAssertEqual(cmd?.env["CODEX_HOME"], dir.path)
        XCTAssertNil(codex.readIsolated(dir: dir))
        let auth: [String: Any] = ["tokens": ["access_token": "a", "refresh_token": "r", "id_token": "i"]]
        try JSONSerialization.data(withJSONObject: auth).write(to: dir.appendingPathComponent("auth.json"))
        XCTAssertEqual(J.string(J.dict(codex.readIsolated(dir: dir)?.json["tokens"])?["refresh_token"]), "r")
    }

    func testShellQuote() {
        XCTAssertEqual(AccountManager.shellQuote("/a b/it's"), "'/a b/it'\\''s'")
    }
}

final class SafetyTests: XCTestCase {
    /// 当前账号无法识别时拒绝切换
    final class FailingIdentify: UsageProvider, @unchecked Sendable {
        let id = ProviderID.codex
        var live: Credential?
        var failIdentify = false
        func readLive() -> Credential? { live }
        func identify(_ c: Credential) async throws -> AccountIdentity {
            if failIdentify { throw ProviderError.unsupported("offline") }
            return AccountIdentity(identity: J.string(c.json["email"]) ?? "?", email: J.string(c.json["email"]), plan: nil)
        }
        func fetchUsage(_ c: Credential, isLive: Bool) async throws -> (UsageSnapshot, Credential?) { (UsageSnapshot(sections: []), nil) }
        func activate(_ c: Credential) throws { live = c }
        func fingerprint(_ c: Credential) -> String { J.string(c.json["token"]) ?? "" }
    }

    func testRefusesSwitchWhenCurrentUnsaved() async throws {
        try skipWithoutKeychain()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-safe-\(UUID().uuidString).json")
        let store = AccountStore(file: file)
        let p = FailingIdentify()
        let manager = AccountManager(store: store, providers: [p])
        defer { for a in store.all() { store.remove(a) }; try? FileManager.default.removeItem(at: file) }

        p.live = Credential(json: ["email": "a@x.com", "token": "ta"])!
        await manager.syncLive(.codex)
        let a = store.all(.codex)[0]
        // 用户登录了 b，但此时离线无法识别
        p.live = Credential(json: ["email": "b@x.com", "token": "tb"])!
        p.failIdentify = true
        do {
            try await manager.switchTo(a)
            XCTFail("should refuse")
        } catch {}
        XCTAssertEqual(J.string(p.live?.json["token"]), "tb", "unsaved login must not be overwritten")
    }

    func testAtomicWriteFollowsSymlink() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.json")
        let link = dir.appendingPathComponent("link.json")
        try Data("old".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try Paths.atomicWrite(Data("new".utf8), to: link)
        XCTAssertEqual(try String(contentsOf: real, encoding: .utf8), "new")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), real.path)
    }
}

/// 工作区：同一登录（同一 refresh token）可在个人 / Business 工作区间切换
final class FakeWorkspaceProvider: WorkspaceProvider, @unchecked Sendable {
    let id = ProviderID.codex
    var live: Credential?
    var identityOf: (Credential) -> String = { J.string($0.json["email"]) ?? "?" }
    func readLive() -> Credential? { live }
    func identify(_ c: Credential) async throws -> AccountIdentity {
        AccountIdentity(identity: identityOf(c), email: J.string(c.json["email"]), plan: nil)
    }
    func fetchUsage(_ c: Credential, isLive: Bool) async throws -> (UsageSnapshot, Credential?) {
        try await fetchUsage(c, isLive: isLive, workspace: selectedWorkspace(c) ?? "p")
    }
    func activate(_ c: Credential) throws { live = c }
    func fingerprint(_ c: Credential) -> String { J.string(c.json["token"]) ?? "" }
    func workspaces(for c: Credential) async throws -> [Workspace] {
        [Workspace(id: "p", name: nil, plan: "Plus", personal: true, switchable: true),
         Workspace(id: "b", name: "Acme", plan: "Business", personal: false, switchable: true)]
    }
    func selectedWorkspace(_ c: Credential) -> String? { J.string(c.json["ws"]) }
    func fetchUsage(_ c: Credential, isLive: Bool, workspace: String) async throws -> (UsageSnapshot, Credential?) {
        let used: Double = workspace == "p" ? 100 : 5
        return (UsageSnapshot(sections: [UsageSection(id: "x", windows: [RateWindow(id: "5h", title: "5 小时", usedPercent: used)])],
                              plan: workspace == "p" ? "Plus" : "Business"), nil)
    }
    func credential(_ c: Credential, selecting workspace: String) async throws -> Credential {
        var json = c.json
        json["ws"] = workspace
        return Credential(json: json)!
    }
}

final class WorkspaceTests: XCTestCase {
    var store: AccountStore!
    var fake: FakeWorkspaceProvider!
    var manager: AccountManager!
    var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-test-\(UUID().uuidString).json")
        store = AccountStore(file: file)
        fake = FakeWorkspaceProvider()
        manager = AccountManager(store: store, providers: [fake])
    }

    override func tearDown() {
        for a in store.all() { store.remove(a) }
        try? FileManager.default.removeItem(at: file)
    }

    func cred(_ ws: String, token: String = "rt1") -> Credential {
        Credential(json: ["email": "me@x.com", "token": token, "ws": ws])!
    }

    func testOneRowPerWorkspace() async throws {
        try skipWithoutKeychain()
        fake.live = cred("p")
        let live = await manager.syncLive(.codex)
        let rows = await manager.fetchUsage(live.account!, liveCredential: live.credential)
        XCTAssertEqual(rows.map { $0.workspace?.id }, ["p", "b"])
        XCTAssertEqual(rows.map(\.isActive), [true, false])
        XCTAssertEqual(rows.map(\.plan), ["Plus", "Business"])
        XCTAssertEqual(Set(rows.map(\.id)).count, 2)
    }

    /// 同一登录内切换工作区：不新增账号、refresh token 不变
    func testSwitchWorkspaceWithinLogin() async throws {
        try skipWithoutKeychain()
        fake.live = cred("p")
        let account = await manager.syncLive(.codex).account!
        try await manager.switchTo(account, workspace: "b")
        XCTAssertEqual(J.string(fake.live?.json["ws"]), "b")
        XCTAssertEqual(J.string(fake.live?.json["token"]), "rt1")
        await manager.syncLive(.codex)
        XCTAssertEqual(store.all(.codex).count, 1, "切换工作区后仍是同一个账号")
        XCTAssertEqual(J.string(store.secret(for: account)?.json["ws"]), "b")
    }

    /// 切换到另一个登录的指定工作区
    func testSwitchToOtherLoginWorkspace() async throws {
        try skipWithoutKeychain()
        fake.live = cred("p")
        let me = await manager.syncLive(.codex).account!
        fake.live = Credential(json: ["email": "other@x.com", "token": "rt9", "ws": "p"])!
        await manager.syncLive(.codex)
        try await manager.switchTo(me, workspace: "b")
        XCTAssertEqual(J.string(fake.live?.json["email"]), "me@x.com")
        XCTAssertEqual(J.string(fake.live?.json["ws"]), "b")
    }

    /// 旧版本保存的「用户ID:工作区ID」身份自动迁移到「用户ID」，不产生重复账号
    func testLegacyIdentityMigrates() async throws {
        try skipWithoutKeychain()
        let legacy = SavedAccount(provider: .codex, identity: "me@x.com:ws-old", email: "me@x.com", label: "主号", plan: "Plus")
        store.upsert(legacy)
        try store.setSecret(cred("p", token: "old"), for: legacy)
        fake.live = cred("p", token: "rt2")
        let synced = await manager.syncLive(.codex).account
        XCTAssertEqual(synced?.id, legacy.id)
        XCTAssertEqual(store.all(.codex).count, 1)
        XCTAssertEqual(store.account(id: legacy.id)?.identity, "me@x.com")
        XCTAssertEqual(store.account(id: legacy.id)?.label, "主号")
        XCTAssertEqual(J.string(store.secret(for: legacy)?.json["token"]), "rt2")
    }
}

final class CodexWorkspaceParsingTests: XCTestCase {
    func jwt(_ claims: [String: Any]) -> String {
        let body = try! JSONSerialization.data(withJSONObject: claims).base64EncodedString()
            .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        return "e30.\(body).sig"
    }

    func testParseWorkspaces() {
        let json: [String: Any] = [
            "account_ordering": ["b", "p"],
            "accounts": [
                ["id": "p", "structure": "personal", "plan_type": "plus", "can_access_with_session": true, "is_deactivated": false],
                ["id": "b", "structure": "workspace", "plan_type": "team", "name": "Acme", "can_access_with_session": true],
                ["id": "x", "structure": "workspace", "plan_type": "team", "is_deactivated": true],
                ["id": "s", "structure": "workspace", "plan_type": "enterprise", "can_access_with_session": false],
            ],
        ]
        let list = CodexProvider.parseWorkspaces(json)
        XCTAssertEqual(list.map(\.id), ["b", "p", "s"])
        XCTAssertEqual(list[0].plan, "Business")
        XCTAssertEqual(list[0].title, "Acme")
        XCTAssertEqual(list[1].title, "个人")
        XCTAssertFalse(list[2].switchable)
    }

    /// Codex 身份只取用户 ID：切换工作区（account_id 变化）后仍是同一账号
    func testIdentityIgnoresWorkspace() async throws {
        let codex = CodexProvider()
        func cred(account: String) -> Credential {
            let auth: [String: Any] = ["chatgpt_user_id": "user-1", "chatgpt_account_id": "p", "chatgpt_plan_type": "plus"]
            return Credential(json: ["tokens": [
                "id_token": jwt(["email": "me@x.com", "https://api.openai.com/auth": auth]),
                "access_token": jwt(["https://api.openai.com/auth": auth]),
                "refresh_token": "r", "account_id": account,
            ]])!
        }
        let a = try await codex.identify(cred(account: "p"))
        let b = try await codex.identify(cred(account: "b"))
        XCTAssertEqual(a.identity, "user-1")
        XCTAssertEqual(a.identity, b.identity)
        XCTAssertEqual(codex.selectedWorkspace(cred(account: "b")), "b")
    }
}

/// 旧 agy 会话刷新时把登录写回去：cc-bar 应恢复为用户选定的账号；用户主动重新登录则跟随
final class PinTests: XCTestCase {
    var store: AccountStore!
    var fake: FakeProvider!
    var manager: AccountManager!
    var file: URL!

    override func setUp() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-pin-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("accounts.json")
        store = AccountStore(file: file)
        fake = FakeProvider(.antigravity)
        manager = AccountManager(store: store, providers: [fake])
    }

    override func tearDown() {
        for a in store.all() { store.remove(a) }
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    /// 被其它工具切到第三个账号：不是「切换前的账号」，不干预
    func testDoesNotFightOtherTools() async throws {
        try skipWithoutKeychain()
        for (e, t) in [("a@x.com", "ta"), ("c@x.com", "tc"), ("b@x.com", "tb")] {
            fake.live = cred(e, t)
            await manager.syncLive(.antigravity)
        }
        let a = store.find(provider: .antigravity, identity: "a@x.com")!
        try await manager.switchTo(a)   // 从 b 切到 a
        fake.live = cred("c@x.com", "tc")
        XCTAssertNil(manager.restorePinIfReverted(.antigravity))
        XCTAssertEqual(J.string(fake.live?.json["email"]), "c@x.com")
    }

    func cred(_ email: String, _ token: String) -> Credential { Credential(json: ["email": email, "token": token])! }

    func testRestoresPinnedAccountAfterOldSessionWritesBack() async throws {
        try skipWithoutKeychain()
        fake.live = cred("a@x.com", "ta")
        await manager.syncLive(.antigravity)
        fake.live = cred("b@x.com", "tb")
        await manager.syncLive(.antigravity)
        let a = store.find(provider: .antigravity, identity: "a@x.com")!
        let b = store.find(provider: .antigravity, identity: "b@x.com")!

        try await manager.switchTo(a)
        XCTAssertEqual(manager.pinnedAccountID(.antigravity), a.id)

        // 仍在运行、登录着 b 的 agy 会话刷新 token 后写回（refresh token 不变）
        fake.live = cred("b@x.com", "tb")
        let r = manager.restorePinIfReverted(.antigravity)
        XCTAssertEqual(r?.from.id, b.id)
        XCTAssertEqual(J.string(fake.live?.json["email"]), "a@x.com")

        // syncLive 也会顺带恢复并报告
        fake.live = cred("b@x.com", "tb")
        let live = await manager.syncLive(.antigravity)
        XCTAssertEqual(live.reverted?.id, b.id)
        XCTAssertEqual(live.account?.id, a.id)
    }

    func testFollowsDeliberateNewLogin() async throws {
        try skipWithoutKeychain()
        fake.live = cred("a@x.com", "ta")
        await manager.syncLive(.antigravity)
        fake.live = cred("b@x.com", "tb")
        await manager.syncLive(.antigravity)
        let a = store.find(provider: .antigravity, identity: "a@x.com")!
        try await manager.switchTo(a)

        // 用户在 agy 里重新登录了 b（全新的 token）→ 视为主动切换
        fake.live = cred("b@x.com", "tb-new")
        let live = await manager.syncLive(.antigravity)
        XCTAssertNil(live.reverted)
        XCTAssertEqual(live.account?.email, "b@x.com")
        XCTAssertNil(manager.restorePinIfReverted(.antigravity))
        XCTAssertEqual(J.string(fake.live?.json["token"]), "tb-new")
    }
}

final class GeminiWindowTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testFiveHourBindingWithWeeklyUnknown() {
        let ws = AntigravityProvider.geminiWindows(0.86, reset: now.addingTimeInterval(4 * 3600), kinds: [.fiveHour, .weekly], now: now)
        XCTAssertEqual(ws.map(\.title), ["5 小时", "本周"])
        XCTAssertEqual(ws[0].usedPercent, 14, accuracy: 0.01)
        XCTAssertFalse(ws[0].unknown)
        XCTAssertTrue(ws[1].unknown)
    }

    func testFamilyAccountOnlyWeekly() {
        let ws = AntigravityProvider.geminiWindows(0.69, reset: now.addingTimeInterval(4 * 86400), kinds: [.weekly], now: now)
        XCTAssertEqual(ws.map(\.title), ["本周"])
        XCTAssertEqual(ws[0].usedPercent, 31, accuracy: 0.01)
    }

    func testUnusedPoolMeansAllWindowsZero() {
        let ws = AntigravityProvider.geminiWindows(1, reset: now.addingTimeInterval(5 * 3600), kinds: [.fiveHour, .weekly], now: now)
        XCTAssertFalse(ws.contains { $0.unknown })
        XCTAssertEqual(ws.map(\.usedPercent), [0, 0])
    }

    func testWithoutStructureInfersFromReset() {
        XCTAssertEqual(AntigravityProvider.geminiWindows(0.5, reset: now.addingTimeInterval(3 * 86400), kinds: nil, now: now).map(\.title), ["本周"])
        XCTAssertEqual(AntigravityProvider.geminiWindows(0.5, reset: now.addingTimeInterval(3600), kinds: nil, now: now).map(\.title), ["5 小时", "本周"])
    }
}

final class AgyUsageParsingTests: XCTestCase {
    func testParsesAgyUsageGroups() throws {
        let json = """
        [{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 3.8 Flash",
          "buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.62,"reset_time":"2026-12-04T14:18:36Z"},
                     {"id":"gemini-5h","window":"5h","remaining_fraction":0.81,"reset_time":"2026-11-30T18:43:52Z"}]},
         {"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, GPT-OSS 120B",
          "buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]
        """
        let groups = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        let sections = try XCTUnwrap(AntigravityProvider.parseAgyGroups(groups))
        XCTAssertEqual(sections.map(\.title), ["Gemini 模型", "Claude / GPT 模型"])
        XCTAssertEqual(sections[0].subtitle, "包含 Gemini 4 Neon、Gemini 4 Carbon、Gemini 3.8 Flash")
        XCTAssertEqual(sections[0].windows.map(\.title), ["5 小时", "本周"])
        XCTAssertEqual(sections[0].windows[1].usedPercent, 38, accuracy: 0.01)
        XCTAssertNil(sections[1].windows[0].resetsAt, "1970 表示窗口尚未开始")
    }
}
