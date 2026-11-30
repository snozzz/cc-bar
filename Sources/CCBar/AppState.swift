import AppKit
import CCBarCore
import Combine
import Foundation

/// 单个 AI 的界面状态
struct ProviderState {
    var accounts: [AccountUsage] = []
    var liveError: String?
    var refreshing = false
    var loaded = false
    var lastRefresh: Date?
    var cost: CostSummary?
    var costLoading = false

    var active: AccountUsage? { accounts.first { $0.isActive } }
    var others: [AccountUsage] { accounts.filter { !$0.isActive } }
}

enum Route: Equatable {
    case main
    case settings
    case addAccount(ProviderID)
    case manageAccounts(ProviderID)
}

@MainActor
final class AppState: ObservableObject {
    let settings: AppSettings
    let manager = AccountManager()
    let notifier = Notifier()

    @Published var states: [ProviderID: ProviderState] = Dictionary(uniqueKeysWithValues: ProviderID.allCases.map { ($0, ProviderState()) })
    @Published var selected: ProviderID
    @Published var route: Route = .main
    @Published var toast: String?
    @Published var switching: String?
    /// 正在等待终端登录完成的 Provider
    @Published var waitingLogin: ProviderID?
    /// 正在「重新登录」的账号（登录已失效时）
    @Published var reloginAccount: SavedAccount?
    @Published var oauthInProgress = false
    /// 菜单栏图标被挤掉（刘海 / 菜单栏太满）而看不到
    @Published var statusItemHidden = false
    /// 改用紧凑图标后由菜单栏控制器重新检查可见性
    var onCompactIcon: (() -> Void)?

    func useCompactIcon() {
        settings.menuBarStyle = .bars
        if settings.menuBarMode == .all { settings.menuBarMode = .auto }
        onCompactIcon?()
    }

    private var timer: Timer?
    /// 每 30 秒检查一次：切换后仍在运行的旧 agy 会话是否把登录改回去了
    private var guardTimer: Timer?
    /// 本次切换后已经提醒过「被旧会话改回」的服务（避免旧会话每小时刷新时反复弹提示）
    private var revertNotified: Set<ProviderID> = []
    private var lastCostScan: [ProviderID: Date] = [:]
    private var inactiveFetchedAt: [String: Date] = [:]
    private var cancellables: Set<AnyCancellable> = []
    private var loginWatch: Task<Void, Never>?
    private var oauthLogin: GoogleOAuthLogin?
    private var toastTask: Task<Void, Never>?

    init(settings: AppSettings) {
        self.settings = settings
        let saved = UserDefaults.standard.string(forKey: "selectedProvider").flatMap(ProviderID.init(rawValue:))
        selected = saved.flatMap { settings.isEnabled($0) ? $0 : nil } ?? settings.enabledProviders.first ?? .claude

        $selected.dropFirst().sink { UserDefaults.standard.set($0.rawValue, forKey: "selectedProvider") }.store(in: &cancellables)
        settings.$refreshMinutes.dropFirst().sink { [weak self] _ in self?.scheduleTimer() }.store(in: &cancellables)
        settings.$enabledProviders.dropFirst().sink { [weak self] enabled in
            guard let self else { return }
            if !enabled.contains(self.selected), let first = enabled.first { self.selected = first }
            Task { await self.refreshAll(force: false) }
        }.store(in: &cancellables)
    }

    func start() {
        scheduleTimer()
        let manager = self.manager
        Task.detached(priority: .utility) { manager.sweepStaleLogins() }
        Task {
            await refreshAll(force: true)
            await PricingStore.shared.refreshIfNeeded()
        }
    }

