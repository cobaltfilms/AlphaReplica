import SwiftUI
import Charts
import ReplicaEngine

/// Every copy running at once in OFFLOAD or COPY, together: copied (read from the sources) and read
/// back from the destinations, each pass's average dashed, a tick where a copy starts, and what the
/// destinations were measured to take — the TAPE session chart, for a batch (Paul, 2026-12-09).
struct TransfersChart: View {
    let h: ThroughputHistory
    var live = true
    var height: CGFloat = 92

    private struct Mark: Identifiable { let id: Int; let at: Double; let label: String }

    var body: some View {
        let points = h.points
        let copy = h.stats(readingBack: false), back = h.stats(readingBack: true)
        let peak = points.map { max($0.copying, $0.readingBack, $0.total) }.max() ?? 0
        // The scale follows the copies, not what the destinations were measured to take: 4.5 GB/s of
        // drives under a copy at 1 GB/s flattened it at the bottom (Paul, 2026-12-17). The measured
        // line is drawn only when it is within the copies' range; else its figure is written in the corner.
        let top = max(peak * 1.15, 60e6) / 1e6
        let capacity = h.capacity.flatMap { $0 / 1e6 <= top ? $0 : nil }
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 14) {
                if live, let r = h.rate { figure("now", mbps(r), Theme.t1) }
                if let c = copy { passFigure("copied", c, Theme.accent) }
                if let b = back { passFigure("read back", b, Theme.ok) }
                if h.mostAtOnce > 1 { figure("at once", "up to \(h.mostAtOnce)", Theme.t2) }
                Spacer()
                if let last = points.last { Text(SessionChart.clock(last.seconds)).foregroundStyle(Theme.t3) }
            }
            .font(Theme.mono(10))
            if points.count < 2 {
                Text("Measuring the speed…").font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .center)
            } else {
                Chart {
                    if let cap = capacity {
                        RuleMark(y: .value("measured", cap / 1e6))
                            .foregroundStyle(Theme.t3.opacity(0.55)).lineStyle(StrokeStyle(lineWidth: 0.8, dash: [1, 3]))
                            .annotation(position: .top, alignment: .trailing, spacing: 1) {
                                Text("destinations \(Int(cap / 1e6))").font(Theme.mono(8)).foregroundStyle(Theme.t3)
                            }
                    }
                    ForEach(marks) { m in
                        RuleMark(x: .value("start", m.at))
                            .foregroundStyle(Theme.t3.opacity(0.45))
                            .lineStyle(StrokeStyle(lineWidth: 0.6, dash: [2, 3]))
                        if marks.count <= 16 {
                            PointMark(x: .value("start", m.at), y: .value("label", top * 0.93))
                                .symbolSize(0)
                                .annotation(position: .trailing, alignment: .center, spacing: 2) {
                                    Text(m.label).font(Theme.mono(8)).foregroundStyle(Theme.t3).lineLimit(1)
                                }
                        }
                    }
                    ForEach(Array(points.enumerated()), id: \.offset) { _, p in
                        AreaMark(x: .value("time", p.seconds), y: .value("MB/s", p.copying / 1e6), series: .value("pass", "copied"))
                            .foregroundStyle(LinearGradient(colors: [Theme.accent.opacity(0.38), Theme.accent.opacity(0.04)], startPoint: .top, endPoint: .bottom))
                        LineMark(x: .value("time", p.seconds), y: .value("MB/s", p.copying / 1e6), series: .value("pass", "copied"))
                            .foregroundStyle(Theme.accent).lineStyle(StrokeStyle(lineWidth: 1.2))
                    }
                    if back != nil {
                        ForEach(Array(points.enumerated()), id: \.offset) { _, p in
                            LineMark(x: .value("time", p.seconds), y: .value("MB/s", p.readingBack / 1e6), series: .value("pass", "read back"))
                                .foregroundStyle(Theme.ok).lineStyle(StrokeStyle(lineWidth: 1.2))
                        }
                    }
                    if let c = copy {
                        RuleMark(y: .value("average copied", c.average / 1e6))
                            .foregroundStyle(Theme.accent.opacity(0.7)).lineStyle(StrokeStyle(lineWidth: 0.8, dash: [4, 3]))
                    }
                    if let b = back {
                        RuleMark(y: .value("average read back", b.average / 1e6))
                            .foregroundStyle(Theme.ok.opacity(0.7)).lineStyle(StrokeStyle(lineWidth: 0.8, dash: [4, 3]))
                    }
                }
                .chartXScale(domain: 0...max(points.last?.seconds ?? 1, 1))
                .chartYScale(domain: 0...top)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 6)) { v in
                        AxisGridLine().foregroundStyle(Theme.hairline)
                        AxisValueLabel { if let t = v.as(Double.self) { Text(SessionChart.clock(t)).font(Theme.mono(8.5)).foregroundStyle(Theme.t3) } }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { v in
                        AxisGridLine().foregroundStyle(Theme.hairline)
                        AxisValueLabel { if let m = v.as(Double.self) { Text("\(Int(m))").font(Theme.mono(8.5)).foregroundStyle(Theme.t3) } }
                    }
                }
                .chartLegend(.hidden)
                .overlay(alignment: .topTrailing) {
                    if let cap = h.capacity, capacity == nil {
                        Text("destinations \(Int(cap / 1e6)) ↑").font(Theme.mono(8)).foregroundStyle(Theme.t3)
                            .help("What the destinations took when they were measured: above the copies' scale.")
                    }
                }
                .frame(height: height)
                .help("MB/s of every copy together. Violet: copied from the sources; green: read back from the destinations. "
                      + "Dashed: each one's average. Ticks: a copy starts. Dotted: what the destinations took when they were measured.")
            }
        }
    }

    /// Copies that started together (within a hundredth of the chart) share one tick: "A012_SXS +1".
    private var marks: [Mark] {
        let span = max(h.points.last?.seconds ?? 1, 1)
        var out: [(at: Double, labels: [String])] = []
        for s in h.starts {
            if let last = out.last, s.seconds - last.at < span / 100 { out[out.count - 1].labels.append(s.label) }
            else { out.append((s.seconds, [s.label])) }
        }
        return out.enumerated().map { i, m in
            Mark(id: i, at: m.at, label: m.labels[0] + (m.labels.count > 1 ? " +\(m.labels.count - 1)" : ""))
        }
    }

    private func figure(_ label: String, _ value: String, _ c: Color) -> some View {
        HStack(spacing: 4) { Text(label).foregroundStyle(Theme.t3); Text(value).foregroundStyle(c) }
    }

    private func passFigure(_ label: String, _ st: ThroughputHistory.Stats, _ c: Color) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(Theme.t3)
            Text("\(mbps(st.average)) avg").foregroundStyle(c)
            Text("· peak \(Int(st.peak / 1e6))").foregroundStyle(Theme.t3)
        }
    }

    private func mbps(_ bytesPerSecond: Double) -> String { "\(Int((bytesPerSecond / 1e6).rounded())) MB/s" }
}

