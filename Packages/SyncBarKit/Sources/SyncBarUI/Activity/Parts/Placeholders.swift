import SwiftUI
import SyncCore

/// What a tab shows in place of its list.
///
/// It scrolls, or could: beside a scroll view the toolbar gives up its own background, and empty tabs then look
/// like the ones with rows.
struct Placeholder<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { window in
            ScrollView { content.frame(width: window.size.width, height: window.size.height) }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.never)
        }
    }
}

/// Shown instead of rows when a filter leaves nothing, with the way back.
struct NothingFound: View {
    @Binding var filter: ActivityFilter
    @Environment(AppModel.self) private var model

    var body: some View {
        Placeholder {
            if filter.term.isEmpty {
                ContentUnavailableView {
                    Label("Nothing in “\(folderName)”", systemImage: "folder")
                } actions: { Button("Show All Folders") { filter.folderID = nil } }
            } else if filter.folderID != nil {
                ContentUnavailableView {
                    Label("No Results for “\(filter.term)” in “\(folderName)”", systemImage: "magnifyingglass")
                } actions: { Button("Search All Folders") { filter.folderID = nil } }
            } else {
                ContentUnavailableView.search(text: filter.term)
            }
        }
    }

    private var folderName: String { filter.folderID.flatMap { model.snapshot.folder($0)?.name } ?? "" }
}

/// The overall state in place of a list, in the same words as the menu bar panel, and the button that helps.
struct StatusPlaceholder: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        let snapshot = model.snapshot
        Placeholder {
            ContentUnavailableView {
                Label { Text(snapshot.headline) } icon: { StatusEmblem(snapshot: snapshot, size: 56).padding(.bottom, 4) }
            } description: {
                Text(snapshot.detail())
            } actions: { action }
        }
    }

    @ViewBuilder private var action: some View {
        switch model.primaryAction {
        case .start: Button("Start Syncthing") { Task { await model.startEngine() } }.disabled(model.isRunning(.engine))
        case .resume: Button("Resume Syncing") { Task { await model.resume() } }.disabled(model.isRunning(.pausing))
        case .setUp: Button("Finish Setting Up…") { router.openSetup(setupStep) }
        case .pause, .none: EmptyView()
        }
    }

    private var setupStep: SetupStep {
        switch model.snapshot.status {
        case .setUp(.server): .server
        case .setUp(.folder): .folder
        default: .engine
        }
    }
}

/// While a list is being fetched. Stays invisible at first, so quick answers don't flash.
struct LoadingPlaceholder: View {
    @State private var isVisible = false

    var body: some View {
        Placeholder { ProgressView().controlSize(.small).opacity(isVisible ? 1 : 0).accessibilityLabel("Loading") }
            .task {
                try? await Task.sleep(for: .milliseconds(300))
                isVisible = true
            }
    }
}

/// The service couldn't provide a list.
struct FailurePlaceholder: View {
    var failure: InlineFailure
    var retry: () -> Void

    var body: some View {
        Placeholder {
            ContentUnavailableView {
                Label("Couldn’t Load the List", systemImage: "exclamationmark.triangle")
            } description: {
                Text([failure.message, failure.suggestion].compactMap(\.self).joined(separator: "\n"))
            } actions: { Button("Try Again", action: retry) }
        }
    }
}
