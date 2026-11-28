import CCBarCore
import Foundation

/// 演示数据（用于生成 README 截图，避免泄露真实账号与用量）。`CCBAR_DEMO=1` 时启用。
@MainActor
enum DemoData {
    static func apply(to state: AppState) {
        let now = Date()
        func w(_ id: String, _ title: String, _ used: Double, hours: Double, window: TimeInterval?) -> RateWindow {
            RateWindow(id: id, title: title, usedPercent: used, resetsAt: now.addingTimeInterval(hours * 3600), windowSeconds: window)
        }
        func account(_ p: ProviderID, _ email: String, _ plan: String, label: String? = nil) -> SavedAccount {
            SavedAccount(provider: p, identity: email, email: email, label: label, plan: plan,
                         addedAt: now.addingTimeInterval(-86400 * 20))
        }
        func usage(_ a: SavedAccount, active: Bool, workspace: Workspace? = nil, _ sections: [UsageSection],
                   notes: [String] = []) -> AccountUsage {
            AccountUsage(account: a, workspace: workspace, isActive: active,
                         snapshot: UsageSnapshot(sections: sections, plan: workspace?.plan ?? a.plan, email: a.email, notes: notes),
                         updatedAt: now)
        }

        state.states[.claude] = ProviderState(accounts: [
            usage(account(.claude, "me@example.com", "Max 5x"), active: true, [UsageSection(id: "c", windows: [
                w("5h", "5 小时", 42, hours: 2.3, window: 5 * 3600),
                w("7d", "本周", 63, hours: 50, window: 7 * 86400),
                w("opus", "Opus · 本周", 28, hours: 50, window: 7 * 86400),
            ])]),
            usage(account(.claude, "work@example.com", "Pro", label: "公司账号"), active: false, [UsageSection(id: "c", windows: [
                w("5h", "5 小时", 8, hours: 4, window: 5 * 3600), w("7d", "本周", 21, hours: 120, window: 7 * 86400),
            ])]),
            usage(account(.claude, "side@example.com", "Pro"), active: false, [UsageSection(id: "c", windows: [
                w("5h", "5 小时", 91, hours: 0.6, window: 5 * 3600), w("7d", "本周", 77, hours: 30, window: 7 * 86400),
            ])]),
        ], loaded: true, lastRefresh: now, cost: cost(seed: 3, scale: 38, models: [
            ("claude-opus-5-5", 0.72), ("claude-sonnet-5-5", 0.2), ("claude-haiku-5-5", 0.08),
        ]))

        let codexMe = account(.codex, "me@example.com", "Plus")
        state.states[.codex] = ProviderState(accounts: [
            usage(codexMe, active: true, workspace: Workspace(id: "p", name: nil, plan: "Plus", personal: true, switchable: true),
                  [UsageSection(id: "x", windows: [
                      w("p", "5 小时", 17, hours: 3.1, window: 5 * 3600), w("s", "本周", 36, hours: 90, window: 7 * 86400),
                  ])], notes: ["Credits 余额：120.00"]),
            usage(codexMe, active: false, workspace: Workspace(id: "b", name: "Acme 工作区", plan: "Business", personal: false, switchable: true),
                  [UsageSection(id: "x", windows: [
                      w("p", "5 小时", 0, hours: 5, window: 5 * 3600), w("s", "本周", 12, hours: 140, window: 7 * 86400),
                  ])]),
            usage(account(.codex, "side@example.com", "Plus"), active: false, [UsageSection(id: "x", windows: [
                w("p", "5 小时", 64, hours: 1.5, window: 5 * 3600), w("s", "本周", 48, hours: 60, window: 7 * 86400),
            ])]),
        ], loaded: true, lastRefresh: now, cost: cost(seed: 7, scale: 9, models: [
            ("gpt-6.2-sol", 0.8), ("gpt-6.1-terra", 0.2),
        ]))

        state.states[.antigravity] = ProviderState(accounts: [
            usage(account(.antigravity, "me@example.com", "AI Pro"), active: true, [
                UsageSection(id: "g", title: "Claude / GPT 模型", windows: [
                    w("5h", "5 小时", 35, hours: 1.5, window: 5 * 3600), w("wk", "本周", 54, hours: 100, window: 7 * 86400),
                ]),
                UsageSection(id: "gem", title: "Gemini 模型", windows: [w("gem", "共享额度", 12, hours: 4, window: nil)]),
            ]),
        ], loaded: true, lastRefresh: now)
    }

    private static func cost(seed: UInt64, scale: Double, models: [(String, Double)]) -> CostSummary {
        var rng = seed
        func rand() -> Double {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            return Double(rng >> 33) / Double(1 << 31)
        }
        var buckets: DayBuckets = [:]
        let cal = Calendar.current
        for offset in 0..<60 {
            let date = cal.date(byAdding: .day, value: -offset, to: Date())!
            let weekday = cal.component(.weekday, from: date)
            let factor = (weekday == 1 || weekday == 7) ? 0.25 : 1.0
            let dayCost = scale * factor * (0.3 + rand() * 1.4)
            let key = CostSummary.dayFormatter.string(from: date)
            for (model, share) in models {
                let tokens = Int(dayCost * share * 900_000)
                buckets[key, default: [:]][model] = TokenCounts(input: tokens / 200, output: tokens / 60,
                                                               cacheRead: tokens * 8 / 10, cacheWrite: tokens / 10)
            }
        }
        return CostSummary.build(from: buckets)
    }
}
