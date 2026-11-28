import AppKit
import CCBarCore
import SwiftUI

/// 调试用：`CCBAR_SNAPSHOT=<目录>` 启动后把各页面离屏渲染为 PNG（浅色 + 深色），然后退出。
/// 用于生成 README 截图和检查布局，不需要屏幕录制权限。
@MainActor
enum Snapshotter {
    static func run(state: AppState, settings: AppSettings, dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Task {
            if ProcessInfo.processInfo.environment["CCBAR_DEMO"] == "1" {
                DemoData.apply(to: state)
            } else {
                await state.refreshAll(force: true)
                // 等待成本统计完成
                for _ in 0..<120 where state.states.values.contains(where: { $0.costLoading }) {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            }
            let shots: [(String, ProviderID, Route)] = [
                ("claude", .claude, .main),
                ("codex", .codex, .main),
                ("antigravity", .antigravity, .main),
                ("settings", .claude, .settings),
                ("add-claude", .claude, .addAccount(.claude)),
                ("add-antigravity", .antigravity, .addAccount(.antigravity)),
                ("manage", .claude, .manageAccounts(.claude)),
            ]
            for (name, provider, route) in shots {
                for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    state.selected = provider
                    state.route = route
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    await render(state: state, settings: settings, appearance: appearance,
                                 to: dir.appendingPathComponent("\(name)-\(suffix).png"))
                }
            }
            // 额外的状态：图标被挡住时的窗口、登录已失效
            state.selected = .claude
            state.route = .main
            state.statusItemHidden = true
            try? await Task.sleep(nanoseconds: 300_000_000)
            await render(state: state, settings: settings, appearance: .aqua, inWindow: true,
                         to: dir.appendingPathComponent("window-hidden-light.png"))
            state.statusItemHidden = false
            if var accounts = state.states[.claude]?.accounts, let i = accounts.firstIndex(where: { !$0.isActive }) {
                let original = accounts
                accounts[i].needsRelogin = true
                if let j = accounts.firstIndex(where: \.isActive) { accounts[j].needsRelogin = true }
                state.states[.claude]?.accounts = accounts
                try? await Task.sleep(nanoseconds: 300_000_000)
                await render(state: state, settings: settings, appearance: .aqua,
                             to: dir.appendingPathComponent("relogin-light.png"))
                state.reloginAccount = accounts[i].account
                state.route = .addAccount(.claude)
                try? await Task.sleep(nanoseconds: 300_000_000)
                await render(state: state, settings: settings, appearance: .darkAqua,
                             to: dir.appendingPathComponent("relogin-add-dark.png"))
                state.reloginAccount = nil
                state.route = .main
                state.states[.claude]?.accounts = original
            }
            // 菜单栏图标
            if let tiff = StatusItemController.renderBars(state.menuBarEntries()).tiffRepresentation {
                try? tiff.write(to: dir.appendingPathComponent("menubar-icon.tiff"))
            }
            print("snapshots written to \(dir.path)")
            NSApp.terminate(nil)
        }
    }

    private static func render(state: AppState, settings: AppSettings, appearance: NSAppearance.Name,
                               inWindow: Bool = false, to url: URL) async {
        let root = PopoverView(inWindow: inWindow)
            .environmentObject(state)
            .environmentObject(settings)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: appearance)
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: Theme.width, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.appearance = NSAppearance(named: appearance)
        window.orderFrontRegardless()
        // 让 SwiftUI 完成布局与高度测量
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            window.setContentSize(size)
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let scale: CGFloat = 2
        let bounds = host.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale),
                                         pixelsHigh: Int(bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = bounds.size
        host.cacheDisplay(in: bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
        window.orderOut(nil)
    }
}
