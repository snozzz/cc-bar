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
    func fetchUsage(_ c: Credential, isLive: Bool) async throws -> (UsageSnapshot, Credential?) {
        (UsageSnapshot(sections: [UsageSection(id: "x", windows: [RateWindow(id: "w", title: "5 小时", usedPercent: 10)])]), nil)
    }
    func activate(_ c: Credential) throws { live = c }
    func fingerprint(_ c: Credential) -> String { J.string(c.json["token"]) ?? "" }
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
