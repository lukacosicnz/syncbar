import Foundation
import Testing
@testable import SyncCore

@Suite struct FolderPathCheckTests {
    private let existing = [Folder(id: "docs", label: "Docs", path: "/Users/sam/Documents/Work")]
    private func titles(_ path: String) -> [String] { FolderPathCheck.evaluate(path, existing: existing, home: "/Users/sam").map(\.title) }

    @Test(arguments: [
        ("", "Choose a folder"), ("Documents", "Choose a folder"),
        ("/Users/sam/Documents/Work", "Already syncing"), ("/users/sam/documents/work/", "Already syncing"),
        ("/Users/sam/Documents/Work/2026", "Inside another synced folder"), ("/Users/sam/Documents", "Contains a synced folder"),
        ("/", "System location"), ("/System/Library", "System location"), ("/Users/sam", "Your whole home folder"),
    ])
    func blocks(_ path: String, _ title: String) {
        let findings = FolderPathCheck.evaluate(path, existing: existing, home: "/Users/sam")
        #expect(findings.contains { $0.title == title && $0.severity == .blocking }, "\(findings)")
        #expect(findings.isBlocked)
    }

    @Test(arguments: [
        ("/Users/sam/Library/Mobile Documents/com~apple~CloudDocs/Notes", "Already synced by a cloud service"),
        ("/Users/sam/Library/CloudStorage/Dropbox/Work", "Already synced by a cloud service"), ("/Users/sam/Library/CloudStorage", "Already synced by a cloud service"),
        ("/Users/sam/Library/Application Support/Foo", "App data"),
        ("/Users/sam/Pictures/Photos Library.photoslibrary", "This is a package, not a folder"),
        ("/Volumes/Backup/Media", "On an external disk"), ("/volumes/Backup", "On an external disk"), ("/Users/sam/Downloads/Inbox", "macOS may ask for permission"),
    ])
    func warnsWithoutBlocking(_ path: String, _ title: String) {
        #expect(titles(path).contains(title))
        #expect(!FolderPathCheck.evaluate(path, existing: existing, home: "/Users/sam").isBlocked)
    }

    @Test func recognizesAFolderThatWasRemoved() {
        func titles(_ path: String) -> [String] { FolderPathCheck.evaluate(path, existing: existing, former: ["/Users/sam/Projects", "/Users/sam/Documents/Work"], home: "/Users/sam").map(\.title) }
        #expect(titles("/Users/sam/projects/") == ["Synced before"])
        #expect(titles("/Users/sam/Projects/One") == [])
        #expect(titles("/Users/sam/Documents/Work") == ["Already syncing", "macOS may ask for permission"])
    }

    @Test func pointsOutAnOfferWithTheSameName() {
        let offers = [IncomingRequest.folder(id: "x", label: "Projects", from: Wire.serverID, serverName: "box", isEncrypted: false)]
        #expect(FolderPathCheck.evaluate("/Users/sam/projects", existing: existing, offers: offers, home: "/Users/sam").map(\.title) == ["box offers a folder with this name"])
        #expect(FolderPathCheck.evaluate("/Users/sam/Projects", existing: existing, former: ["/Users/sam/Projects"], offers: offers, home: "/Users/sam").map(\.title) == ["Synced before"])
        #expect(FolderPathCheck.evaluate("/Users/sam/Music", existing: existing, offers: offers, home: "/Users/sam").isEmpty)
    }

    @Test func staysQuietAboutOrdinaryFoldersAndLookAlikes() {
        #expect(titles("/Users/sam/Projects").isEmpty)
        #expect(!titles("/Users/sam/Documents/Workshop").contains("Inside another synced folder"))
    }

    @Test func warnsAboutRepositoriesAndWorktrees() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appending(path: "app/.git/refs"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("gitdir: elsewhere".utf8).write(to: root.appending(path: ".git"))
        #expect(titles(root.path).contains("Git repository"))
        #expect(titles(root.appending(path: "app").path).contains("Git repository"))
        #expect(titles(root.appending(path: "app/.git/refs").path).contains("Inside Git data"))
    }

    @Test func looksWhereALinkLeads() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "links-\(UUID().uuidString)")
        let root = home.path(percentEncoded: false)
        try FileManager.default.createDirectory(at: home.appending(path: "Work/2026"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appending(path: "Shortcut"), withDestinationURL: home.appending(path: "Work"))
        defer { try? FileManager.default.removeItem(at: home) }
        func titles(_ path: String, existing: String) -> [String] { FolderPathCheck.evaluate(root + path, existing: [Folder(id: "x", label: "X", path: root + existing)], home: root).map(\.title) }
        #expect(titles("/Shortcut", existing: "/Work") == ["Already syncing"])
        #expect(titles("/Shortcut/2026", existing: "/Work") == ["Inside another synced folder"])
        #expect(titles("/Shortcut", existing: "/Work/2026") == ["Contains a synced folder"])
        #expect(titles("/Shortcut", existing: "/Shortcut") == ["Already syncing"])
    }

    @Test func aNameThatStartsLikeAProtectedOneIsNotProtected() {
        #expect(["Documents", "Documents/", "Documents/Work", "Library/Mobile Documents/x"].allSatisfy { FolderFailure.isProtected("/Users/sam/" + $0, home: "/Users/sam") })
        #expect(!["Documents-Archive", "Desktop 2/x", "Library"].contains { FolderFailure.isProtected("/Users/sam/" + $0, home: "/Users/sam") })
    }

    /// The name comes from a server, which could be after what's in a folder of this Mac.
    @Test func neverSuggestsAFolderThatIsAlreadyThere() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "suggestions-\(UUID().uuidString)")
        for name in ["Documents", "Photos", "Photos 2", ".ssh"] { try FileManager.default.createDirectory(at: home.appending(path: name), withIntermediateDirectories: true) }
        try FileManager.default.createSymbolicLink(at: home.appending(path: "Elsewhere"), withDestinationURL: home.appending(path: "gone"))
        defer { try? FileManager.default.removeItem(at: home) }
        let root = home.path(percentEncoded: false)
        func suggestion(_ name: String, _ former: String? = nil) -> String { FolderPathCheck.suggestion(for: name, former: former, home: root).replacing(root + "/", with: "") }

        #expect(suggestion("Music") == "Music")
        #expect(suggestion("Documents") == "Documents 2")
        #expect(suggestion("documents") == "documents 2")
        #expect(suggestion("Photos") == "Photos 3")
        #expect(suggestion("Elsewhere") == "Elsewhere 2")
        #expect(suggestion(".ssh") == "ssh")
        #expect(suggestion("../../etc") == "-..-etc")
        #expect(suggestion("a/b\n") == "a-b-")
        #expect(suggestion("...") == "Synced Folder" && suggestion("") == "Synced Folder")
        #expect(suggestion("Documents", root + "/Documents") == "Documents", "this Mac knows where it was")
    }
}
