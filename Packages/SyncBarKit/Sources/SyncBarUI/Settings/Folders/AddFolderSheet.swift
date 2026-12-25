import SwiftUI
import SyncCore
import SyncthingKit

/// Adds a folder of this Mac, or one that a server offers.
struct AddFolderSheet: View {
    private struct Offer {
        var request: IncomingRequest
        var server: String
        /// The server can't read the folder. With its password this Mac can.
        var isEncrypted: Bool
    }

    private let offer: Offer?
    @State private var draft: FolderDraft
    @State private var presets: Set<IgnorePreset> = [.macOS]
    /// Opens the encrypted copy that a server offers.
    @State private var password = ""
    @State private var isAdding = false
    @State private var isDropTarget = false
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    init(path: String?) {
        let path = path ?? ""
        self.init(offer: nil, draft: FolderDraft(label: Self.name(for: path), path: path))
    }

    /// - Parameter former: where the folder was on this Mac before it was removed.
    init(request: IncomingRequest, former: String?) {
        guard case .folder(let id, let label, let device, let name, let isEncrypted) = request else {
            self.init(path: nil)
            return
        }
        let title = label.isEmpty ? id : label
        // Syncthing creates the folder if it doesn't exist yet.
        self.init(offer: Offer(request: request, server: name, isEncrypted: isEncrypted),
                  draft: FolderDraft(id: id, label: title, path: FolderPathCheck.suggestion(for: title, former: former), serverIDs: [device]))
    }

    private init(offer: Offer?, draft: FolderDraft) {
        self.offer = offer
        _draft = State(initialValue: draft)
    }

    private var findings: [FolderPathCheck.Finding] {
        draft.path.isEmpty ? [] : FolderPathCheck.evaluate(draft.path, existing: model.snapshot.folders, former: offer == nil ? model.snapshot.formerFolderPaths : [], offers: offer == nil ? model.snapshot.requests : [])
    }

