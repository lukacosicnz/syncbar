import CoreGraphics

/// What the stage shows at one moment, reduced from everything the assistant knows.
struct StageScene: Equatable {
    /// The steps in the order they stand between the halves: Syncthing belongs to the Mac, the last one to
    /// the server, and the folder to both.
    static let order: [SetupStep] = [.engine, .folder, .server]

    /// Steps not finished yet. Each is a dot between the halves, so the distance left is the work left.
    var remaining: Set<SetupStep>
    /// The step on screen.
    var current: SetupStep?
    /// How far the current step has come, 0…1, for those that can tell.
    var progress = 0.0
    /// The user is waiting for something that is happening right now.
    var isBusy = false
    /// 0 while there is no server (hollow), 1 once there is one (solid).
    var serverFill = 0.0
    var macName: String
    var serverName: String
    /// The server only gets encrypted copies.
    var isServerLocked = false
    /// Share of the first sync that is done, while it runs.
    var syncLevel: Double?

    var isJoined: Bool { remaining.isEmpty }
}

/// Where the halves and the dots stand, measured from the middle of the stage.
struct StageGeometry {
    /// From the middle to the flat edge of either half.
    private(set) var reach: CGFloat
    private var dots: [SetupStep: CGFloat]

    init(_ scene: StageScene, size: CGFloat) {
        let now = Self(remaining: scene.remaining, size: size)
        guard scene.progress > 0, let current = scene.current, scene.remaining.contains(current) else {
            self = now
            return
        }
        // A step that reports progress carries the halves along on the way, not only when it is done.
        let next = Self(remaining: scene.remaining.subtracting([current]), size: size)
        let share = min(1, scene.progress)
        reach = now.reach + (next.reach - now.reach) * share
        dots = now.dots.merging(next.dots) { $0 + ($1 - $0) * share }
    }

    private init(remaining: Set<SetupStep>, size: CGFloat) {
        let spacing = size * 0.42
        let ahead = StageScene.order.filter(remaining.contains)
        let reach = ahead.isEmpty ? size * Self.closedGap / 2 : spacing * CGFloat(ahead.count + 1) / 2
        self.reach = reach
        dots = Dictionary(uniqueKeysWithValues: StageScene.order.map { step in
            if let index = ahead.firstIndex(of: step) { return (step, spacing * CGFloat(index + 1) - reach) }
            // A finished step is swallowed by the half it belongs to; the folder by whichever is next to it.
            return (step, step == .server ? reach : step == .folder && ahead.isEmpty ? 0 : -reach)
        })
    }

    func position(of step: SetupStep) -> CGFloat { dots[step] ?? 0 }

    /// The gap that belongs to the mark itself, as a share of its size.
    static let closedGap: CGFloat = 0.1
}
