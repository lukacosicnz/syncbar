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
                Group { if let progress { LiquidEmblem(level: progress) } else { BobbingEmblem() } }.transition(swap)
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
}

/// Both halves as a single shape, so one gradient runs across them.
nonisolated struct TwinShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = HalfDisc(side: .mac).path(in: rect)
        path.addPath(HalfDisc(side: .server).path(in: rect))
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
