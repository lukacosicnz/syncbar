import SwiftUI
import SyncCore

struct SettingsSidebar: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator

    var body: some View {
        List(selection: Binding<SettingsPane?> { navigator.place.pane } set: { if let pane = $0 { navigator.open(pane) } }) {
            Section { SidebarStatus() }
            Section {
                ForEach(SettingsPane.allCases) { pane in
                    SidebarRow(pane: pane, badge: SidebarBadge(pane, model.snapshot))
                        .tag(pane)
                }
            }
        }
        .listStyle(.sidebar)
    }
}

/// The state of things at a glance. Leads to the Syncthing pane, where it can be started and stopped.
private struct SidebarStatus: View {
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator

    var body: some View {
        Button { navigator.open(.syncthing) } label: {
            HStack(spacing: 10) {
                StatusEmblem(snapshot: model.snapshot, size: 30)
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.snapshot.headline).font(.headline).lineLimit(2).contentTransition(.numericText())
                        Text(model.snapshot.detail(now: context.date)).font(.subheadline).foregroundStyle(.secondary).lineLimit(3).monospacedDigit()
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            // Room for one more line than usual, so the panes below stay put when syncing starts and stops.
            .frame(minHeight: 46)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.bottom, 4)
        .accessibilityHint("Opens the Syncthing settings")
    }
}

private struct SidebarRow: View {
    var pane: SettingsPane
    var badge: SidebarBadge?

    var body: some View {
        HStack(spacing: 8) {
            IconTile(symbol: pane.symbol, tint: pane.tint)
            Text(pane.title)
            Spacer(minLength: 0)
            switch badge {
            case .attention(let tone):
                Image(systemName: "exclamationmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, tone.color)
                    .accessibilityLabel("Needs attention")
            case .count(let count):
                Text(count, format: .number)
                    .font(.caption.weight(.medium)).monospacedDigit()
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(.quaternary, in: .capsule)
                    .accessibilityLabel(count == 1 ? "1 request" : "\(count) requests")
            case nil:
                EmptyView()
            }
        }
    }
}

/// What a pane has waiting for the person, if anything.
enum SidebarBadge: Equatable {
    case attention(StatusTone)
    /// Requests from other devices, which are an invitation rather than a problem.
    case count(Int)

    init?(_ pane: SettingsPane, _ snapshot: SyncSnapshot) {
        switch pane {
        case .general:
            guard LoginItem.shared.needsApproval else { return nil }
            self = .attention(.caution)
        case .folders:
            self.init(problems: snapshot.importantProblems.filter { $0.folderID != nil }, requests: snapshot.requests.filter(\.isFolder).count)
        case .servers:
            self.init(problems: snapshot.importantProblems.filter { $0.serverID != nil }, requests: snapshot.requests.filter { !$0.isFolder }.count)
        case .syncthing:
            if case .failed = snapshot.engine.phase { self = .attention(.critical) }
            else if snapshot.problems.contains(.restartNeeded) { self = .attention(.caution) }
            else { return nil }
        case .notifications:
            guard NotificationAccess.shared.state == .denied else { return nil }
            self = .attention(.caution)
        case .speed, .about:
            return nil
        }
    }

    private init?(problems: [Problem], requests: Int) {
        if let worst = problems.map(\.severity).max() { self = .attention(worst == .critical ? .critical : .caution) }
        else if requests > 0 { self = .count(requests) }
        else { return nil }
    }
}