    private func scheduleTimer() {
        if guardTimer == nil {
            guardTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.guardPinnedAccounts() }
            }
            guardTimer?.tolerance = 5
        }
        timer?.invalidate()
        let interval = TimeInterval(settings.refreshMinutes * 60)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshAll(force: false) }
        }
        timer?.tolerance = interval * 0.1
    }

    var anyRefreshing: Bool { states.values.contains { $0.refreshing } }

    var lastRefresh: Date? { settings.enabledProviders.compactMap { states[$0]?.lastRefresh }.max() }

    /// 打开面板时：数据超过 1 分钟则刷新
    func refreshIfStale() {
        if let last = lastRefresh, Date().timeIntervalSince(last) < 60 { return }
        Task { await refreshAll(force: false) }
    }

    // MARK: - 刷新

    func refreshAll(force: Bool) async {
        await withTaskGroup(of: Void.self) { group in
            for id in settings.enabledProviders {
                group.addTask { await self.refresh(id, force: force) }
            }
        }
        if settings.notificationsEnabled { notifier.evaluate(states) }
        if settings.showCost { scanCosts(force: force) }
    }

    func refresh(_ id: ProviderID, force: Bool = true) async {
        guard states[id]?.refreshing != true else { return }
        states[id]?.refreshing = true
        defer { states[id]?.refreshing = false }

        let manager = self.manager
        let live = await manager.syncLive(id)
        if let from = live.reverted, let to = live.account { notifyReverted(id, from: from, to: to) }
        let saved = manager.store.all(id)
        let previousRows = states[id]?.accounts ?? []
        let previousByAccount = Dictionary(grouping: previousRows, by: { $0.account.id })
        let previousByID = Dictionary(previousRows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let now = Date()

        // 当前账号每次都刷新；其它账号最多每 10 分钟刷新一次，减少请求
        var toFetch: [(SavedAccount, Credential?)] = []
        var kept: [AccountUsage] = []
        for account in saved {
            let isActive = account.id == live.account?.id
            if !isActive, !force, let prev = previousByAccount[account.id], prev.allSatisfy({ $0.snapshot != nil }),
               let at = inactiveFetchedAt[account.id], now.timeIntervalSince(at) < 600 {
                kept += prev.map { var u = $0; u.account = account; u.isActive = false; return u }
                continue
            }
            toFetch.append((account, isActive ? live.credential : nil))
        }
        let fetched = await withTaskGroup(of: [AccountUsage].self) { group in
            for (account, cred) in toFetch {
                group.addTask { await manager.fetchUsage(account, liveCredential: cred) }
            }
            var out: [AccountUsage] = []
            for await rows in group { out += rows }
            return out
        }
        for usage in fetched where usage.account.id != live.account?.id { inactiveFetchedAt[usage.account.id] = now }

        // 按账号顺序排列，同一账号内保持工作区顺序
        let order = Dictionary(uniqueKeysWithValues: saved.enumerated().map { ($1.id, $0) })
        var all = (fetched + kept).enumerated().sorted {
            let a = order[$0.element.account.id] ?? 0, b = order[$1.element.account.id] ?? 0
            return a != b ? a < b : $0.offset < $1.offset
        }.map(\.element)
        // 保留上一次成功的数据，避免偶发失败（如 429）时界面清空
        all = all.map { usage in
            guard usage.snapshot == nil, let prev = previousByID[usage.id]?.snapshot else { return usage }
            var u = usage
            u.snapshot = prev
            return u
        }
        states[id]?.accounts = all
        states[id]?.liveError = live.error
        states[id]?.loaded = true
        states[id]?.lastRefresh = Date()
    }

    func scanCosts(force: Bool) {
        for id in [ProviderID.claude, .codex] where settings.isEnabled(id) {
            if !force, let last = lastCostScan[id], Date().timeIntervalSince(last) < 60 { continue }
            lastCostScan[id] = Date()
            if states[id]?.cost == nil { states[id]?.costLoading = true }
            Task {
                let summary = await CostScanner.shared.summary(for: id)
                self.states[id]?.cost = summary
                self.states[id]?.costLoading = false
            }
        }
    }

    // MARK: - 账号操作

    func switchTo(_ usage: AccountUsage) {
        guard switching == nil else { return }
        let account = usage.account
        switching = usage.id
        Task {
            defer { switching = nil }
            do {
                try await manager.switchTo(account, workspace: usage.workspace?.id)
                await refresh(account.provider)
                revertNotified.remove(account.provider)
                let manager = self.manager
                let sessions = await Task.detached { manager.runningSessions(account.provider) }.value
                let target = usage.workspace.map { "\(account.displayName)（\($0.plan ?? $0.title)）" } ?? account.displayName
                let hint: String
                switch account.provider {
                case .claude:
                    hint = sessions > 0 ? "已在运行的 \(sessions) 个 Claude Code 会话需重启才会使用新账号" : "新开的 Claude Code 会话将使用该账号"
                case .codex:
                    hint = "新开的 Codex 会话将使用该账号"
                case .antigravity:
                    hint = sessions > 0
                        ? "已在运行的 \(sessions) 个 agy 会话仍在用原账号，需重启；它们刷新时若把登录改回去，cc-bar 会自动恢复"
                        : "新开的 agy 会话将使用该账号"
                }
                showToast("已切换到 \(target)。\(hint)")
            } catch where ProviderError.isLoginExpired(error) {
                markNeedsRelogin(account)
                showToast("「\(account.displayName)」的登录已失效（可能在 CLI 里 logout 过），请点「重新登录」")
            } catch {
                showToast("切换失败：\(error.localizedDescription)")
            }
        }
    }

    /// 旧会话把登录改回去后，cc-bar 已恢复为选定账号：每次切换后只提醒一次
    private func notifyReverted(_ id: ProviderID, from: SavedAccount, to: SavedAccount) {
        guard !revertNotified.contains(id) else { return }
        revertNotified.insert(id)
        let manager = self.manager
        Task {
            let n = await Task.detached { manager.runningSessions(id) }.value
            let who = id == .antigravity ? "agy" : id.shortName
            let tail = n > 0 ? "请重启这 \(n) 个 \(who) 会话，否则它们刷新时还会改回去（cc-bar 会继续自动恢复）" : "已恢复"
            showToast("正在运行的 \(who) 会话把登录改回了 \(from.displayName)，已恢复为 \(to.displayName)。\(tail)")
            if settings.notificationsEnabled {
                notifier.post(title: "cc-bar 已恢复 \(id.shortName) 账号", body: "旧的 \(who) 会话把登录改回了 \(from.displayName)，已恢复为 \(to.displayName)")
            }
        }
    }

    /// 轻量检查（只读写本地钥匙串，不联网）
    private func guardPinnedAccounts() {
        let manager = self.manager
        for id in [ProviderID.antigravity] where settings.isEnabled(id) {
            Task {
                guard let r = await Task.detached(operation: { manager.restorePinIfReverted(id) }).value else { return }
                notifyReverted(id, from: r.from, to: r.restored)
                await refresh(id)
            }
        }
    }

    private func markNeedsRelogin(_ account: SavedAccount) {
        guard var rows = states[account.provider]?.accounts else { return }
        for i in rows.indices where rows[i].account.id == account.id {
            rows[i].needsRelogin = true
            rows[i].error = ProviderError.loginExpired("").localizedDescription
        }
        states[account.provider]?.accounts = rows
    }

    /// 登录已失效的账号：重新登录后自动更新到原来的条目
    func relogin(_ account: SavedAccount) {
        route = .addAccount(account.provider)
        if account.provider == .antigravity {
            reloginAccount = account
            addAntigravityViaGoogle()
        } else {
            startTerminalLogin(account.provider, relogin: account)
        }
    }

    func remove(_ account: SavedAccount) {
        manager.remove(account)
        states[account.provider]?.accounts.removeAll { $0.account.id == account.id }
        showToast("已删除 \(account.displayName)")
    }

    func rename(_ account: SavedAccount, to label: String) {
        manager.rename(account, to: label)
        guard let updated = manager.store.account(id: account.id), var rows = states[account.provider]?.accounts else { return }
        for i in rows.indices where rows[i].account.id == account.id { rows[i].account = updated }
        states[account.provider]?.accounts = rows
    }

    /// 在终端里执行官方登录命令（隔离目录，不影响 CLI 当前账号），并等待新账号出现
    func startTerminalLogin(_ id: ProviderID, relogin: SavedAccount? = nil) {
        cancelLoginWatch()
        do {
            let login = try manager.beginIsolatedLogin(id)
            NSWorkspace.shared.open(login.script)
            watch(login, relogin: relogin)
        } catch {
            showToast("无法打开终端：\(error.localizedDescription)")
        }
    }

    private func watch(_ login: AccountManager.IsolatedLogin, relogin: SavedAccount?) {
        waitingLogin = login.provider
        reloginAccount = relogin
        let manager = self.manager
        let id = login.provider
        let known = Set(manager.store.all(id).map(\.id))
        loginWatch = Task {
            var failures = 0
            for _ in 0..<300 {   // 最多等 10 分钟
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }   // 取消时保留临时目录，由启动时的清理处理
                let account: SavedAccount?
                do {
                    account = try await Task.detached { try await manager.collectIsolatedLogin(login) }.value
                } catch {
                    failures += 1
                    if failures >= 5 {
                        showToast("登录成功但无法识别账号：\(error.localizedDescription)")
                        break
                    }
                    continue
                }
                guard let account else { continue }
                inactiveFetchedAt[account.id] = nil
                await refresh(id, force: true)
                if let relogin, relogin.id != account.id {
                    showToast("登录的是 \(account.displayName)，已作为新账号保存（「\(relogin.displayName)」仍需重新登录）")
                } else if known.contains(account.id) {
                    showToast("已重新登录 \(account.displayName)")
                } else {
                    showToast("已添加 \(account.displayName)，点「切换」即可使用")
                }
                route = .main
                break
            }
            await Task.detached { manager.finishIsolatedLogin(login) }.value
            if waitingLogin == id { waitingLogin = nil; reloginAccount = nil }
        }
    }

    func cancelLoginWatch() {
        loginWatch?.cancel()
        loginWatch = nil
        waitingLogin = nil
        reloginAccount = nil
        oauthLogin?.cancel()
    }

    func addAntigravityViaGoogle() {
        guard !oauthInProgress else { return }
        oauthInProgress = true
        let login = GoogleOAuthLogin()
        oauthLogin = login
        Task {
            defer { oauthInProgress = false; oauthLogin = nil }
            let relogin = reloginAccount
            do {
                let known = Set(manager.store.all(.antigravity).map(\.id))
                let account = try await manager.addAntigravityViaOAuth(login) { NSWorkspace.shared.open($0) }
                inactiveFetchedAt[account.id] = nil
                await refresh(.antigravity, force: true)
                route = .main
                reloginAccount = nil
                if let relogin, relogin.id != account.id {
                    showToast("登录的是 \(account.displayName)，已作为新账号保存（「\(relogin.displayName)」仍需重新登录）")
                } else if known.contains(account.id) {
                    showToast("已重新登录 \(account.displayName)")
                } else {
                    showToast("已添加 \(account.displayName)，点击「切换」即可在 agy 中使用")
                }
            } catch GoogleOAuthLogin.LoginError.cancelled {
            } catch {
                showToast(error.localizedDescription)
            }
        }
    }

    func importAntigravityTools() {
        Task {
            let n = await manager.importAntigravityTools()
            await refresh(.antigravity, force: true)
            showToast(n > 0 ? "已从 Antigravity Tools 导入 \(n) 个账号" : "没有可导入的新账号")
            if n > 0 { route = .main }
        }
    }

    /// Antigravity Tools 中尚未保存到 cc-bar 的账号数
    var antigravityImportCount: Int {
        guard let ag = manager.provider(.antigravity) as? AntigravityProvider else { return 0 }
        let saved = Set(manager.store.all(.antigravity).map(\.identity))
        return ag.importCandidates().filter { cred in
            guard let email = cred.json["id_token_email"] as? String, !email.isEmpty else { return true }
            return !saved.contains(email.lowercased())
        }.count
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled { toast = nil }
        }
    }

    // MARK: - 菜单栏

    struct BarEntry {
        var provider: ProviderID
        var session: Double?
        var weekly: Double?
    }

    func menuBarEntries() -> [BarEntry] {
        func entry(_ id: ProviderID) -> BarEntry? {
            guard let snap = states[id]?.active?.snapshot else { return nil }
            return BarEntry(provider: id, session: snap.sessionWindow?.usedPercent, weekly: snap.weeklyWindow?.usedPercent)
        }
        let enabled = settings.enabledProviders
        switch settings.menuBarMode {
        case .all:
            return enabled.compactMap(entry)
        case .auto:
            let all = enabled.compactMap(entry)
            func level(_ e: BarEntry) -> Double { Swift.max(e.session ?? 0, e.weekly ?? 0) }
            guard let top = all.max(by: { level($0) < level($1) }) else { return [] }
            return [top]
        default:
            if let p = settings.menuBarMode.provider, enabled.contains(p), let e = entry(p) { return [e] }
            return enabled.compactMap(entry).prefix(1).map { $0 }
        }
    }
}
