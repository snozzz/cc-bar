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
    @Published var oauthInProgress = false

    private var timer: Timer?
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
        Task {
            await refreshAll(force: true)
            await PricingStore.shared.refreshIfNeeded()
        }
    }

    private func scheduleTimer() {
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
        let saved = manager.store.all(id)
        let previous = Dictionary(uniqueKeysWithValues: (states[id]?.accounts ?? []).map { ($0.id, $0) })
        let now = Date()

        // 当前账号每次都刷新；其它账号最多每 10 分钟刷新一次，减少请求
        var toFetch: [(SavedAccount, Credential?)] = []
        var kept: [AccountUsage] = []
        for account in saved {
            let isActive = account.id == live.account?.id
            if !isActive, !force, let prev = previous[account.id], prev.snapshot != nil,
               let at = inactiveFetchedAt[account.id], now.timeIntervalSince(at) < 600 {
                kept.append(AccountUsage(account: account, isActive: false, snapshot: prev.snapshot,
                                         error: prev.error, updatedAt: prev.updatedAt))
                continue
            }
            toFetch.append((account, isActive ? live.credential : nil))
        }
        let fetched = await withTaskGroup(of: AccountUsage.self) { group in
            for (account, cred) in toFetch {
                group.addTask { await manager.fetchUsage(account, liveCredential: cred) }
            }
            var out: [AccountUsage] = []
            for await usage in group { out.append(usage) }
            return out
        }
        for usage in fetched where !usage.isActive { inactiveFetchedAt[usage.id] = now }

        let order = Dictionary(uniqueKeysWithValues: saved.enumerated().map { ($1.id, $0) })
        var all = (fetched + kept).sorted { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) }
        // 保留上一次成功的数据，避免偶发失败（如 429）时界面清空
        all = all.map { usage in
            guard usage.snapshot == nil, let prev = previous[usage.id]?.snapshot else { return usage }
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

    func switchTo(_ account: SavedAccount) {
        guard switching == nil else { return }
        switching = account.id
        Task {
            defer { switching = nil }
            do {
                try await manager.switchTo(account)
                await refresh(account.provider)
                let hint: String
                switch account.provider {
                case .claude: hint = "新开的 Claude Code 会话将使用该账号"
                case .codex: hint = "新开的 Codex 会话将使用该账号"
                case .antigravity: hint = "新开的 agy 会话将使用该账号"
                }
                showToast("已切换到 \(account.displayName)，\(hint)")
            } catch {
                showToast("切换失败：\(error.localizedDescription)")
            }
        }
    }

    func remove(_ account: SavedAccount) {
        manager.remove(account)
        states[account.provider]?.accounts.removeAll { $0.id == account.id }
        showToast("已删除 \(account.displayName)")
    }

    func rename(_ account: SavedAccount, to label: String) {
        manager.rename(account, to: label)
        if let i = states[account.provider]?.accounts.firstIndex(where: { $0.id == account.id }),
           let updated = manager.store.account(id: account.id) {
            states[account.provider]?.accounts[i].account = updated
        }
    }

    /// 在终端里执行官方登录命令，并等待新账号出现
    func startTerminalLogin(_ id: ProviderID) {
        Task {
            await manager.syncLive(id)   // 先确保当前账号已保存
            do {
                let url = try manager.openLoginInTerminal(id)
                NSWorkspace.shared.open(url)
                watchForNewLogin(id)
            } catch {
                showToast("无法打开终端：\(error.localizedDescription)")
            }
        }
    }

    private func watchForNewLogin(_ id: ProviderID) {
        loginWatch?.cancel()
        waitingLogin = id
        let manager = self.manager
        let knownIDs = Set(manager.store.all(id).map(\.id))
        loginWatch = Task {
            let before = await Task.detached { manager.liveFingerprint(id) }.value
            defer { if waitingLogin == id { waitingLogin = nil } }
            for _ in 0..<150 {   // 最多等 5 分钟
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                let current = await Task.detached { manager.liveFingerprint(id) }.value
                guard current != before else { continue }
                await refresh(id)
                if let new = states[id]?.active, !knownIDs.contains(new.id) {
                    showToast("已添加 \(new.account.displayName)")
                } else if let active = states[id]?.active {
                    showToast("已重新登录 \(active.account.displayName)")
                }
                route = .main
                return
            }
        }
    }

    func cancelLoginWatch() {
        loginWatch?.cancel()
        waitingLogin = nil
        oauthLogin?.cancel()
    }

    func addAntigravityViaGoogle() {
        guard !oauthInProgress else { return }
        oauthInProgress = true
        let login = GoogleOAuthLogin()
        oauthLogin = login
        Task {
            defer { oauthInProgress = false; oauthLogin = nil }
            do {
                let account = try await manager.addAntigravityViaOAuth(login) { NSWorkspace.shared.open($0) }
                await refresh(.antigravity, force: true)
                route = .main
                showToast("已添加 \(account.displayName)，点击「切换」即可在 agy 中使用")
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
