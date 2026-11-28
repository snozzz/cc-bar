import CCBarCore
import SwiftUI

struct PopoverView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var settings: AppSettings
    /// 作为独立窗口显示（菜单栏图标被挡住时）
    var inWindow = false
    @State private var contentHeight: CGFloat = 300

    var body: some View {
        VStack(spacing: 0) {
            switch state.route {
            case .main:
                header
                if inWindow && state.statusItemHidden { hiddenIconBanner }
                tabs.padding(.horizontal, 14).padding(.bottom, 10)
                Divider().opacity(0.5)
                scrolling { ProviderDetailView(provider: state.selected) }
                footer
            case .settings:
                SubpageHeader(title: "设置")
                Divider().opacity(0.5)
                scrolling { SettingsView() }
            case .addAccount(let p):
                SubpageHeader(title: state.reloginAccount != nil ? "重新登录 \(p.displayName) 账号" : "添加 \(p.displayName) 账号") {
                    state.cancelLoginWatch()
                }
                Divider().opacity(0.5)
                scrolling { AddAccountView(provider: p) }
            case .manageAccounts(let p):
                SubpageHeader(title: "管理 \(p.displayName) 账号")
                Divider().opacity(0.5)
                scrolling { ManageAccountsView(provider: p) }
            }
        }
        .frame(width: Theme.width)
        .overlay(alignment: .bottom) { toast }
        .animation(.easeInOut(duration: 0.18), value: state.route)
    }

    /// 内容自适应高度，超过上限时滚动
    private func scrolling<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            content()
                .padding(14)
                .background(GeometryReader { g in
                    Color.clear.preference(key: HeightKey.self, value: g.size.height)
                })
        }
        .frame(height: min(max(contentHeight, 120), maxScrollHeight))
        .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
    }

    /// 面板可滚动区域的最大高度：随屏幕高度自适应
    private var maxScrollHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 900
        return max(360, min(screen - 160, 760))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(state.selected.accent)
            Text("cc-bar").font(.system(size: 14, weight: .bold, design: .rounded))
            Spacer()
            IconButton(symbol: "arrow.clockwise", help: "立即刷新", spinning: state.anyRefreshing) {
                Task { await state.refreshAll(force: true) }
            }
            IconButton(symbol: "gearshape", help: "设置") { state.route = .settings }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var hiddenIconBanner: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "menubar.rectangle").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("菜单栏放不下 cc-bar 的图标").font(.system(size: 11.5, weight: .semibold))
                    Text("菜单栏图标太多时，系统会把多出来的藏到刘海后面。可以改用更窄的图标，或按住 ⌘ 把不常用的图标拖出菜单栏。之后再次打开 cc-bar（启动台 / 访达）也会显示这个窗口。")
                        .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 8) {
                if settings.menuBarStyle != .bars || settings.menuBarMode == .all {
                    Button("改用紧凑图标") { state.useCompactIcon() }
                        .buttonStyle(PillButtonStyle(color: .orange, filled: true))
                }
                Button(settings.hiddenIconHintDismissed ? "启动时不再弹出 ✓" : "启动时不再弹出") {
                    settings.hiddenIconHintDismissed.toggle()
                }
                .buttonStyle(PillButtonStyle(color: .secondary))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.1)))
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private var tabs: some View {
        HStack(spacing: 5) {
            ForEach(settings.enabledProviders) { p in
                TabPill(provider: p, selected: state.selected == p, used: state.states[p]?.active?.snapshot?.maxUsedPercent) {
                    state.selected = p
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let last = state.lastRefresh {
                TimelineView(.periodic(from: .now, by: 30)) { ctx in
                    Text("更新于 \(Format.relative(last, now: ctx.date))")
                }
            } else {
                Text("正在加载…")
            }
            Spacer()
            Button("退出") { NSApp.terminate(nil) }
                .buttonStyle(.plain)
                .keyboardShortcut("q")
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.03))
    }

    @ViewBuilder
    private var toast: some View {
        if let text = state.toast {
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
                .padding(.bottom, 40)
                .padding(.horizontal, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .onTapGesture { state.toast = nil }
        }
    }
}

private struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct TabPill: View {
    let provider: ProviderID
    let selected: Bool
    let used: Double?
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: provider.symbol)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(provider.accent)
                Text(provider.shortName)
                    .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                if let used {
                    Text(Format.percent(used))
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Theme.severity(used, accent: .secondary))
                }
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(selected ? provider.accent.opacity(0.16) : Color.primary.opacity(hover ? 0.06 : 0.03))
            )
            .overlay(Capsule().strokeBorder(selected ? provider.accent.opacity(0.35) : .clear, lineWidth: 0.8))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct SubpageHeader: View {
    @EnvironmentObject var state: AppState
    let title: String
    var onBack: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            IconButton(symbol: "chevron.left", help: "返回") {
                onBack?()
                state.route = .main
            }
            Text(title).font(.system(size: 13, weight: .semibold))
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }
}
