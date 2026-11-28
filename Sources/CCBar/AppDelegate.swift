import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var state: AppState?
    private var controller: StatusItemController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let settings = AppSettings()
        let state = AppState(settings: settings)
        self.state = state

        // 调试：离屏渲染截图后退出（不启动定时刷新，避免覆盖演示数据）
        if let dir = ProcessInfo.processInfo.environment["CCBAR_SNAPSHOT"] {
            Snapshotter.run(state: state, settings: settings, dir: URL(fileURLWithPath: dir))
            return
        }

        let controller = StatusItemController(state: state)
        self.controller = controller
        state.start()
        if settings.notificationsEnabled { state.notifier.requestAuthorization() }
        state.onCompactIcon = { [weak controller] in controller?.retryIconAfterCompacting() }

        // 菜单栏图标被刘海 / 其它图标挤掉时，直接弹出窗口
        if ProcessInfo.processInfo.environment["CCBAR_OPEN"] == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak controller] in
                controller?.checkVisibilityAfterLaunch()
            }
        }

        // 调试：CCBAR_OPEN=main|settings|codex|antigravity 启动后自动打开面板
        if let route = ProcessInfo.processInfo.environment["CCBAR_OPEN"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                if route == "window" { self?.controller?.showPanel() } else { self?.controller?.togglePopover() }
                switch route {
                case "settings": state.route = .settings
                case "codex": state.selected = .codex
                case "antigravity": state.selected = .antigravity
                default: break
                }
            }
        }
    }

    /// 在访达 / 启动台 / Spotlight 中再次打开 cc-bar 时显示面板
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        controller?.showPanel()
        return false
    }
}
