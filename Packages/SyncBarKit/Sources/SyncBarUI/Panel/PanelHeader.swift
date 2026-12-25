import SwiftUI
import SyncCore

/// The answer to "is everything OK?", and the button that matters most right now.
struct PanelHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let snapshot = model.snapshot
        HStack(spacing: 12) {
            StatusEmblem(snapshot: snapshot, size: 46)
            TimelineView(.periodic(from: .now, by: 20)) { context in
                VStack(alignment: .leading, spacing: 1) {
                    Text(snapshot.headline)
                        .font(.title3.weight(.semibold)).monospacedDigit().contentTransition(.numericText())
                        .lineLimit(1).minimumScaleFactor(0.8)
                    Text(detail(snapshot, now: context.date))
                        .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            PrimaryButton()
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        // Not for every number in it: that would be every second.
        .animation(.smooth(duration: 0.3), value: snapshot.status)
    }

    /// A problem is spelled out right below, so in that case this line says how the rest is doing.
    private func detail(_ snapshot: SyncSnapshot, now: Date) -> String {
        if case .engineFailed = snapshot.status { return snapshot.engine.mayStillSync ? "Files may still be syncing" : "Nothing is being synced" }
        guard case .attention = snapshot.status else { return snapshot.detail(now: now) }
        let affected = Set(snapshot.importantProblems.compactMap(\.folderID))
        let rest = snapshot.folders.filter { !affected.contains($0.id) && !$0.isPaused }
        if rest.isEmpty { return "Files aren’t kept in sync right now" }
        return rest.allSatisfy { $0.state == .upToDate } ? "Everything else is up to date" : "Everything else keeps syncing"
    }
}

/// Starts, resumes or pauses. Holding the pause button offers to pause for a while only.
struct PrimaryButton: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let isBusy = model.isRunning(.pausing) || model.isRunning(.engine)
        Group {
            switch model.primaryAction {
            case .none:
                ProgressView().controlSize(.small).opacity(model.snapshot.engine.canStartAndStop ? 1 : 0)
            case .setUp:
                EmptyView()
            case .start:
                Button("Start Syncthing", systemImage: "play.fill") { run() }.buttonStyle(RoundButtonStyle(isProminent: true)).help("Start Syncthing")
            case .resume:
                Button("Resume Syncing", systemImage: "play.fill") { run() }.buttonStyle(RoundButtonStyle(isProminent: true)).help("Resume syncing")
            case .pause:
                Menu("Pause Syncing", systemImage: "pause.fill") { PauseChoices() } primaryAction: { run() }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(RoundButtonStyle()).fixedSize()
                    .help("Pause syncing. Hold to choose for how long.")
            }
        }
        .disabled(isBusy)
        .frame(minWidth: 40, minHeight: 40)
    }

    private func run() { Task { await model.performPrimaryAction() } }
}

private struct RoundButtonStyle: ButtonStyle {
    var isProminent = false
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration, isProminent: isProminent) }

    private struct Look: View {
        var configuration: Configuration
        var isProminent: Bool
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isProminent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .frame(width: 38, height: 38)
                .background(fill, in: .circle)
                .contentShape(.circle)
                .scaleEffect(configuration.isPressed ? 0.94 : 1)
                .opacity(isEnabled ? 1 : 0.5)
                .onHover { isHovered = $0 }
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }
        private var fill: AnyShapeStyle {
            isProminent ? AnyShapeStyle(Color.accentColor.opacity(isHovered ? 0.88 : 1)) : AnyShapeStyle(.primary.opacity(isHovered ? 0.16 : 0.1))
        }
    }
}

struct PauseChoices: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ForEach(AppModel.PauseLength.allCases, id: \.self) { length in
            Button(length.label) { Task { await model.pause(length) } }
        }
    }
}
