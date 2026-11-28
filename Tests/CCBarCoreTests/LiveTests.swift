import XCTest
@testable import CCBarCore

/// 依赖本机环境的测试；设置 CCBAR_LIVE_TESTS=1 时运行
final class LiveTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CCBAR_LIVE_TESTS"] == "1", "live tests disabled")
    }

    func testAntigravityClientDiscovery() {
        let start = Date()
        let clients = AntigravityOAuthClient.candidates()
        print("found \(clients.count) client candidates in \(Date().timeIntervalSince(start))s")
        XCTAssertFalse(clients.isEmpty)
        XCTAssertTrue(clients.allSatisfy { $0.id.hasPrefix(AntigravityOAuthClient.projectNumber) })
    }

    func testAntigravityImportedAccountRefresh() async throws {
        let provider = AntigravityProvider()
        let imported = provider.importCandidates()
        try XCTSkipIf(imported.isEmpty)
        let (snap, refreshed) = try await provider.fetchUsage(imported[0], isLive: false)
        XCTAssertNotNil(refreshed, "expired imported token should have been refreshed")
        XCTAssertFalse(snap.sections.isEmpty)
    }
}

/// 真实环境的端到端切换测试（会临时切换 agy 的登录账号并在结束时还原）。
/// 需要 CCBAR_LIVE_SWITCH=1，且 Antigravity Tools 中有一个与 agy 当前不同的账号。
final class LiveSwitchTests: XCTestCase {
    func testAntigravitySwitchRoundTrip() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CCBAR_LIVE_SWITCH"] == "1")
        let original = try XCTUnwrap(Keychain.read(service: "gemini", account: "antigravity"))
        defer {
            if Keychain.read(service: "gemini", account: "antigravity") != original {
                try? Keychain.write(service: "gemini", account: "antigravity", value: original)
            }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-live-\(UUID().uuidString)/accounts.json")
        let manager = AccountManager(store: AccountStore(file: file))
        defer {
            for a in manager.store.all() { manager.store.remove(a) }
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }

        let live = await manager.syncLive(.antigravity)
        let me = try XCTUnwrap(live.account)
        let imported = await manager.importAntigravityTools()
        try XCTSkipIf(imported == 0, "no second account to switch to")
        let other = try XCTUnwrap(manager.store.all(.antigravity).first { $0.id != me.id })

        // 切到另一个账号
        try await manager.switchTo(other)
        let afterSwitch = await manager.syncLive(.antigravity)
        XCTAssertEqual(afterSwitch.account?.id, other.id)
        let rows = await manager.fetchUsage(other, liveCredential: afterSwitch.credential)
        let usage = try XCTUnwrap(rows.first)
        XCTAssertNil(usage.error)
        XCTAssertNotNil(usage.snapshot)
        print("switched to \(other.email ?? "?"): \(usage.snapshot?.primaryWindows.map { "\($0.title) \(Int($0.usedPercent))%" } ?? [])")

        // 切回
        try await manager.switchTo(me)
        let back = await manager.syncLive(.antigravity)
        XCTAssertEqual(back.account?.id, me.id)
        let restored = try XCTUnwrap(Keychain.read(service: "gemini", account: "antigravity"))
        // 内容等价（JSON 字段顺序可能不同）
        func decode(_ s: String) -> NSDictionary? {
            let b64 = s.hasPrefix("go-keyring-base64:") ? String(s.dropFirst(18)) : s
            return Data(base64Encoded: b64).flatMap { try? JSONSerialization.jsonObject(with: $0) as? NSDictionary }
        }
        XCTAssertEqual(J.string((decode(restored)?["token"] as? [String: Any])?["refresh_token"]),
                       J.string((decode(original)?["token"] as? [String: Any])?["refresh_token"]))
    }
}

/// 在 CODEX_HOME 指向的（临时副本）目录里实际切换 Codex 工作区。需 CCBAR_LIVE_CODEX_WS=1，且 CODEX_HOME 不能是 ~/.codex
final class LiveCodexWorkspaceTests: XCTestCase {
    func testSwitchWorkspaceInCopy() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CCBAR_LIVE_CODEX_WS"] == "1", "live tests disabled")
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["CODEX_HOME"])
        XCTAssertFalse(home.hasSuffix("/.codex"), "只能在副本上运行")
        let codex = CodexProvider()
        let live = try XCTUnwrap(codex.readLive())
        let list = try await codex.workspaces(for: live)
        print("workspaces:", list.map { "\($0.title) \($0.plan ?? "-") switchable=\($0.switchable)" })
        let target = try XCTUnwrap(list.first { $0.id != codex.selectedWorkspace(live) && $0.switchable })
        let switched = try await codex.credential(live, selecting: target.id)
        XCTAssertEqual(codex.fingerprint(switched), codex.fingerprint(live), "refresh token 不变")
        try codex.activate(switched)
        let (snap, refreshed) = try await codex.fetchUsage(try XCTUnwrap(codex.readLive()), isLive: true)
        XCTAssertNil(refreshed)
        XCTAssertEqual(snap.plan, target.plan)
        print("after switch: plan=\(snap.plan ?? "-") windows=\(snap.primaryWindows.map { "\($0.title) \(Int($0.usedPercent))%" })")
    }
}
