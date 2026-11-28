import AppKit
import CCBarCore
import Combine
import SwiftUI

/// 菜单栏图标 + 弹出面板
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private let state: AppState
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    /// 菜单栏图标看不到时使用的独立窗口
    private var window: NSWindow?
    private var cancellables: Set<AnyCancellable> = []
    private var eventMonitor: Any?

    init(state: AppState) {
        self.state = state
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        let hosting = NSHostingController(rootView: PopoverView().environmentObject(state).environmentObject(state.settings))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
            button.toolTip = "cc-bar"
        }

        state.objectWillChange
            .merge(with: state.settings.objectWillChange)
            .debounce(for: .milliseconds(150), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.updateButton() }
            .store(in: &cancellables)
        updateButton()
    }

    @objc private func handleClick(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
        } else {
            togglePopover()
        }
    }

    func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem.button {
            window?.close()
            state.route = .main
            state.refreshIfStale()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        state.route = .main
    }

    // MARK: - 图标被挡住时

    /// 菜单栏图标此刻是否真的显示在屏幕上。
    /// 菜单栏放不下时（刘海屏 + 图标太多，或前台 App 菜单很长），系统会把多出来的图标直接隐藏。
    var isIconVisible: Bool {
        guard let window = statusItem.button?.window, window.windowNumber > 0 else { return false }
        if let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber)) as? [[String: Any]],
           let onscreen = info.first?[kCGWindowIsOnscreen as String] as? Bool {
            return onscreen && window.occlusionState.contains(.visible)
        }
        return window.occlusionState.contains(.visible)
    }

    /// 打开面板：图标可见时从图标弹出，否则显示独立窗口
    func showPanel() {
        let visible = isIconVisible
        state.statusItemHidden = !visible
        if visible {
            if !popover.isShown { togglePopover() }
        } else {
            showWindow()
        }
    }

    /// 启动时检查图标是否被挡住，被挡住就直接弹出窗口，避免「打开了却什么都看不到」
    func checkVisibilityAfterLaunch() {
        guard !isIconVisible else { state.statusItemHidden = false; return }
        state.statusItemHidden = true
        if !state.settings.hiddenIconHintDismissed { showWindow() }
    }

    /// 改用更窄的图标后再检查一次：能显示了就切回菜单栏弹出
    func retryIconAfterCompacting() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            if self.isIconVisible {
                self.state.statusItemHidden = false
                self.window?.close()
                self.togglePopover()
                self.state.showToast("图标已显示在菜单栏")
            } else {
                self.state.showToast("仍然放不下：按住 ⌘ 把不常用的菜单栏图标拖走，或退出部分菜单栏 App")
            }
        }
    }

    private func showWindow() {
        if popover.isShown { popover.performClose(nil) }
        state.route = .main
        state.refreshIfStale()
        let window = self.window ?? makeWindow()
        self.window = window
        let wasVisible = window.isVisible
        if !wasVisible, let fit = window.contentViewController?.view.fittingSize, fit.width > 0 {
            window.setContentSize(fit)
            placeTopRight(window)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // SwiftUI 首次布局后尺寸可能还会变，下一轮再校正一次位置
        if !wasVisible { DispatchQueue.main.async { [weak self, weak window] in if let window { self?.placeTopRight(window) } } }
    }

    /// 放到屏幕右上角、菜单栏下方（图标原本该在的位置附近）
    private func placeTopRight(_ window: NSWindow) {
        guard let screen = NSScreen.main else { return }
        let size = window.frame.size
        let area = screen.visibleFrame
        window.setFrameOrigin(NSPoint(x: area.maxX - size.width - 12, y: area.maxY - size.height - 8))
    }

    private func makeWindow() -> NSWindow {
        let hosting = NSHostingController(rootView: PopoverView(inWindow: true)
            .environmentObject(state).environmentObject(state.settings))
        hosting.sizingOptions = .preferredContentSize
        // 注意：不要用 fullSizeContentView——标题栏安全区会随窗口尺寸变化，和 SwiftUI 自适应尺寸互相触发，导致布局死循环崩溃
        let window = NSWindow(contentViewController: hosting)
        window.styleMask = [.titled, .closable]
        window.title = "cc-bar"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.delegate = self
        return window
    }

    func windowWillClose(_ notification: Notification) {
        state.route = .main
    }

    private func showMenu() {
        let menu = NSMenu()
        let refresh = NSMenuItem(title: "立即刷新", action: #selector(refreshNow), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)
        let settings = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 cc-bar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func refreshNow() { Task { await state.refreshAll(force: true) } }

    @objc private func openSettings() {
        togglePopover()
        state.route = .settings
    }

    // MARK: - 图标

    private func updateButton() {
        guard let button = statusItem.button else { return }
        let entries = state.menuBarEntries()
        let style = state.settings.menuBarStyle

        if entries.isEmpty {
            let img = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: "cc-bar")
            img?.isTemplate = true
            button.image = img
            button.attributedTitle = NSAttributedString()
            return
        }

        button.image = style == .percent ? nil : Self.renderBars(entries)
        if style == .bars {
            button.attributedTitle = NSAttributedString()
        } else {
            let text: String
            if entries.count == 1 {
                let e = entries[0]
                text = Format.percent(max(e.session ?? 0, e.weekly ?? 0))
            } else {
                text = entries.map { Format.percent(max($0.session ?? 0, $0.weekly ?? 0)) }.joined(separator: " ")
            }
            let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            button.attributedTitle = NSAttributedString(string: (style == .percent ? "" : " ") + text,
                                                        attributes: [.font: font, .baselineOffset: 0.5])
        }
        button.toolTip = entries.map { e in
            "\(e.provider.shortName)：5 小时 \(e.session.map(Format.percent) ?? "-") · 本周 \(e.weekly.map(Format.percent) ?? "-")"
        }.joined(separator: "\n")
    }

    /// 绘制模板图标：每个 AI 两条横条（上：5 小时，下：本周），填充表示已用比例
    static func renderBars(_ entries: [AppState.BarEntry]) -> NSImage {
        let groupWidth: CGFloat = entries.count > 1 ? 10 : 17
        let gap: CGFloat = 3
        let width = CGFloat(entries.count) * groupWidth + CGFloat(entries.count - 1) * gap
        let size = NSSize(width: width, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            for (i, e) in entries.enumerated() {
                let x = CGFloat(i) * (groupWidth + gap)
                drawBar(x: x, y: 10, width: groupWidth, height: 4.5, fraction: e.session)
                drawBar(x: x, y: 3.5, width: groupWidth, height: 4.5, fraction: e.weekly)
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func drawBar(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, fraction: Double?) {
        let radius = height / 2
        let track = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: height), xRadius: radius, yRadius: radius)
        NSColor.black.withAlphaComponent(0.28).setFill()
        track.fill()
        guard let fraction, fraction > 0 else { return }
        let w = max(height, width * CGFloat(min(fraction, 100) / 100))
        let fill = NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: height), xRadius: radius, yRadius: radius)
        NSColor.black.setFill()
        fill.fill()
    }
}
