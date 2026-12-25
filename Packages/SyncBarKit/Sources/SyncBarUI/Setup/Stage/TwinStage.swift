import SwiftUI
import SyncCore

/// The two halves of the mark on their way to each other. Every finished step brings them closer; when
/// nothing is left between them they click together into one circle.
struct TwinStage: View {
    var scene: StageScene
    /// Height of the mark.
    var size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clicks = 0

    var body: some View {
        let geometry = StageGeometry(scene, size: size)
        ZStack {
            ForEach(StageScene.order) { step in
                StageDot(step: step, size: size * 0.05, isCurrent: scene.current == step, isBusy: scene.isBusy)
                    .opacity(scene.remaining.contains(step) ? 1 : 0)
                    .offset(x: geometry.position(of: step))
            }
            ClickRipple(size: size, clicks: clicks)
            half(.mac, reach: geometry.reach)
            half(.server, reach: geometry.reach)
        }
        // Without motion the scene dissolves into the next one instead of travelling there.
        .id(reduceMotion ? scene.remaining : [])
        .transition(.opacity)
        .animation(reduceMotion ? .easeInOut(duration: 0.25) : .spring(duration: 0.7, bounce: 0.22), value: Moment(scene: scene, size: size))
        .onChange(of: scene.isJoined) { _, isJoined in if isJoined { clicks += 1 } }
        .sensoryFeedback(.alignment, trigger: clicks)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Setup progress")
        .accessibilityValue(spokenProgress)
    }

    private struct Moment: Equatable {
        var scene: StageScene
        var size: CGFloat
    }

    private func half(_ side: TwinGeometry.Side, reach: CGFloat) -> some View {
        let shift = reach - size * StageGeometry.closedGap / 2
        let direction: CGFloat = side == .mac ? -1 : 1
        return StageHalf(side: side, fill: side == .mac ? 1 : scene.serverFill, isFilling: scene.isBusy, isJoined: scene.isJoined, level: scene.syncLevel)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "lock.fill")
                    .font(.system(size: size * 0.15, weight: .semibold))
                    .foregroundStyle(scene.serverFill > 0.6 ? AnyShapeStyle(.white.opacity(0.92)) : AnyShapeStyle(Palette.server.opacity(0.7)))
                    .offset(x: size * 0.23)
                    .opacity(side == .server && scene.isServerLocked ? 1 : 0)
                    .scaleEffect(side == .server && scene.isServerLocked ? 1 : 0.6, anchor: UnitPoint(x: 0.73, y: 0.5))
            }
            .overlay {
                Text(side == .mac ? scene.macName : scene.serverName)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                    .contentTransition(.opacity)
                    .frame(width: 170)
                    .offset(x: direction * size * 0.27, y: size / 2 + 15)
                    .opacity(scene.isJoined ? 0 : 1)
                    // There is no room for two names once the halves meet, so they leave before that.
                    .animation(scene.isJoined ? .easeOut(duration: 0.1) : .easeIn(duration: 0.25).delay(0.25), value: scene.isJoined)
            }
            .offset(x: direction * shift)
    }

    private var spokenProgress: Text {
        let left = scene.remaining.count
        if left == 0 { return Text("\(scene.macName) and \(scene.serverName) are connected") }
        return left == 1 ? Text("1 step left") : Text("\(left) steps left")
    }
}

/// One half of the mark, drawn large. Hollow until there is something to stand for, then it fills from the
/// bottom like the emblem does while syncing.
private struct StageHalf: View {
    var side: TwinGeometry.Side
    var fill: Double
    var isFilling: Bool
    var isJoined: Bool
    /// Progress of the first sync, shown once both halves are one.
    var level: Double?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var color: Color { side == .mac ? Palette.mac : Palette.server }
    private var shape: HalfDisc { HalfDisc(side: side) }
    private var shownFill: Double { isJoined ? level ?? 1 : fill }
    private var isFlowing: Bool { !reduceMotion && shownFill > 0 && shownFill < 1 && (isFilling || level != nil) }

