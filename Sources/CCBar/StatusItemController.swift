import AppKit
import CCBarCore
import Combine
import SwiftUI

/// 菜单栏图标 + 弹出面板
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private let state: AppState
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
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
