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

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