    var body: some View {
        ZStack {
            shape.fill(color.opacity(isJoined ? 0.24 : 0.07))
            shape.stroke(color.opacity(0.55), lineWidth: 5).clipShape(shape).opacity(shownFill < 1 && !isJoined ? 1 : 0)
            solid
                .mask {
                    TimelineView(.animation(minimumInterval: 1 / 30, paused: !isFlowing)) { context in
                        RisingLevel(level: shownFill, phase: isFlowing ? context.date.timeIntervalSinceReferenceDate * 2.2 + (side == .server ? 1.9 : 0) : 0, wave: isFlowing ? 0.018 : 0)
                    }
                }
                .shadow(color: color.opacity(shownFill > 0 ? 0.42 : 0), radius: 26, y: 12)
        }
    }

    private var solid: some View {
        ZStack {
            shape.fill(color.gradient)
            // The shared gradient runs across both halves because each is drawn in the full square.
            shape.fill(Palette.inSync).opacity(isJoined ? 1 : 0)
            shape.fill(LinearGradient(colors: [.white.opacity(0.2), .clear, .black.opacity(0.1)], startPoint: .top, endPoint: .bottom))
            shape.stroke(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom), lineWidth: 2).clipShape(shape)
        }
    }
}

/// A step still to do. The one on screen is larger and takes the color of the side it belongs to.
private struct StageDot: View {
    var step: SetupStep
    var size: CGFloat
    var isCurrent: Bool
    var isBusy: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(isCurrent ? AnyShapeStyle(style) : AnyShapeStyle(.primary.opacity(0.2)))
            .frame(width: size, height: size)
            .scaleEffect(isCurrent ? 1.45 : 1)
            .background {
                // Only there while it's needed, because it never stops by itself.
                if isCurrent, isBusy, !reduceMotion {
                    PhaseAnimator([false, true]) { isWide in
                        Circle().fill(style).scaleEffect(isWide ? 3.6 : 1).opacity(isWide ? 0 : 0.5)
                    } animation: { isWide in isWide ? .easeOut(duration: 1.3) : .linear(duration: 0.01) }
                }
            }
    }

    private var style: LinearGradient {
        switch step {
        case .engine: LinearGradient(colors: [Palette.mac], startPoint: .leading, endPoint: .trailing)
        case .server: LinearGradient(colors: [Palette.server], startPoint: .leading, endPoint: .trailing)
        default: Palette.inSync
        }
    }
}

/// A single ring that leaves the mark at the moment the halves meet.
private struct ClickRipple: View {
    var size: CGFloat
    var clicks: Int

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Wave {
        var scale = 1.0
        var opacity = 0.0
    }

    var body: some View {
        Circle()
            .stroke(Palette.inSync, lineWidth: 3)
            .frame(width: size, height: size)
            .keyframeAnimator(initialValue: Wave(), trigger: reduceMotion ? 0 : clicks) { ring, wave in
                ring.scaleEffect(wave.scale).opacity(wave.opacity)
            } keyframes: { _ in
                KeyframeTrack(\.scale) {
                    LinearKeyframe(1, duration: 0.3)
                    CubicKeyframe(1.6, duration: 0.9)
                }
                KeyframeTrack(\.opacity) {
                    LinearKeyframe(0, duration: 0.28)
                    LinearKeyframe(0.6, duration: 0.04)
                    CubicKeyframe(0, duration: 0.85)
                }
            }
    }
}

/// Everything below a gently moving surface.
nonisolated struct RisingLevel: Shape {
    var level: Double
    var phase: Double
    /// Wave height as a share of the shape's height.
    var wave: Double

    var animatableData: Double {
        get { level }
        set { level = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard level > 0 else { return Path() }
        // A finished half is covered completely, including the crest of the wave.
        let surface = level >= 1 ? rect.minY - 1 : rect.maxY - rect.height * level
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        for step in 0...32 {
            let x = Double(step) / 32
            path.addLine(to: CGPoint(x: rect.minX + rect.width * x, y: surface + sin(x * .pi * 3 + phase) * rect.height * wave))
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
