import CCBarCore
import Charts
import SwiftUI

/// 成本卡片：今天 / 7 天 / 30 天、30 天柱状图、累计、模型分布
struct CostCard: View {
    let provider: ProviderID
    let summary: CostSummary?
    let loading: Bool

    @State private var selectedDay: Date?

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("成本估算", systemImage: "dollarsign.circle")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("按 API 价格折算 · 本机全部账号")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                if let summary {
                    content(summary)
                } else if loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("首次统计本地日志中，可能需要几秒…").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    Text("暂无数据").font(.system(size: 11)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ s: CostSummary) -> some View {
        HStack(spacing: 0) {
            stat("今天", s.today)
            Divider().frame(height: 34)
            stat("近 7 天", s.last7)
            Divider().frame(height: 34)
            stat("近 30 天", s.last30)
        }

        chart(s)

        HStack(spacing: 6) {
            Image(systemName: "sum").font(.system(size: 10, weight: .semibold)).foregroundStyle(provider.accent)
            Text("累计 \(Format.usd(s.allTime.cost))").font(.system(size: 11.5, weight: .semibold))
            Text("· \(Format.tokens(s.allTime.tokens.total)) tokens").font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
            if let first = s.firstDay {
                Text("自 \(first.formatted(.dateTime.year().month().day()))").font(.system(size: 10)).foregroundStyle(.tertiary)
            }
        }

        let t = s.last30.tokens
        if t.total > 0 {
            Text("30 天：输入 \(Format.tokens(t.input)) · 输出 \(Format.tokens(t.output)) · 缓存读 \(Format.tokens(t.cacheRead)) · 缓存写 \(Format.tokens(t.cacheWrite + t.cacheWrite1h))")
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }

        if !s.topModels.isEmpty {
            VStack(spacing: 4) {
                let total = max(s.last30.cost, 0.0001)
                ForEach(s.topModels.prefix(4)) { m in
                    HStack(spacing: 6) {
                        Circle().fill(provider.accent.opacity(0.35 + 0.65 * m.cost / total)).frame(width: 6, height: 6)
                        Text(m.model).font(.system(size: 10.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(Format.tokens(m.tokens)).font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
                        Text(Format.usd(m.cost)).font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                            .frame(width: 54, alignment: .trailing)
                    }
                }
            }
        }

        if s.allTime.unpricedTokens > 0 {
            Text("有 \(Format.tokens(s.allTime.unpricedTokens)) tokens 的模型暂无定价，未计入金额")
                .font(.system(size: 9.5)).foregroundStyle(.tertiary)
        }
        ForEach(s.notes, id: \.self) { note in
            Text(note).font(.system(size: 9.5)).foregroundStyle(.orange)
        }
    }

    private func stat(_ title: String, _ p: CostPeriod) -> some View {
        VStack(spacing: 2) {
            Text(title).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(Format.usd(p.cost)).font(.system(size: 16, weight: .semibold, design: .rounded)).monospacedDigit()
            Text("\(Format.tokens(p.tokens.total)) tokens").font(.system(size: 9.5)).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func chart(_ s: CostSummary) -> some View {
        let selected = selectedDay.flatMap { day in
            s.daily.first { Calendar.current.isDate($0.date, inSameDayAs: day) }
        }
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                if let selected {
                    Text("\(selected.date.formatted(.dateTime.month().day()))：\(Format.usd(selected.cost)) · \(Format.tokens(selected.tokens)) tokens")
                } else {
                    Text("近 30 天每日花费")
                }
                Spacer()
                if let peak = s.daily.max(by: { $0.cost < $1.cost }), peak.cost > 0 {
                    Text("峰值 \(Format.usd(peak.cost))")
                }
            }
            .font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()

            Chart(s.daily) { d in
                BarMark(x: .value("日期", d.date, unit: .day), y: .value("花费", d.cost))
                    .foregroundStyle(
                        (selected == nil || selected?.day == d.day ? provider.accent : provider.accent.opacity(0.35)).gradient
                    )
                    .cornerRadius(2)
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartXSelection(value: $selectedDay)
            .frame(height: 48)
        }
    }
}
