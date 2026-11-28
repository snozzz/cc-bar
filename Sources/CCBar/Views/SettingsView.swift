import CCBarCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var settings: AppSettings
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle(text: "显示的 AI")
                    ForEach(ProviderID.allCases) { p in
                        Toggle(isOn: Binding(get: { settings.isEnabled(p) }, set: { settings.setEnabled(p, $0) })) {
                            HStack(spacing: 6) {
                                Image(systemName: p.symbol).foregroundStyle(p.accent).frame(width: 16)
                                Text(p.displayName)
                                Spacer()
                                Text("\(state.states[p]?.accounts.count ?? 0) 个账号")
                                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                    }
                }
            }

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle(text: "菜单栏")
                    row("显示") {
                        Picker("", selection: $settings.menuBarMode) {
                            ForEach(MenuBarMode.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    row("样式") {
                        Picker("", selection: $settings.menuBarStyle) {
                            ForEach(MenuBarStyle.allCases) { Text($0.title).tag($0) }
                        }
                    }
                    Text("图标上条为 5 小时额度，下条为本周额度，填充越多用得越多。")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }

            Card {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle(text: "通用")
                    row("刷新间隔") {
                        Picker("", selection: $settings.refreshMinutes) {
                            ForEach(AppSettings.refreshOptions, id: \.self) { Text("\($0) 分钟").tag($0) }
                        }
                    }
                    toggle("额度提醒（80% / 95% / 重置）", $settings.notificationsEnabled)
                    toggle("显示成本估算", $settings.showCost)
                    toggle("开机自动启动", Binding(get: { settings.launchAtLogin }, set: { on in
                        if let err = settings.setLaunchAtLogin(on) { state.showToast(err) }
                    }))
                }
            }

            Card {
                VStack(alignment: .leading, spacing: 8) {
                    SectionTitle(text: "数据")
                    HStack {
                        Text("价格表").font(.system(size: 12))
                        Spacer()
                        Text(PricingStore.shared.updatedAt.map { "LiteLLM · \(Format.relative($0))" } ?? "内置")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("成本缓存").font(.system(size: 12))
                        Spacer()
                        if confirmReset {
                            Button("确认重新统计") {
                                CostScanner.shared.reset()
                                state.scanCosts(force: true)
                                confirmReset = false
                                state.showToast("正在重新统计本地日志…")
                            }
                            .buttonStyle(PillButtonStyle(color: .orange, filled: true))
                        } else {
                            Button("重新统计") { confirmReset = true }.buttonStyle(PillButtonStyle(color: .secondary))
                        }
                    }
                    HStack {
                        Text("数据目录").font(.system(size: 12))
                        Spacer()
                        Button("在 Finder 中显示") { NSWorkspace.shared.open(Paths.appSupport) }
                            .buttonStyle(PillButtonStyle(color: .secondary))
                    }
                }
            }

            HStack {
                Text("cc-bar \(AppInfo.version)").font(.system(size: 10.5)).foregroundStyle(.secondary)
                Spacer()
                Link("GitHub", destination: AppInfo.repoURL).font(.system(size: 10.5))
            }
            .padding(.horizontal, 4)
        }
    }

    private func row<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack {
            Text(title).font(.system(size: 12))
            Spacer()
            content().labelsHidden().fixedSize().controlSize(.small)
        }
    }

    private func toggle(_ title: String, _ binding: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.system(size: 12))
            Spacer()
            Toggle("", isOn: binding).labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
    }
}
