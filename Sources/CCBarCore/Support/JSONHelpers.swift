import Foundation

/// 宽松的 JSON 取值工具（服务端字段经常变化，避免 Codable 因字段缺失整体失败）。
public enum J {
    public static func dict(_ v: Any?) -> [String: Any]? { v as? [String: Any] }
    public static func array(_ v: Any?) -> [Any]? { v as? [Any] }

    public static func string(_ v: Any?) -> String? {
        if let s = v as? String { return s.isEmpty ? nil : s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    /// NSNumber 是否为 JSON 布尔值（注意 Swift 中 `NSNumber(1) is Bool` 为 true，不能用 `is Bool` 判断）
    static func isBool(_ v: Any?) -> Bool {
        guard let n = v as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    public static func double(_ v: Any?) -> Double? {
        if let n = v as? NSNumber, !isBool(n) { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    public static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String { return Int(s) }
        return nil
    }

    public static func bool(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return nil
    }

    /// 解析 ISO8601（带或不带小数秒、任意精度小数秒）或 Unix 秒/毫秒时间戳。
    public static func date(_ v: Any?) -> Date? {
        if !(v is String), let n = double(v) {
            return Date(timeIntervalSince1970: n > 10_000_000_000 ? n / 1000 : n)
        }
        guard let s = v as? String, !s.isEmpty else { return nil }
        return parseISO(s)
    }

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let lock = NSLock()

    public static func parseISO(_ s: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        if let d = isoFrac.date(from: s) ?? isoPlain.date(from: s) { return d }
        // 处理 6 位及以上小数秒（如 2026-11-28T11:49:59.993839+00:00）
        if let dot = s.firstIndex(of: ".") {
            var end = s.index(after: dot)
            while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
            let digits = s[s.index(after: dot)..<end]
            let trimmed = s[..<dot] + "." + digits.prefix(3).padding(toLength: 3, withPad: "0", startingAt: 0) + s[end...]
            return isoFrac.date(from: String(trimmed))
        }
        return nil
    }
}

/// JWT 负载解码（不校验签名，仅用于读取 email / plan 等声明）。
public enum JWT {
    public static func payload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    public static func expiry(_ token: String) -> Date? {
        guard let exp = J.double(payload(token)?["exp"]) else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}

extension Dictionary where Key == String, Value == Any {
    /// 序列化为 JSON Data（键排序，便于比较）
    func jsonData() -> Data? {
        try? JSONSerialization.data(withJSONObject: self, options: [.sortedKeys])
    }
}

extension Data {
    func jsonObject() -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: self)) as? [String: Any]
    }
}
