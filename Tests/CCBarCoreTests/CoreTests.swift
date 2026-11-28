import XCTest
@testable import CCBarCore

/// CI 机器上没有可用的登录钥匙串，跳过依赖钥匙串的测试
func skipWithoutKeychain() throws {
    try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil, "keychain unavailable on CI")
}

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
        try skipWithoutKeychain()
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

final class JSONTests: XCTestCase {
    func testNumbersOneAndZero() throws {
        let obj = try JSONSerialization.jsonObject(with: Data(#"{"a":1,"b":0,"c":true,"d":0.5}"#.utf8)) as! [String: Any]
        XCTAssertEqual(J.double(obj["a"]), 1)
        XCTAssertEqual(J.double(obj["b"]), 0)
        XCTAssertNil(J.double(obj["c"]))
        XCTAssertEqual(J.double(obj["d"]), 0.5)
    }

    func testAntigravityParse() throws {
        let summary = try JSONSerialization.jsonObject(with: Data(#"""
        {"groups":[{"buckets":[{"bucketId":"3p-weekly","window":"weekly","resetTime":"2026-12-05T07:17:34Z","remainingFraction":1},
        {"bucketId":"3p-5h","window":"5h","remainingFraction":0.25}],"displayName":"Claude and GPT models"}]}
        """#.utf8)) as! [String: Any]
        let models = try JSONSerialization.jsonObject(with: Data(#"""
        {"models":{"gemini-3-flash":{"displayName":"Gemini 3 Flash","quotaInfo":{"remainingFraction":0.69,"resetTime":"2026-12-04T14:10:24Z"}},
        "tab_x":{"quotaInfo":{"remainingFraction":1}},
        "claude-sonnet-4-6":{"displayName":"Claude Sonnet 4.6","quotaInfo":{"remainingFraction":1}}}}
        """#.utf8)) as! [String: Any]
        let snap = AntigravityProvider.parse(models: models, summary: summary)
        XCTAssertEqual(snap.sections.first?.title, "Claude / GPT 模型")
        XCTAssertEqual(snap.sections.first?.windows.map(\.title), ["5 小时", "本周"])
        XCTAssertEqual(snap.sections.first?.windows.first?.usedPercent ?? 0, 75, accuracy: 0.01)
        XCTAssertEqual(snap.sections[1].windows.first?.usedPercent ?? 0, 31, accuracy: 0.01)
        XCTAssertEqual(snap.sections.last?.windows.count, 2)
    }

    func testCodexParse() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"""
        {"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":5,"limit_window_seconds":18000,"reset_at":1795864249},
        "secondary_window":{"used_percent":23,"limit_window_seconds":604800,"reset_after_seconds":506217}},
        "credits":{"has_credits":false,"unlimited":false,"balance":"0"}}
        """#.utf8)) as! [String: Any]
        let snap = CodexProvider.parseUsage(json)
        XCTAssertEqual(snap.plan, "Plus")
        XCTAssertEqual(snap.sessionWindow?.title, "5 小时")
        XCTAssertEqual(snap.weeklyWindow?.usedPercent, 23)
        XCTAssertNotNil(snap.weeklyWindow?.resetsAt)
    }

    func testClaudeParse() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"""
        {"five_hour":{"utilization":2.0,"resets_at":"2026-11-28T11:49:59.993839+00:00"},
         "seven_day":{"utilization":33.0,"resets_at":"2026-12-01T07:59:59.993864+00:00"},
         "seven_day_opus":null,"extra_usage":{"is_enabled":false}}
        """#.utf8)) as! [String: Any]
        let snap = ClaudeProvider.parseUsage(json)
        XCTAssertEqual(snap.primaryWindows.count, 2)
        XCTAssertEqual(snap.weeklyWindow?.usedPercent, 33)
        XCTAssertNotNil(snap.sessionWindow?.resetsAt)
    }
}

final class LineSplitterTests: XCTestCase {
    func collect(_ input: String, chunk: Int, skip: Int64 = 0, filter: ((UnsafeRawBufferPointer) -> Bool)? = nil) -> ([String], CostScanner.LineSplitter) {
        var splitter = CostScanner.LineSplitter(skip: skip, headFilter: filter)
        var lines: [String] = []
        let data = Data(input.utf8)
        var i = 0
        while i < data.count {
            let piece = data.subdata(in: i..<min(i + chunk, data.count))
            splitter.feed(piece) { lines.append(String(decoding: $0, as: UTF8.self)) }
            i += chunk
        }
        return (lines, splitter)
    }

    func testSplitsAcrossChunks() {
        for chunk in [1, 2, 3, 7, 100] {
            let (lines, sp) = collect("ab\ncdef\n\nghi\npartial", chunk: chunk)
            XCTAssertEqual(lines, ["ab", "cdef", "ghi"], "chunk \(chunk)")
            XCTAssertEqual(sp.consumed, 13)
            XCTAssertEqual(sp.total, 20)
        }
    }

    func testSkip() {
        let (lines, sp) = collect("ab\ncdef\nghi\n", chunk: 2, skip: 3)
        XCTAssertEqual(lines, ["cdef", "ghi"])
        XCTAssertEqual(sp.consumed, 9)
    }

    func testHeadFilterDiscardsLongLines() {
        let long = String(repeating: "x", count: 5000)
        let input = "{\"type\":\"token_count\"}\n\(long)\n{\"type\":\"turn_context\"}\n"
        let (lines, sp) = collect(input, chunk: 64, filter: CostScanner.codexHeadFilter)
        XCTAssertEqual(lines, ["{\"type\":\"token_count\"}", "{\"type\":\"turn_context\"}"])
        XCTAssertEqual(sp.consumed, Int64(input.utf8.count))
    }
}

final class SecretTests: XCTestCase {
    func testLargeSecretRoundTrip() throws {
        try skipWithoutKeychain()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ccbar-secret-\(UUID().uuidString)/accounts.json")
        let store = AccountStore(file: file)
        let account = SavedAccount(provider: .codex, identity: "x", email: "x@y.z", plan: nil)
        store.upsert(account)
        let big = Credential(json: ["blob": String(repeating: "abcdef0123", count: 1000)])!
        try store.setSecret(big, for: account)
        let fresh = AccountStore(file: file)
        XCTAssertEqual(fresh.secret(for: account), big)
        fresh.remove(account)
        try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
    }

    func testKeychainLargeValueFallsBackToArgv() throws {
        try skipWithoutKeychain()
        let service = "cc-bar.test.\(UUID().uuidString.prefix(6))"
        let value = String(repeating: "x", count: 5000)
        try Keychain.write(service: service, account: "t", value: value)
        XCTAssertEqual(Keychain.read(service: service, account: "t"), value)
        Keychain.delete(service: service, account: "t")
    }
}
