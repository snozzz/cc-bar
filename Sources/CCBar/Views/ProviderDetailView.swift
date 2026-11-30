import CCBarCore
import SwiftUI

/// 单个 AI 的详情：当前账号、额度、其它账号、成本
struct ProviderDetailView: View {
    @EnvironmentObject var state: AppState
    @EnvironmentObject var settings: AppSettings
    let provider: ProviderID

    private var ps: ProviderState { state.states[provider] ?? ProviderState() }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            VStack(alignment: .leading, spacing: 12) {
                if let active = ps.active {
                    activeCard(active, now: ctx.date)
                } else if !ps.loaded {
                    loadingCard
                } else {
                    notLoggedInCard
                }

                if let active = ps.active, let target = QuotaHint.target(active: active, others: ps.others) {
                    QuotaHint(provider: provider, target: target)
                }

                if !ps.others.isEmpty {
                    OtherAccountsCard(provider: provider, accounts: ps.others)
                }

                if settings.showCost {
                    if provider == .antigravity {
                        Text("Antigravity 不在本地记录 token 用量，暂无法估算成本")
                            .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity)
                    } else {
                        CostCard(provider: provider, summary: ps.cost, loading: ps.costLoading)
                    }
                }
            }
        }
    }

    // MARK: - 当前账号

    private func activeCard(_ usage: AccountUsage, now: Date) -> some View {
        Card {
            VStack(alignment: .leading, spacing: 14) {
                AccountHeader(provider: provider, usage: usage)

                if usage.needsRelogin {
                    ReloginBanner(account: usage.account, accent: provider.accent, stale: usage.snapshot != nil)
                } else if let error = usage.error {
                    ErrorBanner(text: error, stale: usage.snapshot != nil)
                }

                if let snap = usage.snapshot {
                    ForEach(snap.sections.filter { !$0.collapsed }) { section in
                        VStack(alignment: .leading, spacing: 10) {
                            if let title = section.title {
                                VStack(alignment: .leading, spacing: 2) {
                                    SectionTitle(text: title)
                                    if let sub = section.subtitle {
                                        Text(sub).font(.system(size: 10)).foregroundStyle(.tertiary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            ForEach(section.windows) { w in
                                UsageBar(window: w, accent: provider.accent, now: now)
                            }
                        }
                    }
                    ForEach(snap.sections.filter(\.collapsed)) { section in
                        CollapsedSection(section: section, accent: provider.accent, now: now)
                    }
                    ForEach(snap.notes, id: \.self) { note in
                        Label(note, systemImage: "info.circle").font(.system(size: 10.5)).foregroundStyle(.secondary)
                    }
                    if snap.primaryWindows.isEmpty {
                        Text("该账号暂无额度信息").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                } else if usage.error == nil {
                    HStack { ProgressView().controlSize(.small); Text("加载中…").font(.system(size: 11)) }
                }
            }
        }
    }

    private var loadingCard: some View {
        Card {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在读取 \(provider.displayName) 额度…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 80)
        }
    }

    private var notLoggedInCard: some View {
        Card {
            VStack(spacing: 10) {
                Image(systemName: provider.symbol)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(provider.accent)
                if let error = ps.liveError {
                    Text("无法识别当前登录的账号").font(.system(size: 13, weight: .semibold))
                    Text(error).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .lineLimit(4)
                } else {
                    Text(ps.others.isEmpty ? "未检测到 \(provider.displayName) 登录" : "CLI 当前未登录")
                        .font(.system(size: 13, weight: .semibold))
                    Text(ps.others.isEmpty ? "登录后 cc-bar 会自动识别并保存账号" : "可直接切换到下方已保存的账号")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Button("添加账号") { state.route = .addAccount(provider) }
                    .buttonStyle(PillButtonStyle(color: provider.accent, filled: true))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
    }
}

struct AccountHeader: View {
    @EnvironmentObject var state: AppState
    let provider: ProviderID
    let usage: AccountUsage

    var body: some View {
        HStack(spacing: 10) {
            Avatar(text: usage.account.displayName, color: provider.accent)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(usage.account.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    if let plan = usage.plan {
                        PlanBadge(plan: plan, color: provider.accent)
                    }
                }
                HStack(spacing: 4) {
                    Circle().fill(Color.green).frame(width: 5, height: 5)
                    Text([usage.account.label != nil ? (usage.account.email ?? "当前账号") : "当前账号", usage.workspaceTitle]
                        .compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(1).truncationMode(.middle)
                }
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            AccountMenu(provider: provider)
        }
    }
}

struct AccountMenu: View {
    @EnvironmentObject var state: AppState
    let provider: ProviderID

    var body: some View {
        let ps = state.states[provider] ?? ProviderState()
        Menu {
            Section("切换账号") {
                ForEach(ps.accounts) { u in
                    Button {
                        if !u.isActive { state.switchTo(u) }
                    } label: {
                        if u.isActive {
                            Label(menuTitle(u), systemImage: "checkmark")
                        } else {
                            Text(menuTitle(u))
                        }
                    }
                }
            }
            Divider()
            Button("添加账号…") { state.route = .addAccount(provider) }
            Button("管理账号…") { state.route = .manageAccounts(provider) }
        } label: {
            HStack(spacing: 3) {
                Text("切换").font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(provider.accent)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(provider.accent.opacity(0.12)))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func menuTitle(_ u: AccountUsage) -> String {
        var t = u.account.displayName
        if let plan = u.plan { t += "  ·  \(plan)" }
        if let ws = u.workspace, !ws.personal { t += "  ·  \(ws.title)" }
        if let s = u.snapshot?.sessionWindow { t += "  ·  5h \(Format.percent(s.usedPercent))" }
        return t
    }
}

struct OtherAccountsCard: View {
    @EnvironmentObject var state: AppState
    let provider: ProviderID
    let accounts: [AccountUsage]

    var body: some View {
        Card(padding: 10) {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(text: accounts.contains { $0.workspace != nil } ? "其它账号 / 工作区" : "其它账号",
                             trailing: "\(accounts.count) 个")
                ForEach(accounts) { u in
                    HStack(spacing: 8) {
                        Avatar(text: u.account.displayName, color: provider.accent.opacity(0.7), size: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(u.account.displayName).font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1).truncationMode(.middle)
                                if let plan = u.plan {
                                    PlanBadge(plan: plan, color: provider.accent)
                                }
                                if let ws = u.workspace {
                                    Text(ws.title).font(.system(size: 9.5)).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.tail)
                                }
                            }
                            if u.needsRelogin {
                                Text("登录已失效").font(.system(size: 9.5, weight: .medium)).foregroundStyle(.orange)
                            } else if let snap = u.snapshot {
                                HStack(spacing: 8) {
                                    MiniMeter(label: "5h", used: snap.sessionWindow?.usedPercent, accent: provider.accent)
                                    if let w = snap.weeklyWindow {
                                        MiniMeter(label: "周", used: w.usedPercent, accent: provider.accent)
                                    }
                                }
                            } else if let error = u.error {
                                Text(error).font(.system(size: 9.5)).foregroundStyle(.orange).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        if state.switching == u.id {
                            ProgressView().controlSize(.mini)
                        } else if u.needsRelogin {
                            Button("重新登录") { state.relogin(u.account) }
                                .buttonStyle(PillButtonStyle(color: .orange))
                        } else {
                            Button("切换") { state.switchTo(u) }
                                .buttonStyle(PillButtonStyle(color: provider.accent))
                                .disabled(state.switching != nil)
                        }
                    }
                }
            }
        }
    }
}

struct CollapsedSection: View {
    let section: UsageSection
    let accent: Color
    let now: Date
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
            } label: {
                HStack {
                    Text(section.title ?? "详情").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Text("\(section.windows.count)").font(.system(size: 10)).foregroundStyle(.tertiary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                ForEach(section.windows) { w in
                    HStack(spacing: 8) {
                        Text(w.title).font(.system(size: 10.5)).lineLimit(1)
                        Spacer()
                        ProgressTrack(fraction: w.usedPercent / 100, color: Theme.severity(w.usedPercent, accent: accent))
                            .frame(width: 60, height: 4)
                        Text(Format.percent(w.usedPercent)).font(.system(size: 10, design: .rounded)).monospacedDigit()
                            .frame(width: 30, alignment: .trailing)
                        Text(w.resetsAt.map { Format.shortCountdown(to: $0, now: now) } ?? "–")
                            .font(.system(size: 9.5)).foregroundStyle(.secondary).monospacedDigit()
                            .frame(width: 40, alignment: .trailing)
                    }
                }
            }
        }
    }
}

struct ErrorBanner: View {
    let text: String
    var stale = false

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(text).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                if stale { Text("下方为上次成功获取的数据").foregroundStyle(.secondary) }
            }
        }
        .font(.system(size: 10.5))
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
    }
}

/// 登录已失效：提示原因并提供一键重新登录
struct ReloginBanner: View {
    @EnvironmentObject var state: AppState
    let account: SavedAccount
    let accent: Color
    var stale = false

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("登录已失效").font(.system(size: 11, weight: .semibold))
                Text(stale ? "可能在 CLI 中 logout 过；下方为上次的数据" : "可能在 CLI 中 logout 过")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("重新登录") { state.relogin(account) }
                .buttonStyle(PillButtonStyle(color: .orange, filled: true))
        }
        .font(.system(size: 10.5))
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
    }
}

/// 当前额度用完、而其它账号 / 工作区还有余量时，提示一键切换
struct QuotaHint: View {
    @EnvironmentObject var state: AppState
    let provider: ProviderID
    let target: AccountUsage

    static func level(_ u: AccountUsage) -> Double? {
        guard let snap = u.snapshot else { return nil }
        let values = [snap.sessionWindow?.usedPercent, snap.weeklyWindow?.usedPercent].compactMap { $0 }
        return values.max()
    }

    /// 当前已用完（≥100%）时，挑一个用量最低（<90%）且可切换的
    static func target(active: AccountUsage, others: [AccountUsage]) -> AccountUsage? {
        guard let current = level(active), current >= 100 else { return nil }
        return others
            .filter { !$0.needsRelogin && $0.workspace?.switchable != false }
            .compactMap { u in level(u).map { (u, $0) } }
            .filter { $0.1 < 90 }
            .min { $0.1 < $1.1 }?.0
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.left.arrow.right.circle.fill").foregroundStyle(provider.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("当前额度已用完").font(.system(size: 11.5, weight: .semibold))
                Text("\(name) 还有余量（已用 \(Format.percent(Self.level(target) ?? 0))），切换后新开的会话生效")
                    .font(.system(size: 10.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if state.switching == target.id {
                ProgressView().controlSize(.mini)
            } else {
                Button("切换") { state.switchTo(target) }
                    .buttonStyle(PillButtonStyle(color: provider.accent, filled: true))
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(provider.accent.opacity(0.1)))
    }

    private var name: String {
        var n = target.account.displayName
        if let ws = target.workspace { n += "（\(target.plan ?? ws.title)）" }
        return n
    }
}
