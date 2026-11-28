import XCTest
@testable import CCBarCore

final class CoreTests: XCTestCase {
    func testVersion() {
        XCTAssertFalse(CCBarCore.version.isEmpty)
    }
}
