import CCBarCore
import SwiftUI

/// 一个额度窗口：标题、已用百分比、进度条（含匀速节奏线）、重置时间
struct UsageBar: View {
    let window: RateWindow
    let accent: Color
    var now = Date()

    private var color: Color { Theme.severity(window.usedPercent, accent: accent) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(window.title).font(.system(size: 12, weight: .medium))
                Spacer()
                if window.unknown {
                    Text("—").font(.system(size: 14, weight: .semibold, design: .rounded)).foregroundStyle(.secondary)
                } else {
                    Text(Format.percent(window.usedPercent))
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(color)
                    Text("已用").font(.system(size: 10.5)).foregroundStyle(.secondary)
                }
            }
            ProgressTrack(fraction: window.unknown ? 0 : window.usedPercent / 100, color: color,
                          marker: window.unknown ? nil : window.expectedPercent(now: now).map { $0 / 100 })
                .frame(height: 7)
                .help(window.unknown ? "" : paceHelp)
            HStack(spacing: 4) {
                if window.unknown {
                    Text(window.note ?? "暂无用量数据")
                    Spacer()
                } else if let reset = window.resetsAt {
                    Image(systemName: "arrow.clockwise").font(.system(size: 8.5, weight: .semibold))
                    Text(Format.countdown(to: reset, now: now))
                    Spacer()
                    Text(Format.clock(reset, now: now))
                } else if let note = window.note {
                    Text(note)
                    Spacer()
                } else {
                    Text("剩余 \(Format.percent(window.remainingPercent))")
                    Spacer()
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
    }

    private var paceHelp: String {
        guard let expected = window.expectedPercent(now: now) else { return "" }
        let diff = window.usedPercent - expected
        if abs(diff) < 3 { return "与匀速消耗持平（竖线为匀速位置 \(Format.percent(expected))）" }
        return diff > 0
            ? "比匀速快 \(Format.percent(diff))，按当前速度可能提前用完"
            : "比匀速慢 \(Format.percent(-diff))，额度充足"
    }
}

struct ProgressTrack: View {
    let fraction: Double
    let color: Color
    var marker: Double?

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                if fraction > 0 {
                    Capsule()
                        .fill(LinearGradient(colors: [color.opacity(0.75), color], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(g.size.height, g.size.width * min(fraction, 1)))
                }
                if let marker, marker > 0.02, marker < 0.98 {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.primary.opacity(0.55))
                        .frame(width: 2, height: g.size.height + 4)
                        .offset(x: g.size.width * marker - 1)
                }
            }
        }
        .animation(.easeOut(duration: 0.35), value: fraction)
    }
}

/// 账号列表中的迷你进度
struct MiniMeter: View {
    let label: String
    let used: Double?
    let accent: Color

    var body: some View {
        HStack(spacing: 4) {
            Text(label).font(.system(size: 9.5)).foregroundStyle(.secondary).fixedSize()
            ProgressTrack(fraction: (used ?? 0) / 100, color: Theme.severity(used ?? 0, accent: accent))
                .frame(width: 34, height: 4)
            Text(used.map(Format.percent) ?? "–")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .monospacedDigit()
                .frame(width: 28, alignment: .trailing)
        }
        .fixedSize()
    }
}
