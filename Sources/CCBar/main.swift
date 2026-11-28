import AppKit
import CCBarCore

// 调试入口：`CCBar --probe` 在终端打印所有 Provider 的额度（不启动 UI）
if CommandLine.arguments.contains("--probe") {
    let sem = DispatchSemaphore(value: 0)
    Task {
        let providers: [UsageProvider] = [ClaudeProvider(), CodexProvider(), AntigravityProvider()]
        for p in providers {
            print("== \(p.id.displayName)")
            guard let live = p.readLive() else { print("  未登录"); continue }
            do {
                let ident = try await p.identify(live)
                print("  账号: \(ident.email ?? "?")  plan: \(ident.plan ?? "?")")
                let (snap, refreshed) = try await p.fetchUsage(live, isLive: true)
                for s in snap.sections {
                    print("  [\(s.title ?? "-")]\(s.collapsed ? " (折叠)" : "")")
                    for w in s.windows {
                        let reset = w.resetsAt.map { Format.countdown(to: $0) + " · " + Format.clock($0) } ?? "-"
                        print("    \(w.title): \(Format.percent(w.usedPercent)) 已用  \(reset)")
                    }
                }
                if !snap.notes.isEmpty { print("  notes: \(snap.notes)") }
                print("  plan: \(snap.plan ?? "?")  refreshed: \(refreshed != nil)")
            } catch {
                print("  错误: \(error.localizedDescription)")
            }
        }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

// 调试入口：`CCBar --cost` 打印本地日志统计出的成本
if CommandLine.arguments.contains("--cost") {
    let sem = DispatchSemaphore(value: 0)
    Task {
        await PricingStore.shared.refreshIfNeeded()
        for p in [ProviderID.claude, .codex] {
            let start = Date()
            guard let s = await CostScanner.shared.summary(for: p) else { continue }
            print("== \(p.displayName)  (\(s.scannedFiles) 个文件, \(String(format: "%.2f", Date().timeIntervalSince(start)))s)")
            for (name, period) in [("今天", s.today), ("7天", s.last7), ("30天", s.last30), ("累计", s.allTime)] {
                print("  \(name): \(Format.usd(period.cost))  \(Format.tokens(period.tokens.total)) tokens  (未定价 \(Format.tokens(period.unpricedTokens)))")
            }
            print("  模型: " + s.topModels.prefix(4).map { "\($0.model) \(Format.usd($0.cost))" }.joined(separator: ", "))
            print("  近7天: " + s.daily.suffix(7).map { "\($0.day.suffix(5)) \(Format.usd($0.cost))" }.joined(separator: " | "))
            for n in s.notes { print("  注: \(n)") }
        }
        sem.signal()
    }
    sem.wait()
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
