import SwiftUI
import SyncCore

struct FolderHandoffSection: View {
    var folder: Folder
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator

    var body: some View {
        let group = HandoffGroup(folder, snapshot: model.snapshot)
        Section("Git Handoff") {
            PageRow {
                navigator.open(.gitHandoff(folder.id))
            } content: {
                IconTile(symbol: "arrow.triangle.branch", tint: .accentColor)
                if group.isVisible {
                    Text(group.automation.isEnabled ? "Automatic" : "Selected repositories")
                    Spacer()
                    StatusLabel(text: group.summary, tone: group.tone).font(.subheadline)
                } else {
                    Text("Set Up Git Handoff")
                    Spacer()
                }
            }
            ForEach(group.attentionRepositories) { entry in
                HStack(spacing: 8) {
                    Button { navigator.open(.gitHandoff(folder.id)) } label: {
                        HStack(spacing: 8) {
                            Circle().fill(entry.tone.color).frame(width: 7, height: 7).accessibilityHidden(true)
                            Text(verbatim: entry.name(in: folder))
                                .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(entry.title).font(.subheadline).foregroundStyle(.secondary).fixedSize()
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("\(entry.name(in: folder)) · \(entry.title)\n\(entry.summaryMessage)")
                    CopyPromptButton(folderID: folder.id, path: entry.path)
                        .controlSize(.small)
                        .fixedSize()
                        .help("Copy full local and server Git context for \(entry.name(in: folder)) to paste into an AI assistant.")
                }
            }
        }
    }
}

struct GitHandoffPage: View {
    var folderID: String
    @Environment(AppModel.self) private var model
    @Environment(SettingsNavigator.self) private var navigator
    @State private var query = ""
    @State private var filter = RepositoryFilter.all
    @State private var detailWidth: CGFloat = 0
    @State private var showsHelp = false
    @State private var confirmAutomation = false
    @State private var confirmCreation = false
    @State private var pending: GitHandoff?
    @State private var issue: String?

    private var automatic: AppModel.Activity { .other("automatic-handoff-\(folderID)") }
    private var manual: AppModel.Activity { .other("enable-handoff-\(folderID)") }
    private var checkAll: AppModel.Activity { .other("all-handoffs-\(folderID)") }

    var body: some View {
        if let folder = model.snapshot.folder(folderID) {
            let group = HandoffGroup(folder, snapshot: model.snapshot)
            let server = trustedServer(for: folder)
            let connected = server?.isConnected == true && server?.hasLogin == true && model.canEditSyncing &&
                model.snapshot.pause == nil && !folder.isPaused
            let busy = group.automation.isScanning || model.isRunning(automatic) || model.isRunning(checkAll) || model.isRunning(manual)
            PaneForm {
                StatusNotice()
                Section {
                    automationToggle(group, connected: connected)
                        .disabled(busy)
                    if group.automation.isEnabled {
                        checkoutToggle(group, connected: connected)
                            .disabled(busy)
                    }
                    if let message = group.automation.message, !message.isEmpty {
                        Text(verbatim: message).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    if let server {
                        if !server.hasLogin {
                            NoticeRow(look: .symbol("key", .neutral), title: Text("Set up SSH access to \(server.name)")) {
                                Button("Server Settings…") { navigator.open(.servers, focus: .server(server.id)) }
                            }
                        } else if !server.isConnected || folder.isPaused || folder.failedItems > 0 {
                            NoticeRow(look: .symbol("clock", .neutral), title: Text("Connect and sync \(folder.name) with \(server.name) first")) {
                                Button("Folder Settings…") { navigator.open(.folder(folder.id)) }
                            }
                        }
                    } else {
                        NoticeRow(look: .symbol("info.circle", .neutral), title: Text("Git Handoff needs two-way sync with one trusted server")) {
                            Button("Folder Settings…") { navigator.open(.folder(folder.id)) }
                        }
                    }
                    controls(group, server: server, canCheck: connected && !busy)
                } footer: {
                    if group.enrolled.isEmpty {
                        Text("Keep both devices connected and let file sync finish. Check All looks for new repositories when automatic setup is on. Wait for Ready before switching devices.")
                    } else {
                        Text("Save your work and stop agents. Click \(Image(systemName: "arrow.clockwise")) and wait for Ready before switching devices. Ready covers all local branches. Stashes stay local.")
                    }
                }
                if !group.enrolled.isEmpty || !group.automation.skipped.isEmpty || !group.automation.excluded.isEmpty {
                    repositories(group, server: server, canCheck: connected && !busy)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { detailWidth = $0 }
            .confirmationDialog("Enable Git Handoff for “\(pending?.location(in: folder.name) ?? "")”?",
                                isPresented: Binding { pending != nil } set: { if !$0 { pending = nil } },
                                titleVisibility: .visible, presenting: pending) { handoff in
                Button("Enable Git Handoff") {
                    Task { await model.perform(manual, failureTitle: "Couldn’t enable Git Handoff") { try await $0.enableGitHandoff(handoff) } }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                if group.automation.createsCheckouts {
                    Text("Stop edits and agents first. SyncBar keeps .git excluded on both devices.\n\n\(Self.creationDetails)")
                } else {
                    Text("Stop edits and agents first. Start with matching checkouts on both devices. SyncBar will exclude this repository’s .git folder on both devices. It can transfer all local branches, their commits and staged changes over SSH, even for files excluded by Syncthing. Working files and deletions still sync.\n\n\(Self.mergeDetails)")
                }
            }
        } else {
            ContentUnavailableView("Folder Not Found", systemImage: "questionmark.folder")
        }
    }

    private func trustedServer(for folder: Folder) -> Server? {
        guard folder.direction == .both, folder.sharedWith.count == 1, folder.encryptedFor.isEmpty,
              let id = folder.sharedWith.first, let server = model.snapshot.server(id), !server.isUntrusted else { return nil }
        return server
    }

    private static let mergeDetails = "After five minutes without changes, SyncBar can merge independent commits that match both saved copies. You can turn this off for each repository."

    private static let creationDetails = """
        When the folder has synced and saved files match, SyncBar can create a missing .git on either device. It leaves working files and existing Git data in place.

        SyncBar streams all local branches, their history and staged changes over SSH, even for files excluded by Syncthing, and reuses large working files that Syncthing already delivered. Remotes, configuration and hooks stay local.

        \(mergeDetails)
        """

    private func automationToggle(_ group: HandoffGroup, connected: Bool) -> some View {
        let enabled = group.automation.isEnabled
        return Toggle(isOn: Binding { enabled } set: { _ in confirmAutomation = true }) {
            Text("Automatically add repositories in \(group.folder.name)")
            if !enabled { Text("Find repositories on both devices and set up missing checkouts.") }
        }
        .toggleStyle(.switch)
        .disabled(!enabled && !connected)
        .confirmationDialog(enabled ? "Stop adding repositories automatically?" : "Enable automatic Git Handoff in “\(group.folder.name)”?",
                            isPresented: $confirmAutomation, titleVisibility: .visible) {
            Button(enabled ? "Stop Adding Repositories" : "Enable Automatic Git Handoff") {
                let id = folderID
                Task {
                    await model.perform(automatic, failureTitle: "Couldn’t update automatic Git Handoff") {
                        try await $0.setAutomaticGitHandoff(folderID: id, enabled: !enabled)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if enabled {
                Text("Enrolled repositories will keep using Git Handoff. All .git exclusions and backups stay in place. Turn off individual repositories below.")
            } else {
                Text("Stop edits and agents first. Syncthing will exclude every .git in this folder on both devices, including skipped and future repositories. Working files and deletions still sync.\n\n\(Self.creationDetails)")
            }
        }
    }

    private func checkoutToggle(_ group: HandoffGroup, connected: Bool) -> some View {
        let enabled = group.automation.createsCheckouts
        return Toggle(isOn: Binding { enabled } set: { _ in confirmCreation = true }) {
            Text("Create missing checkouts")
            Text(enabled ? "Start a repository on either device. SyncBar adds .git once saved files match."
                         : "Only repositories that already match on both devices are added.")
        }
        .toggleStyle(.switch)
        .disabled(!enabled && !connected)
        .confirmationDialog(enabled ? "Stop creating missing checkouts?" : "Create missing checkouts in “\(group.folder.name)”?",
                            isPresented: $confirmCreation, titleVisibility: .visible) {
            Button(enabled ? "Stop Creating Checkouts" : "Create Missing Checkouts") {
                let id = folderID
                Task {
                    await model.perform(automatic, failureTitle: "Couldn’t update checkout creation") {
                        try await $0.setGitCheckoutCreation(folderID: id, enabled: !enabled)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if enabled {
                Text("Existing checkouts stay in place. SyncBar will still add repositories that match on both devices.")
            } else {
                Text("Stop edits and agents first. This applies to existing and future repositories.\n\n\(Self.creationDetails)")
            }
        }
    }

    @ViewBuilder private func controls(_ group: HandoffGroup, server: Server?, canCheck: Bool) -> some View {
        if let issue {
            Label { Text(verbatim: issue) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.caution) }
        }
        HStack(spacing: 8) {
            if group.automation.isScanning || model.isRunning(automatic) || model.isRunning(manual) || model.isRunning(checkAll) {
                ProgressView().controlSize(.small)
                Text(group.automation.isScanning ? "Finding repositories…" : "Checking…").lineLimit(1)
            } else if group.isVisible {
                StatusLabel(text: group.summary, tone: group.tone).monospacedDigit()
            }
            Spacer(minLength: 0)
            if let server {
                Button { Task { await choose(group.folder, server: server) } } label: {
                    if group.isVisible { Image(systemName: "plus") } else { Text("Add Repository…") }
                }
                .accessibilityLabel("Add Repository…")
                .help("Add a single repository")
                .disabled(!canCheck)
            }
            if group.outstandingCount > 0 {
                CopyPromptButton(folderID: folderID, path: nil)
                    .help("Copy full context and fix instructions for all outstanding repositories in this folder to paste into an AI assistant.")
            }
            Button("Check All", systemImage: "arrow.clockwise") {
                let id = folderID
                Task { await model.perform(checkAll, failureTitle: "Couldn’t check Git Handoff") { try await $0.checkAllGitHandoffs(folderID: id) } }
            }
            .disabled(!canCheck || (!group.automation.isEnabled && group.enrolled.isEmpty))
            .help("Check every enrolled repository in this folder and transfer changes if safe. Automatic setup also looks for new repositories.")
            Button("How Git Handoff works", systemImage: "info.circle") { showsHelp.toggle() }
                .buttonStyle(.borderless).labelStyle(.iconOnly).help("How Git Handoff works")
                .popover(isPresented: $showsHelp) { HandoffHelp() }
        }
    }

    private func repositories(_ group: HandoffGroup, server: Server?, canCheck: Bool) -> some View {
        let entries = group.repositories
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = entries.filter { filter.matches($0) && $0.matches(search, in: group.folder) }
        return Section {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search repositories", text: $query, prompt: Text("Name or branch"))
                    .labelsHidden().textFieldStyle(.plain).autocorrectionDisabled()
                if !query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                Picker("Show repositories", selection: $filter) {
                    ForEach(RepositoryFilter.allCases, id: \.self) { item in
                        Text("\(item.rawValue) (\(entries.count { item.matches($0) }))").tag(item)
                    }
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
            }
            if shown.isEmpty {
                HStack {
                    Text("No matching repositories").foregroundStyle(.secondary)
                    Spacer()
                    Button("Show All") { filter = .all; query = "" }
                }
            }
            ForEach(shown) { entry in
                HandoffRepositoryRow(entry: entry, folder: group.folder, server: server, canCheck: canCheck, detailWidth: detailWidth) { pending = $0 }
            }
        }
    }

    private func choose(_ folder: Folder, server: Server) async {
        issue = nil
        guard let url = await FolderPicker.choose(prompt: "Choose Repository",
                                                 message: "Select \(folder.name) or a repository inside it. Choose the folder containing .git.",
                                                 startingAt: folder.path, canCreateDirectories: false) else { return }
        let base = folder.url.standardizedFileURL.pathComponents
        let selection = url.standardizedFileURL.pathComponents
        guard selection.starts(with: base), selection == url.resolvingSymlinksInPath().pathComponents else {
            issue = "Choose a repository in \(folder.displayPath)."
            return
        }
        let metadata = try? url.appending(path: ".git").resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard metadata?.isDirectory == true, metadata?.isSymbolicLink == false else {
            issue = "Choose the main checkout with its own .git directory. Linked worktrees share Git data with the main checkout."
            return
        }
        let handoff = GitHandoff(folderID: folder.id, serverID: server.id, path: selection.dropFirst(base.count).joined(separator: "/"))
        do { _ = try GitHandoffRule(path: handoff.path) } catch {
            issue = error.localizedDescription
            return
        }
        guard !model.snapshot.gitHandoffs.contains(where: { $0.handoff == handoff }) else {
            issue = "Git Handoff is already enabled for this repository."
            return
        }
        pending = handoff
    }
}

private struct HandoffHelp: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How Git Handoff works").font(.headline)
            NoticeRow(look: .symbol("folder", .neutral), title: Text("Start on either device"),
                      message: Text("With Create missing checkouts on, SyncBar can set up Git before your first commit. Let files sync, then click Check All or wait about five minutes. Existing checkouts must match before setup."))
            NoticeRow(look: .symbol("arrow.triangle.branch", .active), title: Text("Ready covers all local branches"),
                      message: Text("SyncBar copies new local branches in either direction. Stashes and tags stay local. Staged or committed data can transfer even if Syncthing excludes it."))
            NoticeRow(look: .symbol("arrow.triangle.merge", .active), title: Text("Automatic merges"),
                      message: Text("After five quiet minutes, SyncBar can merge commits to separate files on the same branch. The unsigned merge must match both saved copies. Nothing is pushed. Expand a repository to turn this off."))
            NoticeRow(look: .symbol("folder.badge.gearshape", .neutral), title: Text("Submodules with their own handoff"),
                      message: Text("SyncBar checks each paired submodule first. Once it’s Ready, the parent can sync its recorded commit without switching the submodule’s branch or changing its files."))
            NoticeRow(look: .symbol("lock.shield", .neutral), title: Text("Local Git backups"),
                      message: Text("SyncBar saves previous branch tips locally and backs up staging in .git/syncbar-backups. It can follow rewritten history on the active branch when the receiver still matches the last shared state."))
            NoticeRow(look: .symbol("arrow.triangle.branch", .caution), title: Text("Review a branch"),
                      message: Text("An inactive branch can need review while other branches sync. Expand the repository to compare tips. SyncBar can finish a verified staging transfer automatically. An uncertain update needs your review."))
            NoticeRow(look: .symbol("doc.on.doc", .neutral), title: Text("Work on one device at a time"),
                      message: Text("Syncthing continues to sync saved files and deletions even if handoff is blocked or off. Stop agents and wait for a fresh Ready before switching."))
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(16).frame(width: 390)
    }
}
