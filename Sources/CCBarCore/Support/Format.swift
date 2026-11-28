import Foundation

/// 面向 UI 的格式化工具（中文）
public enum Format {
    /// 「2小时13分后重置」「3天4小时后重置」
    public static func countdown(to date: Date, now: Date = Date()) -> String {
        let s = Int(date.timeIntervalSince(now))
        if s <= 0 { return "即将重置" }
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return h > 0 ? "\(d)天\(h)小时后重置" : "\(d)天后重置" }
        if h > 0 { return m > 0 ? "\(h)小时\(m)分后重置" : "\(h)小时后重置" }
        if m > 0 { return "\(m)分钟后重置" }
        return "1分钟内重置"
    }

    /// 紧凑倒计时：「2h13m」「3d4h」
    public static func shortCountdown(to date: Date, now: Date = Date()) -> String {
        let s = Int(date.timeIntervalSince(now))
        if s <= 0 { return "0m" }
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)d\(h)h" }
        if h > 0 { return "\(h)h\(m)m" }
        return "\(max(m, 1))m"
    }

    private static let weekdayNames = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]

    /// 「今天 19:49」「明天 08:00」「周二 15:59」「12月4日 22:10」
    public static func clock(_ date: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        let time = String(format: "%02d:%02d", cal.component(.hour, from: date), cal.component(.minute, from: date))
        if cal.isDateInToday(date) { return "今天 \(time)" }
        if cal.isDateInTomorrow(date) { return "明天 \(time)" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: date)).day ?? 99
        if days > 0 && days < 7 {
            return "\(weekdayNames[cal.component(.weekday, from: date) - 1]) \(time)"
        }
        return "\(cal.component(.month, from: date))月\(cal.component(.day, from: date))日 \(time)"
    }

    /// 1.2K / 3.4M / 1.05B
    public static func tokens(_ n: Int) -> String {
        let v = Double(n)
        switch abs(v) {
        case 1_000_000_000...: return trim(v / 1_000_000_000) + "B"
        case 1_000_000...: return trim(v / 1_000_000) + "M"
        case 1_000...: return trim(v / 1_000) + "K"
        default: return "\(n)"
        }
    }

    public static func usd(_ v: Double) -> String {
        switch v {
        case 0: return "$0"
        case ..<0.01: return "<$0.01"
        case ..<100: return String(format: "$%.2f", v)
        case ..<10_000: return String(format: "$%.0f", v)
        default: return "$" + trim(v / 1000) + "K"
        }
    }

    public static func percent(_ v: Double) -> String {
        if v > 0 && v < 1 { return "<1%" }
        return "\(Int(v.rounded()))%"
    }

    public static func relative(_ date: Date, now: Date = Date()) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(s / 60) 分钟前" }
        if s < 86400 { return "\(s / 3600) 小时前" }
        return "\(s / 86400) 天前"
    }

    private static func trim(_ v: Double) -> String {
        let s = v >= 100 ? String(format: "%.0f", v) : v >= 10 ? String(format: "%.1f", v) : String(format: "%.2f", v)
        guard s.contains(".") else { return s }
        var out = s
        while out.hasSuffix("0") { out.removeLast() }
        if out.hasSuffix(".") { out.removeLast() }
        return out
    }

    /// 根据窗口秒数推断标题
    public static func windowTitle(seconds: TimeInterval?) -> String {
        guard let seconds, seconds > 0 else { return "额度" }
        let hours = seconds / 3600
        if hours <= 24 {
            return hours == hours.rounded() ? "\(Int(hours)) 小时" : String(format: "%.1f 小时", hours)
        }
        let days = seconds / 86400
        if abs(days - 7) < 0.5 { return "本周" }
        if abs(days - 30) < 2 { return "本月" }
        return "\(Int(days.rounded())) 天"
    }
}
