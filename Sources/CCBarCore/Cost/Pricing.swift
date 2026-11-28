import Foundation

/// 每 token 美元价格
public struct ModelPrice: Codable, Hashable, Sendable {
    public var input: Double
    public var output: Double
    public var cacheRead: Double
    public var cacheWrite: Double
    /// 1 小时缓存写入（Claude），缺省按输入价 2 倍
    public var cacheWrite1h: Double

    public init(input: Double, output: Double, cacheRead: Double, cacheWrite: Double, cacheWrite1h: Double) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead > 0 ? cacheRead : input * 0.1
        self.cacheWrite = cacheWrite > 0 ? cacheWrite : input
        self.cacheWrite1h = cacheWrite1h > 0 ? cacheWrite1h : input * 2
    }

    public func cost(_ t: TokenCounts) -> Double {
        Double(t.input) * input + Double(t.output) * output + Double(t.cacheRead) * cacheRead
            + Double(t.cacheWrite) * cacheWrite + Double(t.cacheWrite1h) * cacheWrite1h
    }
}

/// 价格表：内置兜底 + 每日从 LiteLLM 更新
public final class PricingStore: @unchecked Sendable {
    public static let shared = PricingStore()

    static let remoteURL = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    private var cacheFile: URL { Paths.caches.appendingPathComponent("pricing.json") }
    private let lock = NSLock()
    private var table: [String: ModelPrice]
    private var resolved: [String: ModelPrice?] = [:]
    public private(set) var updatedAt: Date?

    init() {
        var t: [String: ModelPrice] = [:]
        for (k, v) in BuiltinPricing.perMillion {
            t[k] = ModelPrice(input: v.0 / 1e6, output: v.1 / 1e6, cacheRead: v.2 / 1e6, cacheWrite: v.3 / 1e6, cacheWrite1h: v.4 / 1e6)
        }
        table = t
        if let data = try? Data(contentsOf: cacheFile),
           let cached = try? JSONDecoder().decode(Cached.self, from: data) {
            table.merge(cached.models) { _, new in new }
            updatedAt = cached.fetchedAt
        }
    }

    private struct Cached: Codable {
        var fetchedAt: Date
        var models: [String: ModelPrice]
    }

    /// 超过 24 小时则从 LiteLLM 拉取最新价格
    public func refreshIfNeeded() async {
        if let updatedAt, Date().timeIntervalSince(updatedAt) < 86400 { return }
        guard let data = try? await HTTP.request(Self.remoteURL, headers: ["Accept": "*/*"]),
              let json = data.jsonObject() else { return }
        var models: [String: ModelPrice] = [:]
        for (key, value) in json {
            guard !key.contains("/"), let v = J.dict(value),
                  let input = J.double(v["input_cost_per_token"]), let output = J.double(v["output_cost_per_token"]) else { continue }
            let k = key.lowercased()
            guard k.hasPrefix("claude") || k.hasPrefix("gpt") || k.hasPrefix("o1") || k.hasPrefix("o3")
                    || k.hasPrefix("o4") || k.hasPrefix("codex") || k.hasPrefix("gemini") else { continue }
            models[k] = ModelPrice(input: input, output: output,
                                   cacheRead: J.double(v["cache_read_input_token_cost"]) ?? 0,
                                   cacheWrite: J.double(v["cache_creation_input_token_cost"]) ?? 0,
                                   cacheWrite1h: J.double(v["cache_creation_input_token_cost_above_1hr"]) ?? 0)
        }
        guard models.count > 20 else { return }
        let cached = Cached(fetchedAt: Date(), models: models)
        if let data = try? JSONEncoder().encode(cached) { try? Paths.atomicWrite(data, to: cacheFile) }
        lock.withLock {
            table.merge(models) { _, new in new }
            resolved.removeAll()
            updatedAt = cached.fetchedAt
        }
    }

    /// 按模型名查价：精确 → 去除日期/上下文后缀 → 最长前缀
    public func price(for model: String) -> ModelPrice? {
        lock.lock(); defer { lock.unlock() }
        if let hit = resolved[model] { return hit }
        let result = lookup(model)
        resolved[model] = result
        return result
    }

    private func lookup(_ model: String) -> ModelPrice? {
        var name = model.lowercased()
        if let slash = name.lastIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
        name = name.replacingOccurrences(of: "[1m]", with: "")
        if let p = table[name] { return p }
        let stripped = name.replacingOccurrences(of: #"-(\d{8}|\d{4}-\d{2}-\d{2})$"#, with: "", options: .regularExpression)
        if let p = table[stripped] { return p }
        // 例如 gpt-6.2-sol-high → gpt-6.2-sol
        var best: (String, ModelPrice)?
        for (k, p) in table where stripped.hasPrefix(k) && k.count >= 5 {
            if best == nil || k.count > best!.0.count { best = (k, p) }
        }
        return best?.1
    }
}
