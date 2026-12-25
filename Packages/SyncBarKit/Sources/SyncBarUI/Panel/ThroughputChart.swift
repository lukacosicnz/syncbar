import SwiftUI
import SyncCore

/// Two minutes of traffic: downloads above the line, uploads below it.
///
/// Both use the same scale, so their sizes can be compared. The line in the middle moves to give each
/// direction the room it needs.
struct ThroughputChart: View {
    var samples: [RateSample]
    @Binding var inspected: RateSample?
    @Environment(AppModel.self) private var model
    @Environment(PanelPresentation.self) private var presentation: PanelPresentation?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let window: TimeInterval = 118
    /// The right edge trails real time a little, so the newest piece slides in instead of popping up.
    private static let lag: TimeInterval = 1.1

    var body: some View {
        let series = Self.smoothed(samples)
        let scale = ChartScale(series)
        GeometryReader { proxy in
            RateCurves(series: series, scale: scale, lag: reduceMotion ? nil : Self.lag, isVisible: presentation?.isShown != false)
                .overlay {
                    if let inspected {
                        // The curves slide by themselves. This only has to keep up with them.
                        TimelineView(.animation(minimumInterval: 1 / 10, paused: reduceMotion)) { context in
                            crosshair(inspected, scale, edge(of: series, at: context.date), proxy.size)
                        }
                    }
                }
                .clipped()
                .contentShape(.rect)
                .onContinuousHover { phase in
                    switch phase {
                    // Not while the panel is fading out.
                    case .active(let point) where presentation?.isShown != false: inspected = sample(at: point.x, in: series, width: proxy.size.width)
                    default: inspected = nil
                    }
                }
        }
        // A panel that closes below the pointer doesn't say that the pointer is gone. The mark would go on moving in there.
        .onChange(of: presentation?.isShown) { inspected = nil }
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("Transfer speed over the last two minutes")
        .accessibilityValue("Highest download \(rate(series.map(\.download).max())), highest upload \(rate(series.map(\.upload).max()))")
    }

    private func rate(_ value: Double?) -> String { Format.rate(value ?? 0, inBits: model.settings.showsSpeedInBits) }

    /// The time at the right edge.
    private func edge(of series: [RateSample], at now: Date) -> Date { reduceMotion ? series.last?.time ?? now : now.addingTimeInterval(-Self.lag) }

    private func crosshair(_ sample: RateSample, _ scale: ChartScale, _ edge: Date, _ size: CGSize) -> some View {
        let x = size.width * (1 - edge.timeIntervalSince(sample.time) / Self.window)
        let base = size.height * scale.baseline
        return ZStack {
            Rectangle().fill(.primary.opacity(0.35)).frame(width: 1, height: size.height).position(x: x, y: size.height / 2)
            marker(Palette.download).position(x: x, y: base - size.height * scale.height(sample.download))
            marker(Palette.upload).position(x: x, y: base + size.height * scale.height(sample.upload))
        }
        .allowsHitTesting(false)
    }

    private func marker(_ color: Color) -> some View {
        Circle().fill(color).frame(width: 7, height: 7).overlay { Circle().stroke(.background, lineWidth: 1.5) }
    }

    private func sample(at x: CGFloat, in series: [RateSample], width: CGFloat) -> RateSample? {
        guard width > 0 else { return nil }
        let time = edge(of: series, at: .now).addingTimeInterval(-Self.window * (1 - x / width))
        return series.min { abs($0.time.timeIntervalSince(time)) < abs($1.time.timeIntervalSince(time)) }
    }

    /// Syncthing counts whole blocks, which arrive in bursts. Averaging neighbours shows the speed rather than
    /// the bursts.
    static func smoothed(_ samples: [RateSample]) -> [RateSample] {
        samples.indices.map { index in
            let near = samples[max(0, index - 1)...min(samples.count - 1, index + 1)]
            return RateSample(time: samples[index].time, download: near.map(\.download).reduce(0, +) / Double(near.count), upload: near.map(\.upload).reduce(0, +) / Double(near.count))
        }
    }
}

/// How many bytes per second fit where.
nonisolated struct ChartScale: Equatable {
    /// Position of the zero line, from the top, 0…1.
    var baseline: Double
    /// Share of the height one byte per second takes up.
    var perByte: Double

    /// Neither direction ever gets less than this, so an idle one still reads as a line of its own.
    private static let minimumShare = 0.14

    init(_ samples: [RateSample]) {
        let down = samples.map(\.download).max() ?? 0, up = samples.map(\.upload).max() ?? 0
        // Without a floor, a trickle would fill the chart like a gigabit.
        let total = max(down + up, 60_000)
        let share = min(1 - Self.minimumShare, max(Self.minimumShare, (down + (total - down - up) / 2) / total))
        baseline = share
        perByte = 0.94 * min(down > 0 ? share / down : .infinity, up > 0 ? (1 - share) / up : .infinity, 1 / total)
    }

    func height(_ value: Double) -> Double { value * perByte }
}

/// A smooth line through the samples that never swings beyond them.
nonisolated struct RateCurve {
    struct Point: Equatable {
        /// 0 at the right edge, 1 at the left.
        var age: Double
        var value: Double
    }
    enum Direction { case up, down }

    var points: [Point]
    var direction: Direction
    var scale: ChartScale
    var isClosed: Bool

    func path(in rect: CGRect) -> CGPath {
        let base = rect.minY + rect.height * scale.baseline
        let sign: Double = direction == .up ? -1 : 1
        let spots = points.map { CGPoint(x: rect.maxX - rect.width * $0.age, y: base + sign * rect.height * scale.height($0.value)) }
        guard let first = spots.first, let last = spots.last, spots.count > 1 else { return CGMutablePath() }

        let path = CGMutablePath()
        if isClosed {
            path.move(to: CGPoint(x: first.x, y: base))
            path.addLine(to: first)
        } else {
            path.move(to: first)
        }
        let slopes = Self.slopes(spots)
        for index in 1..<spots.count {
            let (a, b) = (spots[index - 1], spots[index])
            let third = (b.x - a.x) / 3
            path.addCurve(to: b, control1: CGPoint(x: a.x + third, y: a.y + slopes[index - 1] * third), control2: CGPoint(x: b.x - third, y: b.y - slopes[index] * third))
        }
        if isClosed {
            path.addLine(to: CGPoint(x: last.x, y: base))
            path.closeSubpath()
        }
        return path
    }

    /// Monotone cubic interpolation (Fritsch–Carlson).
    private static func slopes(_ p: [CGPoint]) -> [CGFloat] {
        let secants = (1..<p.count).map { p[$0].x > p[$0 - 1].x ? (p[$0].y - p[$0 - 1].y) / (p[$0].x - p[$0 - 1].x) : 0 }
        return p.indices.map { index in
            if index == 0 { return secants[0] }
            if index == p.count - 1 { return secants[index - 1] }
            let (left, right) = (secants[index - 1], secants[index])
            guard left * right > 0 else { return 0 }
            return 2 * left * right / (left + right)
        }
    }
}
