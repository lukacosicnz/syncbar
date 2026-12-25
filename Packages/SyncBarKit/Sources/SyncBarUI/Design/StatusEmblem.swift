import SwiftUI
import SyncCore

/// The mark in colour, showing the current status. Purely decorative for VoiceOver: the headline next
/// to it says the same thing in words.
struct StatusEmblem: View {
    enum Look: Equatable {
        case inSync
        /// Filling up; `nil` while the amount of work isn't known yet.
        case working(Double?)
        case paused
        case serverMissing
        case off
        case alert(StatusTone)
    }

    var look: Look
    var size: CGFloat = 46

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(look: Look, size: CGFloat = 46) {
        self.look = look
        self.size = size
    }

    init(snapshot: SyncSnapshot, size: CGFloat = 46) {
        self.init(look: Look(snapshot), size: size)
    }

    var body: some View {
        ZStack {
            switch look {
            case .inSync:
                halves.foregroundStyle(Palette.inSync).transition(swap)
            case .working(let progress):
                working(progress).transition(swap)
            case .paused:
                ZStack { PauseBar(side: .mac); PauseBar(side: .server) }.foregroundStyle(.secondary).transition(swap)
            case .serverMissing:
                ZStack {
                    HalfDisc(side: .mac).foregroundStyle(Palette.mac)
                    outline(.server).foregroundStyle(.tertiary)
                }.transition(swap)
            case .off:
                ZStack { outline(.mac); outline(.server) }.foregroundStyle(.tertiary).transition(swap)
            case .alert(let tone):
                ZStack { HalfDisc(side: .mac); ExclamationMark() }.foregroundStyle(tone.color).transition(swap)
            }
        }
        .frame(width: size, height: size)
        .animation(.smooth(duration: 0.35), value: look.kind)
        .accessibilityHidden(true)
    }

    private var swap: AnyTransition { reduceMotion ? .opacity : .scale(scale: 0.8).combined(with: .opacity) }
    private var halves: some View { TwinShape() }

    private func outline(_ side: TwinGeometry.Side) -> some View {
        HalfDisc(side: side).stroke(style: StrokeStyle(lineWidth: max(1.5, size * 0.045), lineJoin: .round)).padding(size * 0.025)
    }

    /// Progress rises like a liquid in both halves. Without a known amount the halves take turns bobbing.
    @ViewBuilder private func working(_ progress: Double?) -> some View {
        if let progress {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                let phase = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate * 2.4
                ZStack {
                    TwinShape().foregroundStyle(.primary.opacity(0.1))
                    LiquidFill(level: progress, phase: phase, wave: reduceMotion ? 0 : 0.028).fill(Palette.mac).mask { HalfDisc(side: .mac) }
                    LiquidFill(level: progress, phase: phase + 1.9, wave: reduceMotion ? 0 : 0.028).fill(Palette.server).mask { HalfDisc(side: .server) }
                }
            }
            .animation(.smooth(duration: 0.8), value: progress)
        } else {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { context in
                let shift = reduceMotion ? 0 : sin(context.date.timeIntervalSinceReferenceDate * 3.2) * size * 0.06
                ZStack {
                    HalfDisc(side: .mac).foregroundStyle(Palette.mac).offset(y: shift)
                    HalfDisc(side: .server).foregroundStyle(Palette.server).offset(y: -shift)
                }
                .scaleEffect(0.9)
            }
        }
    }
}

/// Both halves as a single shape, so one gradient runs across them.
nonisolated struct TwinShape: Shape {
    var gap: CGFloat = 0.1
    func path(in rect: CGRect) -> Path {
        var path = HalfDisc(side: .mac, gap: gap).path(in: rect)
        path.addPath(HalfDisc(side: .server, gap: gap).path(in: rect))
        return path
    }
}

private nonisolated struct LiquidFill: Shape {
    var level: Double
    var phase: Double
    /// Wave height as a share of the shape's height.
    var wave: Double

    var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    func path(in rect: CGRect) -> Path {
        // Never quite empty or full while work remains, so the state stays recognisable.
        let clamped = min(0.96, max(0.06, level))
        let surface = rect.maxY - rect.height * clamped
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        for step in 0...24 {
            let x = Double(step) / 24
            path.addLine(to: CGPoint(x: rect.minX + rect.width * x, y: surface + sin(x * .pi * 2.6 + phase) * rect.height * wave))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

extension StatusEmblem.Look {
    init(_ snapshot: SyncSnapshot) {
        switch snapshot.status {
        case .upToDate: self = .inSync
        case .syncing: self = .working(snapshot.transfer.progress)
        case .checking, .starting, .stopping, .connecting, .scanning: self = .working(nil)
        case .paused: self = .paused
        case .macOffline, .serverOffline, .waitingForApproval, .setUp(.server), .setUp(.folder): self = .serverMissing
        case .stopped, .setUp(.engine): self = .off
        case .attention, .engineFailed: self = .alert(snapshot.tone)
        }
    }

    /// Progress changes shouldn't run the swap animation.
    fileprivate var kind: Int {
        switch self {
        case .inSync: 0
        case .working(let progress): progress == nil ? 1 : 2
        case .paused: 3
        case .serverMissing: 4
        case .off: 5
        case .alert(let tone): tone == .critical ? 6 : 7
        }
    }
}
