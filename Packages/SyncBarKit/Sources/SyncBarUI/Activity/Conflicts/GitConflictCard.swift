import SwiftUI
import SyncCore

/// Git stores one repository across many interdependent files. Inspect them together, never pick winners.
struct GitConflictCard: View {
    var folder: Folder
    var files: [ConflictedFile]
    var refresh: () -> Void

    @Environment(AppModel.self) private var model
    @Environment(WindowRouter.self) private var router

    var body: some View {
        let repositories = Dictionary(grouping: files) { $0.gitDirectory ?? "" }
        let gitRules = repositories.keys.compactMap(gitRule).sorted()
        let wholeRepositories = repositories.values.compactMap { $0.first?.repositoryIgnorePattern }.sorted()
        Card(padding: 0) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label {
                            Text("Git data in \(folder.name)").font(.headline)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.caution)
                        }
                        Spacer()
                        Text(files.count == 1 ? "1 conflict" : "\(files.count) conflicts").foregroundStyle(.secondary)
                        Button("Refresh", systemImage: "arrow.clockwise", action: refresh).labelStyle(.iconOnly).help("Refresh conflicts")
                    }
                    Text("Git updates .git even when you aren’t editing. Replacing individual files can break a repository or hide a stash, so these copies are read-only in SyncBar.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(14)
                ForEach(repositories.keys.sorted(), id: \.self) { directory in
                    Divider()
                    repository(directory, files: repositories[directory] ?? [])
                }
                Divider()
                VStack(alignment: .leading, spacing: 7) {
                    Text("Protect your work on both devices").font(.headline)
                    Text("1. Stop edits and agents. Pause sync and back up both copies of each repository outside the shared folder, including the hidden .git folder.")
                    if gitRules.count == repositories.count {
                        Text("2. While paused, put these rules first in Ignore Patterns on both devices. This keeps each .git folder local while your working files can still sync.")
                        rules(gitRules)
                    } else {
                        Text("2. Keep sync paused until each .git folder is excluded on both devices. SyncBar can’t generate safe rules for all of these paths.")
                    }
                    Text("3. Check branches and stashes on both devices. Recover missing work, move verified conflict copies outside the share and run \(Text(verbatim: "git fsck --full").monospaced()) in each checkout. Keep your backups.")
                    if gitRules.count == repositories.count {
                        Text("4. Once both checkouts are healthy and match, resume sync and enable Git Handoff for each. You can then switch without committing or pushing.")
                    }
                    controls
                    manualSync(wholeRepositories, count: repositories.count)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(14)
            }
        }
    }

    private var controls: some View {
        HStack {
            Button(folder.isPaused ? "Resume \(folder.name)" : "Pause \(folder.name)", systemImage: folder.isPaused ? "play.fill" : "pause.fill") {
                FolderMenu.setPaused(!folder.isPaused, folder.id, model)
            }
            .disabled(model.isRunning(.folder(folder.id)) || !model.snapshot.engine.isRunning)
            .help("Affects the entire synced folder on this Mac")
            Button("Edit Patterns on This Mac…") { router.openSettings(.folders, .ignorePatterns(folderID: folder.id)) }
                .disabled(!model.snapshot.engine.isRunning)
            Button("Git Handoff…") { router.openSettings(.folders, .gitHandoff(folderID: folder.id)) }
        }
        .padding(.top, 4)
    }

    private func gitRule(_ directory: String) -> String? {
        guard !directory.hasPrefix("/"), directory == ".git" || directory.hasSuffix("/.git") else { return nil }
        let path = directory == ".git" ? "" : String(directory.dropLast("/.git".count))
        return try? GitHandoffRule(path: path).literal
    }

    private func rules(_ patterns: [String]) -> some View {
        let text = patterns.joined(separator: "\n")
        return HStack {
            Text(verbatim: text).font(.callout.monospaced()).textSelection(.enabled)
            Spacer()
            CopyButton(title: patterns.count == 1 ? "Copy Rule" : "Copy Rules", text: text).controlSize(.small)
        }
        .padding(8)
        .background(.quaternary, in: .rect(cornerRadius: 8))
    }

    private func manualSync(_ patterns: [String], count: Int) -> some View {
        DisclosureGroup("Use Git alone and stop syncing these repositories") {
            VStack(alignment: .leading, spacing: 7) {
                if patterns.count == count {
                    Text("Before resuming, paste these rules into Ignore Patterns on both devices to exclude the entire repositories. Use Git to share changes.")
                    rules(patterns)
                } else {
                    Text("Stop syncing each entire repository on both devices. If the repository is the shared folder itself, stop sharing that folder. Use Git to share changes.")
                }
                Text("Ignoring files leaves existing copies on disk.").font(.callout).foregroundStyle(.secondary)
            }
            .padding(.top, 4)
        }
        .padding(.top, 6)
    }

    private func repository(_ directory: String, files: [ConflictedFile]) -> some View {
        let path = ItemPath(directory).location(in: folder.name)
        return DisclosureGroup {
            ForEach(files) { file in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                        Text(verbatim: ItemPath(file.conflictPath).name).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .textSelection(.enabled)
                    Spacer()
                    Button("Show in Finder") { Finder.reveal(file.availableFiles.compactMap { model.snapshot.url(of: $0) }) }
                        .disabled(file.availableFiles.isEmpty)
                        .controlSize(.small)
                }
                .padding(.vertical, 4)
            }
        } label: {
            HStack {
                Label { Text(verbatim: path).fontWeight(.medium).lineLimit(1).truncationMode(.middle) } icon: { Image(systemName: "arrow.triangle.branch") }
                Spacer()
                Text(files.count == 1 ? "1 copy" : "\(files.count) copies").foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}
