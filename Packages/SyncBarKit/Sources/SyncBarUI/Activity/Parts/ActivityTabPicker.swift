import AppKit
import SwiftUI
import SyncCore

extension ActivityTab {
    var title: LocalizedStringResource {
        switch self {
        case .recent: "Recent"
        case .remaining: "Remaining"
        case .failed: "Failed"
        case .conflicts: "Conflicts"
        }
    }
}

/// The tabs, with a number on those that have something to deal with.
///
/// AppKit's control, because SwiftUI's segmented picker makes every segment as wide as the widest one. With
/// numbers in them, the tabs would then disappear into the overflow menu of a small window.
struct ActivityTabPicker: NSViewRepresentable {
    @Binding var tab: ActivityTab
    var counts: [ActivityTab: Int]

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.segmentCount = ActivityTab.allCases.count
        control.trackingMode = .selectOne
        control.segmentDistribution = .fit
        control.target = context.coordinator
        control.action = #selector(Coordinator.select)
        control.cell?.setAccessibilityLabel(String(localized: "Show"))
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.choose = { tab = $0 }
        for (index, item) in ActivityTab.allCases.enumerated() {
            let count = counts[item] ?? 0, title = String(localized: item.title)
            let label = count > 0 ? "\(title) \(count.formatted(.number.notation(.compactName)))" : title
            if control.label(forSegment: index) != label { control.setLabel(label, forSegment: index) }
        }
        control.selectedSegment = ActivityTab.allCases.firstIndex(of: tab) ?? 0
    }

    final class Coordinator: NSObject {
        var choose: (ActivityTab) -> Void = { _ in }
        @objc func select(_ control: NSSegmentedControl) {
            if ActivityTab.allCases.indices.contains(control.selectedSegment) { choose(ActivityTab.allCases[control.selectedSegment]) }
        }
    }
}
