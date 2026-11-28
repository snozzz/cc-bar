import Foundation

public struct TokenCounts: Codable, Hashable, Sendable {
    public var input = 0
    public var output = 0
    public var cacheRead = 0
    public var cacheWrite = 0
    public var cacheWrite1h = 0

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, cacheWrite1h: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.cacheWrite1h = cacheWrite1h
    }

    public var total: Int { input + output + cacheRead + cacheWrite + cacheWrite1h }
    public var isZero: Bool { total == 0 }

    public static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: a.input + b.input, output: a.output + b.output, cacheRead: a.cacheRead + b.cacheRead,
                    cacheWrite: a.cacheWrite + b.cacheWrite, cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h)
    }

    public static func += (a: inout TokenCounts, b: TokenCounts) { a = a + b }

    // 紧凑编码，缩小缓存文件体积
    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        input = try c.decode(Int.self)
        output = try c.decode(Int.self)
        cacheRead = try c.decode(Int.self)
        cacheWrite = try c.decode(Int.self)
        cacheWrite1h = try c.decode(Int.self)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(input)
        try c.encode(output)
        try c.encode(cacheRead)
        try c.encode(cacheWrite)
        try c.encode(cacheWrite1h)
    }
}

/// 日期(yyyy-MM-dd) → 模型 → token
public typealias DayBuckets = [String: [String: TokenCounts]]

public struct CostPeriod: Hashable, Sendable {
    public var cost: Double = 0
    public var tokens = TokenCounts()
    /// 无法定价的 token 数（模型不在价格表中）
    public var unpricedTokens = 0

    public init() {}
}

public struct DailyCost: Identifiable, Hashable, Sendable {
    public var id: String { day }
    public var day: String
    public var date: Date
    public var cost: Double
    public var tokens: Int
}

public struct ModelCost: Identifiable, Hashable, Sendable {
    public var id: String { model }
    public var model: String
    public var cost: Double
    public var tokens: Int
}

public struct CostSummary: Hashable, Sendable {
    public var today = CostPeriod()
    public var last7 = CostPeriod()
    public var last30 = CostPeriod()
    public var allTime = CostPeriod()
    /// 最近 30 天（含今天），按日期升序
    public var daily: [DailyCost] = []
    /// 最近 30 天各模型花费，降序
    public var topModels: [ModelCost] = []
    public var firstDay: Date?
    public var scannedFiles = 0
    public var notes: [String] = []
    public var scannedAt = Date()

    public init() {}

    public static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    public static func build(from buckets: DayBuckets, pricing: PricingStore = .shared, now: Date = Date()) -> CostSummary {
        var s = CostSummary()
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let fmt = dayFormatter
        let todayKey = fmt.string(from: today)
        let key7 = fmt.string(from: cal.date(byAdding: .day, value: -6, to: today)!)
        let key30 = fmt.string(from: cal.date(byAdding: .day, value: -29, to: today)!)

        var perDay: [String: (Double, Int)] = [:]
        var perModel: [String: (Double, Int)] = [:]
        for (day, models) in buckets {
            for (model, tokens) in models {
                let price = pricing.price(for: model)
                let cost = price?.cost(tokens) ?? 0
                func add(_ p: inout CostPeriod) {
                    p.cost += cost
                    p.tokens += tokens
                    if price == nil { p.unpricedTokens += tokens.total }
                }
                add(&s.allTime)
                if day >= key30 && day <= todayKey {
                    add(&s.last30)
                    perDay[day, default: (0, 0)].0 += cost
                    perDay[day, default: (0, 0)].1 += tokens.total
                    perModel[model, default: (0, 0)].0 += cost
                    perModel[model, default: (0, 0)].1 += tokens.total
                }
                if day >= key7 && day <= todayKey { add(&s.last7) }
                if day == todayKey { add(&s.today) }
            }
        }
        s.daily = (0..<30).reversed().compactMap { offset in
            guard let date = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let key = fmt.string(from: date)
            let v = perDay[key] ?? (0, 0)
            return DailyCost(day: key, date: date, cost: v.0, tokens: v.1)
        }
        s.topModels = perModel.map { ModelCost(model: $0.key, cost: $0.value.0, tokens: $0.value.1) }
            .sorted { $0.cost == $1.cost ? $0.tokens > $1.tokens : $0.cost > $1.cost }
        s.firstDay = buckets.keys.min().flatMap { fmt.date(from: $0) }
        return s
    }
}
