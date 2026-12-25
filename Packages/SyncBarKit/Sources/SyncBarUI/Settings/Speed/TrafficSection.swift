import SwiftUI
import SyncCore

/// How much was transferred: totals that double as the chart's legend, and a month of days.
struct TrafficSection: View {
    @Environment(AppModel.self) private var model
    @State private var history: [TrafficDay]?
    @State private var showsTable = false

    private static let days = 30

    var body: some View {
        let report = TrafficReport(history: history ?? [], today: model.snapshot.trafficToday, count: Self.days)
        Section {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    TrafficTotals(report: report)
                    Spacer(minLength: 12)
                    Picker("Show as", selection: $showsTable) {
                        Label("Chart", systemImage: "chart.bar.fill").tag(false)
                        Label("Table", systemImage: "tablecells").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelStyle(.iconOnly)
                    .labelsHidden()
                    .fixedSize()
                }
                Group {
                    if history != nil, report.isEmpty {
                        Text("Nothing has been transferred in the last \(Self.days) days.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if showsTable {
                        TrafficTable(report: report)
                    } else {
                        TrafficChart(report: report)
                    }
                }
                .frame(height: 168)
                // Holds its place while the history is read, so nothing jumps.
                .opacity(history == nil ? 0 : 1)
            }
            .padding(.vertical, 6)
        }
        .animation(.smooth(duration: 0.25), value: history == nil)
        .task { history = await model.service.trafficHistory(days: Self.days) }
    }
}

private struct TrafficTotals: View {
    var report: TrafficReport

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 22, verticalSpacing: 4) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                Text("Today").gridColumnAlignment(.trailing)
                Text("Last \(report.days.count) days").gridColumnAlignment(.trailing)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            row("Downloaded", Palette.download, today: report.days.last?.download ?? 0, all: report.download)
            row("Uploaded", Palette.upload, today: report.days.last?.upload ?? 0, all: report.upload)
        }
    }

    private func row(_ title: LocalizedStringKey, _ color: Color, today: Int64, all: Int64) -> some View {
        GridRow {
            HStack(spacing: 7) {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(color).frame(width: 10, height: 10).accessibilityHidden(true)
                Text(title)
            }
            Text(verbatim: Format.bytes(today))
            Text(verbatim: Format.bytes(all))
        }
        .monospacedDigit()
        .contentTransition(.numericText())
    }
}

/// The same numbers for reading rather than looking.
private struct TrafficTable: View {
    var report: TrafficReport

    var body: some View {
        Table(report.days.reversed()) {
            TableColumn("Day") { Text($0.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day()) }
            TableColumn("Downloaded") { Text(verbatim: Format.bytes($0.download)).monospacedDigit() }.alignment(.trailing)
            TableColumn("Uploaded") { Text(verbatim: Format.bytes($0.upload)).monospacedDigit() }.alignment(.trailing)
            TableColumn("Total") { Text(verbatim: Format.bytes($0.total)).monospacedDigit() }.alignment(.trailing)
        }
        .tableStyle(.inset)
        .scrollContentBackground(.hidden)
    }
}
