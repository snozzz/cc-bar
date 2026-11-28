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

        controller = StatusItemController(state: state)
        state.start()
        if settings.notificationsEnabled { state.notifier.requestAuthorization() }

        // 调试：CCBAR_OPEN=main|settings|codex|antigravity 启动后自动打开面板
        if let route = ProcessInfo.processInfo.environment["CCBAR_OPEN"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                self?.controller?.togglePopover()
                switch route {
                case "settings": state.route = .settings
                case "codex": state.selected = .codex
                case "antigravity": state.selected = .antigravity
                default: break
                }
            }
        }
    }
}
