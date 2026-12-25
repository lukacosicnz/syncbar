import SwiftUI
import SyncCore

extension FailedItem.Cause: Identifiable {
    public var id: Self { self }

    /// Each cause once, however many items it has kept from syncing.
    static func all(in items: [FailedItem]) -> [FailedItem.Cause] {
        let found = Set(items.compactMap(\.cause))
        return allCases.filter(found.contains)
    }
}

/// What can be done about items that fail for a reason outside of Syncthing.
struct FailureAdviceRow: View {
    var cause: FailedItem.Cause
    @Environment(WindowRouter.self) private var router

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "lightbulb").foregroundStyle(.secondary).frame(width: 26).accessibilityHidden(true)
            text.foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 12)
            switch cause {
            case .blockedByMacOS: Button("Allow Access…") { router.openAccessHelp() }
            case .noPermission, .sameNameInOtherCase: EmptyView()
            case .diskFull: Button("Manage Storage…") { Links.open(Links.storage) }
            }
        }
        .font(.callout)
        .controlSize(.small)
        .padding(.vertical, 4)
    }

    private var text: Text {
        switch cause {
        case .blockedByMacOS: Text("macOS protects this location. Syncthing can read it once you allow it.")
        case .noPermission: Text("“Permission denied” means that your account may not read or change the item. Select it in Finder, choose File › Get Info and check Sharing & Permissions.")
        case .diskFull: Text("Free up space on this Mac, then try again.")
        case .sameNameInOtherCase: Text("Macs treat “Notes.txt” and “notes.txt” as the same name, Linux servers don’t. Rename one of the two on the server.")
        }
    }
}
