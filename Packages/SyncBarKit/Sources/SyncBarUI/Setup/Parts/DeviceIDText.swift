import SwiftUI
import SyncthingKit

/// A device ID in two even lines, so it can be compared group by group.
struct DeviceIDText: View {
    var id: DeviceID

    var body: some View {
        let groups = id.rawValue.split(separator: "-")
        let lines = [groups.prefix(4), groups.dropFirst(4)].map { $0.joined(separator: "-") }
        Text(lines.joined(separator: "-\n"))
            .font(.callout.monospaced())
            .textSelection(.enabled)
            .accessibilityLabel("Device ID")
            .accessibilityValue(id.rawValue)
    }
}
