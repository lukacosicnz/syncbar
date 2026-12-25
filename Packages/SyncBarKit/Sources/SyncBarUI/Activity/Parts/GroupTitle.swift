import SwiftUI

/// The title above a group of rows.
///
/// It is a row like the others, not the header of its section: those float over the list, and at the top AppKit
/// lets the first one hover above a gap.
struct GroupTitle<Title: View, Accessory: View>: View {
    @ViewBuilder var title: Title
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 6) {
            title.fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            accessory
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(minHeight: 20)
        .padding(.top, 4)
        .selectionDisabled()
        .listRowSeparator(.hidden, edges: .top)
        // The line below spans the group, wherever the title's text starts.
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }
}

extension GroupTitle where Accessory == EmptyView {
    init(@ViewBuilder title: () -> Title) { self.init(title: title) { EmptyView() } }
}
