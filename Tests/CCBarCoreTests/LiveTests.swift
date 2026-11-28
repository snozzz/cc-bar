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
