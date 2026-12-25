import SwiftUI
import SyncCore

/// Root of the setup assistant.
///
/// The upper part of the window is a stage for the two halves of the mark, the lower part changes with
/// every step. All state lives in `SetupFlow`.
public struct SetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router
    private let step: SetupStep
    private let request: Int
    private let prepare: (SetupFlow) -> Void

    public init(step: SetupStep = .welcome) { self.init(step: step) { _ in } }

    /// - Parameters:
    ///   - request: changes whenever the window is asked for a step again.
    ///   - prepare: runs once after the window has appeared. Previews and screenshots use it to bring the
    ///     assistant into a state that otherwise takes a few clicks.
    init(step: SetupStep, request: Int = 0, prepare: @escaping (SetupFlow) -> Void = { _ in }) {
        self.step = step
        self.request = request
        self.prepare = prepare
    }

    public var body: some View {
        SetupAssistant(flow: SetupFlow(model: model, router: router, opening: step), request: request, prepare: prepare)
    }
}

private struct SetupAssistant: View {
    private struct Moment: Equatable {
        var flow: ObjectIdentifier
        var phase: EnginePhase
    }

    @State private var flow: SetupFlow
    /// What it would be with today's request.
    private let requested: SetupFlow
    private let request: Int
    private let prepare: (SetupFlow) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(flow: SetupFlow, request: Int, prepare: @escaping (SetupFlow) -> Void) {
        _flow = State(initialValue: flow)
        requested = flow
        self.request = request
        self.prepare = prepare
    }

    var body: some View {
        VStack(spacing: 0) {
            TwinStage(scene: flow.scene, size: flow.usesLargeStage ? SetupMetrics.largeMark : SetupMetrics.smallMark)
                .padding(.top, flow.usesLargeStage ? SetupMetrics.largeMarkTop : SetupMetrics.smallMarkTop)
                .frame(height: flow.usesLargeStage ? SetupMetrics.largeStage : SetupMetrics.smallStage, alignment: .top)
                .frame(maxWidth: .infinity)
            ZStack(alignment: .top) {
                content.id(flow.step).transition(reduceMotion ? .opacity : AnyTransition(.blurReplace))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            SetupFooter(actions: flow.actions)
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .smooth(duration: 0.4), value: flow.step)
        // The window decides the height; asking for a fixed one would add the title bar on top of it.
        .frame(width: SetupMetrics.width)
        .frame(minHeight: SetupMetrics.minimumHeight, maxHeight: .infinity)
        .background { AmbientBackdrop() }
        .ignoresSafeArea()
        .task { prepare(flow) }
        .task(id: Moment(flow: ObjectIdentifier(flow), phase: flow.model.snapshot.engine.phase)) { await flow.engineChanged() }
        .onChange(of: request) { if flow.givesWay(to: requested) { flow = requested } }
        // The red button leaves without asking, and nothing should go on unseen.
        .onDisappear { flow.stopWorking() }
        .sheet(isPresented: $flow.isShowingCommands) { ManualCommandsSheet(pairing: flow.pairing, model: flow.model) }
        .failureAlert(isActive: !flow.isShowingCommands)
        // Not visible in the window itself, but in the Window menu and to VoiceOver.
        .navigationTitle(flow.isSingleStep && flow.step == .server ? "Add Server" : "Set Up SyncBar")
        .toolbar(removing: .title)
    }

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .welcome: WelcomeStep()
        case .engine: EngineStep(flow: flow)
        case .server: ServerStep(flow: flow)
        case .folder: FolderStep(flow: flow)
        case .done: DoneStep(flow: flow)
        }
    }
}

enum SetupMetrics {
    static let width: CGFloat = 640
    static let minimumHeight: CGFloat = 480
    /// Width of the text and controls below the stage.
    static let contentWidth: CGFloat = 460
    static let formWidth: CGFloat = 500

    static let largeMark: CGFloat = 150
    static let largeMarkTop: CGFloat = 50
    static let largeStage: CGFloat = 238
    /// Steps with a form need the room; the halves step back for them.
    static let smallMark: CGFloat = 90
    static let smallMarkTop: CGFloat = 30
    static let smallStage: CGFloat = 154
}
