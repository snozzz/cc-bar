import CCBarCore
import Foundation
import UserNotifications

/// 额度提醒：用量越过 80% / 95% 时提醒一次；高用量窗口重置后提醒一次
@MainActor
final class Notifier {
    private var lastPercent: [String: Double] = [:]
    private var notified: Set<String>
    private let defaultsKey = "notifiedKeys"
    private var authorized = false
    private var canNotify: Bool { Bundle.main.bundleIdentifier != nil && Bundle.main.bundlePath.hasSuffix(".app") }

    init() {
        notified = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
    }

    func requestAuthorization() {
        guard canNotify else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            Task { @MainActor in self.authorized = granted }
        }
    }

    func evaluate(_ states: [ProviderID: ProviderState]) {
        guard canNotify else { return }
        if !authorized { requestAuthorization() }
        for (provider, state) in states {
            for usage in state.accounts {
                guard let snap = usage.snapshot else { continue }
                for window in snap.primaryWindows {
                    let workspaceKey = usage.workspace.map { "#\($0.id)" } ?? ""
                    let base = "\(provider.rawValue)|\(usage.account.identity)\(workspaceKey)|\(window.id)"
                    let used = window.usedPercent
                    let workspaceName = usage.workspace.map { "（\($0.plan ?? $0.title)）" } ?? ""
                    let name = "\(provider.shortName) · \(usage.account.displayName)\(workspaceName)"
                    let resetText = window.resetsAt.map { "，\(Format.countdown(to: $0))（\(Format.clock($0))）" } ?? ""

                    // 窗口重置
                    if let prev = lastPercent[base], prev >= 80, used < prev - 40 {
                        post(title: "\(name) 额度已重置", body: "\(window.title)已恢复，当前已用 \(Format.percent(used))")
                    }
                    lastPercent[base] = used

                    // 阈值提醒（每个重置周期一次）
                    let period = window.resetsAt.map { String(Int($0.timeIntervalSince1970 / 3600)) } ?? "-"
                    for threshold in [95.0, 80.0] where used >= threshold {
                        let key = "\(base)|\(Int(threshold))|\(period)"
                        if !notified.contains(key) {
                            notified.insert(key)
                            if usage.isActive {
                                post(title: "\(name) 已用 \(Format.percent(used))",
                                     body: "\(window.title)额度即将耗尽\(resetText)")
                            }
                        }
                        break
                    }
                }
            }
        }
        if notified.count > 300 { notified = Set(notified.suffix(150)) }
        UserDefaults.standard.set(Array(notified), forKey: defaultsKey)
    }

    func post(title: String, body: String) {
        guard canNotify else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
