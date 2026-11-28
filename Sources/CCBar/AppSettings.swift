import CCBarCore
import Foundation
import ServiceManagement

/// 菜单栏图标显示哪个 AI
enum MenuBarMode: String, CaseIterable, Identifiable {
    case auto, all, claude, codex, antigravity
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "自动（用量最高）"
        case .all: return "全部"
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }
    var provider: ProviderID? { ProviderID(rawValue: rawValue) }
}

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case barsAndPercent, bars, percent
    var id: String { rawValue }
    var title: String {
        switch self {
        case .barsAndPercent: return "图标 + 百分比"
        case .bars: return "仅图标"
        case .percent: return "仅百分比"
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    private let defaults = UserDefaults.standard

    @Published var refreshMinutes: Int { didSet { defaults.set(refreshMinutes, forKey: "refreshMinutes") } }
    @Published var menuBarMode: MenuBarMode { didSet { defaults.set(menuBarMode.rawValue, forKey: "menuBarMode") } }
    @Published var menuBarStyle: MenuBarStyle { didSet { defaults.set(menuBarStyle.rawValue, forKey: "menuBarStyle") } }
    /// 图标被挡住时启动不再自动弹窗
    @Published var hiddenIconHintDismissed: Bool { didSet { defaults.set(hiddenIconHintDismissed, forKey: "hiddenIconHintDismissed") } }
    @Published var enabledProviders: [ProviderID] {
        didSet { defaults.set(enabledProviders.map(\.rawValue), forKey: "enabledProviders") }
    }
    @Published var notificationsEnabled: Bool { didSet { defaults.set(notificationsEnabled, forKey: "notifications") } }
    @Published var showCost: Bool { didSet { defaults.set(showCost, forKey: "showCost") } }
    @Published var launchAtLogin: Bool = false

    static let refreshOptions = [1, 2, 5, 10, 15, 30]

    init() {
        let m = defaults.integer(forKey: "refreshMinutes")
        refreshMinutes = Self.refreshOptions.contains(m) ? m : 5
        menuBarMode = MenuBarMode(rawValue: defaults.string(forKey: "menuBarMode") ?? "") ?? .auto
        menuBarStyle = MenuBarStyle(rawValue: defaults.string(forKey: "menuBarStyle") ?? "") ?? .barsAndPercent
        hiddenIconHintDismissed = defaults.bool(forKey: "hiddenIconHintDismissed")
        let enabled = (defaults.array(forKey: "enabledProviders") as? [String])?.compactMap(ProviderID.init(rawValue:))
        enabledProviders = enabled ?? ProviderID.allCases
        notificationsEnabled = defaults.object(forKey: "notifications") as? Bool ?? true
        showCost = defaults.object(forKey: "showCost") as? Bool ?? true
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func isEnabled(_ p: ProviderID) -> Bool { enabledProviders.contains(p) }

    func setEnabled(_ p: ProviderID, _ on: Bool) {
        if on {
            enabledProviders = ProviderID.allCases.filter { $0 == p || enabledProviders.contains($0) }
        } else if enabledProviders.count > 1 {
            enabledProviders.removeAll { $0 == p }
        }
    }

    /// 开机自启（仅在 .app 包中运行时可用）
    func setLaunchAtLogin(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            launchAtLogin = SMAppService.mainApp.status == .enabled
            return nil
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
            return "设置开机自启失败：\(error.localizedDescription)（请把 cc-bar.app 放到「应用程序」文件夹后再试）"
        }
    }
}
