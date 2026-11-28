import XCTest
@testable import CCBarCore

final class CoreTests: XCTestCase {
    func testISODates() {
        XCTAssertNotNil(J.parseISO("2026-11-28T11:49:59.993839+00:00"))
        XCTAssertNotNil(J.parseISO("2026-12-04T14:10:24Z"))
        XCTAssertNotNil(J.parseISO("2026-11-28T07:05:02.251Z"))
        XCTAssertNotNil(J.parseISO("2026-11-28T15:49:57.463125+08:00"))
        XCTAssertEqual(J.date(1795864249)?.timeIntervalSince1970, 1795864249)
        XCTAssertEqual(J.date(1795867937004)?.timeIntervalSince1970, 1795867937.004)
    }

    func testFormat() {
        XCTAssertEqual(Format.tokens(1_234), "1.23K")
        XCTAssertEqual(Format.tokens(12_345_678), "12.3M")
        XCTAssertEqual(Format.windowTitle(seconds: 18000), "5 小时")
        XCTAssertEqual(Format.windowTitle(seconds: 604800), "本周")
        XCTAssertEqual(Format.usd(3.214), "$3.21")
    }

    func testPace() {
        let now = Date()
        let w = RateWindow(id: "w", title: "本周", usedPercent: 30, resetsAt: now.addingTimeInterval(3.5 * 86400), windowSeconds: 7 * 86400)
        XCTAssertEqual(w.expectedPercent(now: now) ?? 0, 50, accuracy: 0.01)
    }

    func testKeychainRoundTrip() throws {
        let service = "cc-bar.test.\(UUID().uuidString.prefix(6))"
        let value = #"{"a":"b \"quoted\" 中文","n":1}"#
        try Keychain.write(service: service, account: "t", value: value)
        XCTAssertEqual(Keychain.read(service: service, account: "t"), value)
        try Keychain.write(service: service, account: "t", value: "v2")
        XCTAssertEqual(Keychain.read(service: service, account: "t"), "v2")
        Keychain.delete(service: service, account: "t")
        XCTAssertNil(Keychain.read(service: service, account: "t"))
    }
}
