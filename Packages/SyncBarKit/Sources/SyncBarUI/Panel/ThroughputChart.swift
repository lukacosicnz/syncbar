import SwiftUI
import SyncCore

/// Two minutes of traffic: downloads above the line, uploads below it.
///
/// Both use the same scale, so their sizes can be compared. The line in the middle moves to give each
/// direction the room it needs.
struct ThroughputChart: View {
    var samples: [RateSample]
    @Binding var inspected: RateSample?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let window: TimeInterval = 118
    /// The right edge trails real time a little, so the newest piece slides in instead of popping up.
    private static let lag: TimeInterval = 1.1

    var body: some View {
        let series = Self.smoothed(samples)
        let scale = ChartScale(series)
        GeometryReader { proxy in
            TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { context in
                let edge = reduceMotion ? series.last?.time ?? context.date : context.date.addingTimeInterval(-Self.lag)
                ZStack(alignment: .topLeading) {
                    Baseline(share: scale.baseline).stroke(.primary.opacity(0.2), lineWidth: 1)
                    band(series, \.download, .up, Palette.download, scale, edge)
                    band(series, \.upload, .down, Palette.upload, scale, edge)
                    if let inspected { crosshair(inspected, scale, edge, proxy.size) }
                }
                .clipped()
            }
            .contentShape(.rect)
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): inspected = Self.sample(at: point.x, in: series, width: proxy.size.width)
                case .ended: inspected = nil
                }
            }
        }
        .animation(.smooth(duration: 0.6), value: scale)
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("Transfer speed over the last two minutes")
        .accessibilityValue("Highest download \(Format.rate(series.map(\.download).max() ?? 0)), highest upload \(Format.rate(series.map(\.upload).max() ?? 0))")
    }

    @ViewBuilder private func band(_ series: [RateSample], _ value: KeyPath<RateSample, Double>, _ direction: RateCurve.Direction, _ color: Color, _ scale: ChartScale, _ edge: Date) -> some View {
        let points = series.map { RateCurve.Point(age: edge.timeIntervalSince($0.time) / Self.window, value: $0[keyPath: value]) }
        RateCurve(points: points, direction: direction, scale: scale, isClosed: true)
            .fill(LinearGradient(colors: [color.opacity(0.30), color.opacity(0.04)], startPoint: direction == .up ? .top : .bottom, endPoint: direction == .up ? .bottom : .top))
        // Nothing moving means no line, just the zero line that both directions share.
        RateCurve(points: points, direction: direction, scale: scale, isClosed: false)
            .stroke(color, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
            .clipShape(Half(share: scale.baseline, direction: direction))
    }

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

    private static func sample(at x: CGFloat, in series: [RateSample], width: CGFloat) -> RateSample? {
        guard width > 0 else { return nil }
        let time = Date.now.addingTimeInterval(-lag - window * (1 - x / width))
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

private nonisolated struct Baseline: Shape {
    var share: Double
    var animatableData: Double {
        get { share }
        set { share = newValue }
    }
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY + rect.height * share))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + rect.height * share))
        }
    }
}

/// One side of the zero line, leaving out the line itself.
private nonisolated struct Half: Shape {
    var share: Double
    var direction: RateCurve.Direction
    var animatableData: Double {
        get { share }
        set { share = newValue }
    }
    func path(in rect: CGRect) -> Path {
        let base = rect.minY + rect.height * share
        return Path(direction == .up ? CGRect(x: rect.minX, y: rect.minY - 2, width: rect.width, height: max(0, base - rect.minY + 1))
            : CGRect(x: rect.minX, y: base + 1, width: rect.width, height: max(0, rect.maxY - base + 1)))
    }
}

/// A smooth line through the samples that never swings beyond them.
nonisolated struct RateCurve: Shape {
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

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(scale.baseline, scale.perByte * 1e6) }
        set { (scale.baseline, scale.perByte) = (newValue.first, newValue.second / 1e6) }
    }

    func path(in rect: CGRect) -> Path {
        let base = rect.minY + rect.height * scale.baseline
        let sign: Double = direction == .up ? -1 : 1
        let spots = points.map { CGPoint(x: rect.maxX - rect.width * $0.age, y: base + sign * rect.height * scale.height($0.value)) }
        guard let first = spots.first, let last = spots.last, spots.count > 1 else { return Path() }

        var path = Path()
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
