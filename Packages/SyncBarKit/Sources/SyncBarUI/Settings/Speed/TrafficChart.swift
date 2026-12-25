import Charts
import SwiftUI
import SyncCore

/// Stacked bars, one per day: downloads below, uploads on top. The totals above it are its legend.
struct TrafficChart: View {
    var report: TrafficReport
    /// The day that is looked at. Its numbers come from the report, because today's go on changing.
    @State private var selected: TrafficReport.Day.ID?
    @FocusState private var isFocused: Bool
    @State private var plotHeight: CGFloat = 140

    private var selection: TrafficReport.Day? { report.days.first { $0.id == selected } }

    var body: some View {
        let top = Double(report.days.map(\.total).max() ?? 0)
        let ticks = ByteAxis.ticks(upTo: top)
        let limit = max(ticks.last ?? 1, 1)
        Chart(report.days) { day in
            bars(day, limit: limit)
        }
        .chartYScale(domain: 0...limit)
        .chartXScale(domain: domain)
        .chartYAxis {
            AxisMarks(position: .trailing, values: ticks) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color(nsColor: .separatorColor))
                AxisValueLabel { if let bytes = value.as(Double.self) { Text(verbatim: bytes == 0 ? "0" : Format.bytes(Int64(bytes))).monospacedDigit() } }
            }
        }
        .chartXAxis {
            AxisMarks(values: weeks) { value in
                AxisValueLabel(anchor: .topLeading) { if let date = value.as(Date.self) { Text(date, format: .dateTime.month(.abbreviated).day()) } }
            }
            // Ends with the last bar, where a date would be cut off.
            AxisMarks(values: [domain.upperBound]) { _ in
                AxisValueLabel(anchor: .topTrailing) { Text("Today") }
            }
        }
        .chartLegend(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                let plot = proxy.plotFrame.map { geometry[$0] } ?? .zero
                hoverLayer(proxy, plot)
                if let selection, let x = proxy.position(forX: selection.date.addingTimeInterval(43_200)) {
                    DayReadout(day: selection).modifier(AnchoredReadout(x: plot.minX + x, bounds: plot.minX...plot.maxX))
                }
            }
            .onChange(of: proxy.plotSize.height, initial: true) { plotHeight = max(1, proxy.plotSize.height) }
        }
        // For the arrow keys. Like a button, it only takes part for people who reach everything with the keyboard.
        .focusable(interactions: .activate)
        .focused($isFocused)
        .onMoveCommand(perform: move)
        .onExitCommand { selected = nil }
        .onChange(of: isFocused) { if !isFocused { selected = nil } }
        .accessibilityLabel("Traffic per day")
    }

    @ChartContentBuilder private func bars(_ day: TrafficReport.Day, limit: Double) -> some ChartContent {
        let isDimmed = selected != nil && selected != day.id
        // Two points of nothing between the parts separate them better than an outline would.
        let gap = day.download > 0 && day.upload > 0 ? limit * 2 / plotHeight : 0
        let split = Double(day.download)
        let end = Double(day.total) + gap
        let radius: CGFloat = 3
        let date = Text(day.date, format: .dateTime.month(.wide).day()), amounts = Text("\(Format.bytes(day.download)) downloaded, \(Format.bytes(day.upload)) uploaded")
        if day.download > 0 {
            BarMark(x: .value("Day", day.date, unit: .day), yStart: .value("Start", 0), yEnd: .value("Downloaded", split), width: .ratio(0.62))
                .foregroundStyle(Palette.download)
                .clipShape(.rect(topLeadingRadius: day.upload > 0 ? 0 : radius, topTrailingRadius: day.upload > 0 ? 0 : radius))
                .opacity(isDimmed ? 0.35 : 1)
                .accessibilityLabel(date)
                .accessibilityValue(amounts)
        }
        if day.upload > 0 {
            BarMark(x: .value("Day", day.date, unit: .day), yStart: .value("Start", split + gap), yEnd: .value("Uploaded", end), width: .ratio(0.62))
                .foregroundStyle(Palette.upload)
                .clipShape(.rect(topLeadingRadius: radius, topTrailingRadius: radius))
                .opacity(isDimmed ? 0.35 : 1)
                .accessibilityLabel(date)
                .accessibilityValue(amounts)
                .accessibilityHidden(day.download > 0)
        }
    }

    private var domain: ClosedRange<Date> {
        guard let first = report.days.first?.date, let last = report.days.last?.date else { return .now ... .now }
        return first...last.addingTimeInterval(86_400)
    }

    /// One label a week, counted back from today, which has its own.
    private var weeks: [Date] { report.days.reversed().enumerated().filter { $0.offset > 0 && $0.offset % 7 == 0 }.map(\.element.date) }

    private func hoverLayer(_ proxy: ChartProxy, _ plot: CGRect) -> some View {
        Rectangle().fill(.clear).contentShape(.rect).onContinuousHover { phase in
            switch phase {
            case .active(let point):
                let date: Date? = proxy.value(atX: point.x - plot.minX)
                selected = date.flatMap { report.day(nearest: $0) }?.id
            case .ended: selected = nil
            }
        }
    }

    private func move(_ direction: MoveCommandDirection) {
        let index = report.days.firstIndex { $0.id == selected }
        switch direction {
        case .left: selected = report.days[max(0, (index ?? report.days.count) - 1)].id
        case .right: selected = report.days[min(report.days.count - 1, (index ?? report.days.count - 2) + 1)].id
        default: break
        }
    }
}

/// Round numbers for an axis in bytes: 0, 2 GB, 4 GB and so on.
nonisolated enum ByteAxis {
    static func ticks(upTo top: Double, count: Int = 3) -> [Double] {
        guard top > 0 else { return [0] }
        let rough = top / Double(count)
        let magnitude = pow(10, floor(log10(rough)))
        let step = [1, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= rough } ?? rough
        return stride(from: 0, through: (top / step).rounded(.up) * step, by: step).map { $0 }
    }
}

private struct DayReadout: View {
    var day: TrafficReport.Day

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(day.date, format: .dateTime.weekday(.wide).month(.wide).day()).font(.caption).foregroundStyle(.secondary)
            line(Palette.download, day.download, "downloaded")
            line(Palette.upload, day.upload, "uploaded")
        }
        .fixedSize()
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: .rect(cornerRadius: 9, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(.separator, lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.14), radius: 7, y: 2)
        .accessibilityHidden(true)
    }

    private func line(_ color: Color, _ bytes: Int64, _ label: LocalizedStringKey) -> some View {
        HStack(spacing: 6) {
            Capsule().fill(color).frame(width: 10, height: 3)
            Text(verbatim: Format.bytes(bytes)).fontWeight(.semibold).monospacedDigit()
            Text(label).foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }
}

/// Centres the readout over its bar and keeps it inside the chart.
private struct AnchoredReadout: ViewModifier {
    var x: CGFloat
    /// The plot without its axis labels, which stay readable.
    var bounds: ClosedRange<CGFloat>
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
            .offset(x: max(bounds.lowerBound, min(x - width / 2, bounds.upperBound - width)), y: -4)
            .opacity(width > 0 ? 1 : 0)
            .allowsHitTesting(false)
    }
}