    var body: some View {
        let findings = findings
        VStack(spacing: 0) {
            Form {
                Section {
                    FolderLocationRow(path: draft.path, isDropTarget: isDropTarget, choose: { Task { await choose() } })
                    ForEach(findings.telling) { FindingRow(finding: $0) }
                    if let offer, !findings.isBlocked, FileManager.default.fileExists(atPath: draft.path) {
                        let finding = FolderPathCheck.Finding.exists(offeredBy: offer.server)
                        NoticeRow(look: .symbol("info.circle.fill", .neutral), title: Text(verbatim: finding.title), message: Text(verbatim: finding.message))
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(offer == nil ? "Add a folder" : "Add “\(draft.label)”").font(.title3.weight(.semibold))
                        introduction.font(.body).foregroundStyle(.secondary)
                    }
                    .padding(.bottom, 4)
                }
                if isShort { encryptedOffer } else { choices }
            }
            .formStyle(.grouped)
            // The short version fits its contents; the long one scrolls.
            .scrollDisabled(isShort)
            .fixedSize(horizontal: false, vertical: isShort)
            .disabled(isAdding)

            if !isShort { Divider() }
            HStack {
                if isAdding { ProgressView().controlSize(.small) }
                Spacer()
                // Too late once it's being added: the folder would come anyway.
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(isAdding)
                Button("Add Folder") { Task { await add() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.path.isEmpty || trimmedName.isEmpty || findings.isBlocked || isAdding || !hasPassword)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 500, height: isShort ? nil : 610)
        .dropDestination(for: URL.self) { urls, _ in
            guard !isAdding, let folder = urls.first(where: \.isFolder) else { return false }
            use(folder)
            return true
        } isTargeted: { isDropTarget = $0 }
        .onAppear {
            // One server is the usual case, and leaving it out would be the exception with several, too.
            if draft.serverIDs.isEmpty { draft.serverIDs = Set(model.snapshot.servers.map(\.id)) }
        }
    }

    /// An encrypted copy only needs a place and its password.
    private var isShort: Bool { offer?.isEncrypted == true }

    private var introduction: Text {
        guard let offer else { return Text(model.snapshot.servers.count > 1 ? "Everything in it is copied to your servers and kept in sync." : "Everything in it is copied to your server and kept in sync.") }
        if offer.isEncrypted { return Text("\(offer.server) has an encrypted copy of this folder. With its password, you get the files back on this Mac.") }
        return Text("\(offer.server) offers this folder. Choose where to keep it on this Mac.")
    }

    /// Everything else can be changed on the folder's page once the files are here.
    private var encryptedOffer: some View {
        Section {
            LabeledContent("Password") { PasswordField(password: $password, prompt: "Required") }
        } footer: {
            Text("It’s the one the copy was encrypted with. A Mac that already syncs this folder shows it on the folder’s page in SyncBar’s settings.")
        }
    }

    @ViewBuilder private var choices: some View {
        Section {
            TextField("Name", text: $draft.label, prompt: Text("Name"))
            Picker(selection: $draft.direction) {
                ForEach(Folder.Direction.choices, id: \.self) { Text($0.title) }
            } label: {
                Text("Direction")
                Text(draft.direction.explanation)
            }
        }
        if !model.snapshot.servers.isEmpty {
            Section("Sync with") {
                ServerToggles(selection: $draft.serverIDs)
                if needsPassword {
                    NewPasswordRow(password: $draft.encryptionPassword, explanation: model.snapshot.reusesPassword
                        ? "The same one as for your other encrypted folders." : "SyncBar makes a strong one. You can copy it later on the folder’s page.")
                }
            }
        }
        Section("Leave out") {
            ForEach(IgnorePreset.allCases) { preset in
                Toggle(isOn: includes(preset)) {
                    Text(verbatim: preset.title)
                    Text(verbatim: preset.explanation)
                }
            }
        }
    }

    private var hasPassword: Bool {
        isShort ? !password.allSatisfy(\.isWhitespace) : !needsPassword || NewPasswordRow.isAcceptable(draft.encryptionPassword)
    }
    private var needsPassword: Bool { model.snapshot.servers.contains { $0.isUntrusted && draft.serverIDs.contains($0.id) } }

    private var trimmedName: String { draft.label.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func includes(_ preset: IgnorePreset) -> Binding<Bool> {
        Binding { presets.contains(preset) } set: { isOn in
            if isOn { presets.insert(preset) } else { presets.remove(preset) }
        }
    }

    private static func name(for path: String) -> String { (path as NSString).lastPathComponent }

    private func choose() async {
        guard let url = await FolderPicker.choose(prompt: offer == nil ? "Choose" : "Use This Folder", startingAt: draft.path.isEmpty ? nil : draft.path) else { return }
        use(url)
    }

    private func use(_ url: URL) {
        let path = url.path(percentEncoded: false)
        // A name the person typed stays; one that came from the previous folder doesn't.
        if draft.label.isEmpty || draft.label == Self.name(for: draft.path), draft.id == nil { draft.label = Self.name(for: path) }
        draft.path = path
    }

    private func add() async {
        isAdding = true
        defer { isAdding = false }
        var folder = draft
        folder.label = trimmedName
        folder.ignorePatterns = IgnorePreset.allCases.filter(presets.contains).flatMap(\.patterns)
        if !needsPassword { folder.encryptionPassword = nil }
        let isDone = await model.perform(.other("add-folder"), failureTitle: "Couldn’t add “\(folder.label)”") { [folder, offer, password] in
            if let offer, offer.isEncrypted { try await $0.accept(offer.request, path: folder.path, password: password) } else { try await $0.addFolder(folder) }
        }
        if isDone { dismiss() }
    }
}

/// The chosen folder, or a place to drop one.
private struct FolderLocationRow: View {
    var path: String
    var isDropTarget: Bool
    var choose: () -> Void

    var body: some View {
        Group {
            if path.isEmpty {
                VStack(spacing: 8) {
                    FileIcon(name: "", isDirectory: true, size: 44)
                    Text("Drag a folder here from Finder").foregroundStyle(.secondary)
                    Button("Choose Folder…", action: choose)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            } else {
                HStack(spacing: 10) {
                    FileIcon(name: "", isDirectory: true, size: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: (path as NSString).lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: (path as NSString).abbreviatingWithTildeInPath).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
                    }
                    Spacer(minLength: 8)
                    Button("Change…", action: choose)
                }
                .padding(.vertical, 2)
            }
        }
        .listRowBackground(isDropTarget ? Color.accentColor.opacity(0.18) : nil)
    }
}

extension [FolderPathCheck.Finding] {
    /// If the folder can't be used, the best reason why, which comes last. Otherwise everything worth knowing.
    var telling: Self { last { $0.severity == .blocking }.map { [$0] } ?? self }
}

private struct FindingRow: View {
    var finding: FolderPathCheck.Finding

    var body: some View {
        NoticeRow(look: .symbol(symbol, tone), title: Text(verbatim: finding.title), message: Text(verbatim: finding.message))
    }

    private var symbol: String {
        switch finding.severity {
        case .blocking: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .note: "info.circle.fill"
        }
    }
    private var tone: StatusTone {
        switch finding.severity {
        case .blocking: .critical
        case .warning: .caution
        case .note: .neutral
        }
    }
}