/// Above the transfers of a tab: how many copies run at once, what the speed check found, and the
/// chart, which can be hidden (remembered).
struct ThroughputStrip: View {
    @EnvironmentObject var model: OffloadModel
    let mode: SourceMode
    @AppStorage("showTransfersChart") private var showChart = true

    var body: some View {
        let h = model.throughput[mode] ?? ThroughputHistory()
        let running = model.jobs(in: mode).filter { $0.state == .running && !$0.spec.destinations.isEmpty }.count
        if !h.isEmpty || model.speedCheck != nil && model.jobs(in: mode).contains(where: \.isActive) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text(atOnce(running)).foregroundStyle(Theme.t2)
                    if let s = [model.tuning, model.speedCheck].compactMap({ $0 }).first {
                        let all = [model.tuning, model.speedCheck.map { "speed check: " + $0 }].compactMap { $0 }.joined(separator: "\n")
                        Text(s).foregroundStyle(Theme.t3).lineLimit(1).truncationMode(.tail).help(all)
                    }
                    Spacer()
                    if !h.isEmpty {
                        Button(showChart ? "Hide speed chart ▾" : "Show speed chart ▸") { showChart.toggle() }
                            .buttonStyle(.plain).foregroundStyle(Theme.t2)
                    }
                }
                .font(Theme.ui(10.5))
                if showChart && !h.isEmpty { TransfersChart(h: h, live: running > 0) }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Theme.b2)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.line).frame(height: 1) }
        }
    }

    private func atOnce(_ running: Int) -> String {
        let n = model.settings.copiesAtOnce
        let how = n == 0 ? "automatic, adjusted from what they do" : n == 1 ? "one after the other" : "up to \(n)"
        return running == 0 ? "Copies at once: \(how)" : "\(running) cop\(running == 1 ? "y" : "ies") at once · \(how)"
    }
}
