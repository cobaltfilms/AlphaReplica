import SwiftUI
import Charts
import ReplicaEngine
import ReplicaTape

/// A tape session's speed over time: written (orange), then read back (green), each pass's average
/// as a dashed line, a tick where the next item starts, and the moments the drive stood still
/// shaded — what makes a session slow is visible at a glance.
struct SessionChart: View {
    let s: TapeSessionProgress
    /// A finished session: no "now".
    var live = true
    var height: CGFloat = 92

    private struct Stall: Identifiable { let id: Int; let from: Double; let to: Double }
    private struct Start: Identifiable { let id: Int; let at: Double; let item: Int; let readingBack: Bool }

    var body: some View {
        let points = s.history
        let write = s.stats(readingBack: false), back = s.stats(readingBack: true)
        let top = max((points.map(\.bytesPerSecond).max() ?? 0) * 1.3, 60e6) / 1e6
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 14) {
                if live, let r = s.rate { figure("now", mbps(r), Theme.t1) }
                if let w = write { passFigure("written", w, Theme.lto) }
                if let b = back { passFigure("read back", b, Theme.ok) }
                Spacer()
                if let last = points.last { Text(Self.clock(last.seconds)).foregroundStyle(Theme.t3) }
            }
            .font(Theme.mono(10))
            if points.count < 2 {
                Text("Measuring the speed…").font(Theme.ui(10.5)).foregroundStyle(Theme.t3)
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .center)
            } else {
                Chart {
                    ForEach(stalls(points, write: write, back: back)) { st in
                        RectangleMark(xStart: .value("from", st.from), xEnd: .value("to", st.to), yStart: .value("0", 0), yEnd: .value("top", top))
                            .foregroundStyle(Theme.warn.opacity(0.22))
                    }
                    ForEach(starts(points)) { st in
                        RuleMark(x: .value("item", st.at))
                            .foregroundStyle(Theme.t3.opacity(0.45))
                            .lineStyle(StrokeStyle(lineWidth: 0.6, dash: [2, 3]))
                        if s.items.count <= 30 {
                            PointMark(x: .value("item", st.at), y: .value("label", top * 0.93))
                                .symbolSize(0)
                                .annotation(position: .trailing, alignment: .center, spacing: 2) {
                                    Text("\(st.item)").font(Theme.mono(8)).foregroundStyle(st.readingBack ? Theme.ok : Theme.t3)
                                }
                        }
                    }
                    ForEach(Array(points.enumerated()), id: \.offset) { _, p in
                        AreaMark(x: .value("time", p.seconds), y: .value("MB/s", p.bytesPerSecond / 1e6),
                                 series: .value("pass", p.readingBack ? "read back" : "written"))
                            .foregroundStyle(LinearGradient(colors: [color(p).opacity(0.38), color(p).opacity(0.04)], startPoint: .top, endPoint: .bottom))
                        LineMark(x: .value("time", p.seconds), y: .value("MB/s", p.bytesPerSecond / 1e6),
                                 series: .value("pass", p.readingBack ? "read back" : "written"))
                            .foregroundStyle(color(p))
                            .lineStyle(StrokeStyle(lineWidth: 1.2))
                    }
                    if let w = write {
                        RuleMark(y: .value("average written", w.average / 1e6))
                            .foregroundStyle(Theme.lto.opacity(0.7)).lineStyle(StrokeStyle(lineWidth: 0.8, dash: [4, 3]))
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
                        AxisValueLabel { if let t = v.as(Double.self) { Text(Self.clock(t)).font(Theme.mono(8.5)).foregroundStyle(Theme.t3) } }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { v in
                        AxisGridLine().foregroundStyle(Theme.hairline)
                        AxisValueLabel { if let m = v.as(Double.self) { Text("\(Int(m))").font(Theme.mono(8.5)).foregroundStyle(Theme.t3) } }
                    }
                }
                .chartLegend(.hidden)
                .frame(height: height)
                .help("MB/s over the session. Orange: written; green: read back from the tape. Dashed: each pass's average. "
                      + "Ticks: the next item starts. Shaded: the drive stood still (mounting, positioning, a slow source).")
            }
        }
    }

    private func color(_ p: TapeSessionProgress.RatePoint) -> Color { p.readingBack ? Theme.ok : Theme.lto }

    private func figure(_ label: String, _ value: String, _ c: Color) -> some View {
        HStack(spacing: 4) { Text(label).foregroundStyle(Theme.t3); Text(value).foregroundStyle(c) }
    }

    private func passFigure(_ label: String, _ st: TapeSessionProgress.PassStats, _ c: Color) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(Theme.t3)
            Text("\(mbps(st.average)) avg").foregroundStyle(c)
            Text("· peak \(Int(st.peak / 1e6))").foregroundStyle(Theme.t3)
            if st.stalled >= 4 { Text("· idle \(Self.clock(st.stalled))").foregroundStyle(Theme.warn) }
        }
    }

    private func mbps(_ bytesPerSecond: Double) -> String { "\(Int((bytesPerSecond / 1e6).rounded())) MB/s" }

    /// Runs of points under a tenth of their pass's average.
    private func stalls(_ points: [TapeSessionProgress.RatePoint], write: TapeSessionProgress.PassStats?,
                        back: TapeSessionProgress.PassStats?) -> [Stall] {
        var out: [Stall] = []
        var prev = 0.0
        for p in points {
            defer { prev = p.seconds }
            guard let avg = (p.readingBack ? back : write)?.average, p.bytesPerSecond < avg * 0.1 else { continue }
            if let last = out.last, abs(last.to - prev) < 0.01 { out[out.count - 1] = Stall(id: last.id, from: last.from, to: p.seconds) }
            else { out.append(Stall(id: out.count, from: prev, to: p.seconds)) }
        }
        return out
    }

    /// Where each item (and the read-back pass) starts.
    private func starts(_ points: [TapeSessionProgress.RatePoint]) -> [Start] {
        var out: [Start] = []
        var prev: TapeSessionProgress.RatePoint?
        var prevEnd = 0.0
        for p in points {
            if let q = prev, p.item > 0, p.item != q.item || p.readingBack != q.readingBack {
                out.append(Start(id: out.count, at: prevEnd, item: p.item, readingBack: p.readingBack))
            }
            prevEnd = p.seconds
            prev = p
        }
        return out
    }

    static func clock(_ seconds: Double) -> String {
        let t = Int(seconds.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}
