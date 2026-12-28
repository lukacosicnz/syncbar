import Foundation
import Testing
@testable import SyncCore

@Suite struct ConflictFilesTests {
    /// A folder with a conflict, and a trash of its own.
    private func withConflict(current: Bool = true, _ body: (URL, FolderFiles, ConflictedFile) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "conflict-\(UUID().uuidString)")
        let trash = root.appending(path: ".trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let copy = "a.sync-conflict-20261225-120000-CLV65TA.txt"
        if current { try Data("current".utf8).write(to: root.appending(path: "a.txt")) }
        try Data("other".utf8).write(to: root.appending(path: copy))
        let files = FolderFiles(root: root) { url in
            let place = trash.appending(path: url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: place)
            return place
        }
        try body(root, files, ConflictedFile(folderID: "docs", folderName: "Docs", path: "a.txt", conflictPath: copy,
                                             current: files.version(at: root.appending(path: "a.txt")), other: files.version(at: root.appending(path: copy))))
    }
    private func contents(_ root: URL) throws -> [String: String] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent != ".trash" }
            .reduce(into: [:]) { $0[$1.lastPathComponent] = try String(contentsOf: $1, encoding: .utf8) }
    }

    @Test func keepsTheVersionThatWasChosen() throws {
        try withConflict { root, files, conflict in
            try files.resolve(conflict, .keepCurrent)
            #expect(try contents(root) == ["a.txt": "current"])
            #expect(try contents(root.appending(path: ".trash")).values.sorted() == ["other"])
        }
        try withConflict { root, files, conflict in
            try files.resolve(conflict, .useConflictCopy)
            #expect(try contents(root) == ["a.txt": "other"])
            #expect(try contents(root.appending(path: ".trash")) == ["a.txt": "current"])
        }
    }

    @Test func keepsBothWithoutTrashingOrOverwriting() throws {
        try withConflict { root, files, conflict in
            try files.resolve(conflict, .keepBoth)
            #expect(try contents(root) == ["a.txt": "current", "a.saved-20261225-120000-CLV65TA.txt": "other"])
            #expect(try contents(root.appending(path: ".trash")).isEmpty)
            #expect(ConflictedFile.parse(conflict.savedCopyName) == nil)
        }
        try withConflict { root, files, conflict in
            try Data("existing".utf8).write(to: root.appending(path: conflict.savedCopyName))
            #expect(throws: (any Error).self) { try files.resolve(conflict, .keepBoth) }
            #expect(try contents(root) == ["a.txt": "current", conflict.conflictPath: "other", conflict.savedCopyName: "existing"])
        }
    }

    @Test func protectsGitDataEvenIfTheCallerBypassesTheInterface() throws {
        #expect(IgnorePreset.suggested.contains(.git))
        #expect(IgnorePreset.git.patterns == [".git"])
        #expect(ConflictedFile.gitDirectory(in: "repo/.git/refs/stash") == "repo/.git")
        #expect(ConflictedFile.gitDirectory(in: ".git/objects/65/a") == ".git")
        #expect(ConflictedFile.gitDirectory(in: "Worktrees/job/.GIT") == "Worktrees/job/.GIT")
        for path in [".gitignore", ".github/workflows/build.yml", "docs/git/notes.txt", "repo.git/config", ".gitattributes"] {
            #expect(ConflictedFile.gitDirectory(in: path) == nil)
        }
        try withConflict { root, files, conflict in
            let directory = root.appending(path: "Project/.git/refs")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var git = conflict
            git.path = "Project/.git/refs/stash"
            git.conflictPath = git.path + ".sync-conflict-20261225-120000-CLV65TA"
            for (old, new) in [(conflict.path, git.path), (conflict.conflictPath, git.conflictPath)] {
                try FileManager.default.moveItem(at: root.appending(path: old), to: root.appending(path: new))
            }
            for choice in [ConflictChoice.keepBoth, .keepCurrent, .useConflictCopy] {
                #expect(throws: ActionError.self) { try files.resolve(git, choice) }
            }
            #expect(try contents(directory) == ["stash": "current", "stash.sync-conflict-20261225-120000-CLV65TA": "other"])
            #expect(try contents(root.appending(path: ".trash")).isEmpty)
        }
    }

    @Test func suggestsOnlyLiteralRepositoryRules() throws {
        try withConflict { _, _, file in
            var conflict = file
            conflict.path = "Apps/Project A/.git/refs/stash"
            #expect(conflict.repositoryIgnorePattern == "/Apps/Project A")
            for path in [".git/HEAD", "src/main.swift", "repo*/.git/index", "a\nb/.git/refs/stash", "name[1]/.git/HEAD", "a/../b/.git/logs/HEAD"] {
                conflict.path = path
                #expect(conflict.repositoryIgnorePattern == nil)
            }
        }
    }

    @Test func staleDecisionsCannotTrashNewVersions() throws {
        for current in [true, false] {
            try withConflict(current: current) { root, files, conflict in
                try Data("just arrived".utf8).write(to: root.appending(path: conflict.path))
                #expect(throws: ActionError.self) { try files.resolve(conflict, .useConflictCopy) }
                #expect(try contents(root) == ["a.txt": "just arrived", conflict.conflictPath: "other"])
            }
        }
        try withConflict { root, files, conflict in
            try Data("changed on another device".utf8).write(to: root.appending(path: conflict.conflictPath))
            #expect(throws: ActionError.self) { try files.resolve(conflict, .keepCurrent) }
            #expect(try contents(root.appending(path: ".trash")).isEmpty)
        }
    }

    /// Whoever can write to the folder chooses the names in it.
    @Test func onlyEverTouchesFilesInTheFolder() throws {
        try withConflict { root, files, conflict in
            try FileManager.default.createDirectory(at: root.appending(path: "sub"), withIntermediateDirectories: true)
            try Data("inside".utf8).write(to: root.appending(path: "sub/b.txt"))
            func use(_ original: String, _ copy: String) throws {
                try files.resolve(ConflictedFile(folderID: "docs", folderName: "Docs", path: original, conflictPath: copy, current: .init(), other: .init()), .useConflictCopy)
            }
            for path in ["sub/.", ".", "", "sub/", "sub/..", "../a.txt", "/a.txt", "sub//b.txt", "sub"] {
                #expect(throws: ActionError.self, "\(path)") { try use(path, conflict.conflictPath) }
            }
            // A link to somewhere else, with a file in it that looks as if it were in the folder.
            let elsewhere = root.appending(path: ".trash")
            try Data("private".utf8).write(to: elsewhere.appending(path: "c.txt"))
            try FileManager.default.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: elsewhere)
            #expect(throws: ActionError.self) { try use("link/c.txt", conflict.conflictPath) }
            #expect(!files.touch("link/c.txt") && files.touch("a.txt") && files.touch("sub/b.txt"))
            #expect(try contents(elsewhere) == ["c.txt": "private"])
            #expect(try contents(root.appending(path: "sub")) == ["b.txt": "inside"])
        }
    }

    /// The deletion would reach every server.
    @Test func neverThrowsAwayTheOnlyVersion() throws {
        try withConflict(current: false) { root, files, conflict in
            #expect(throws: ActionError.self) { try files.resolve(conflict, .keepCurrent) }
            #expect(throws: ActionError.self) { try files.resolve(conflict, .keepBoth) }
            #expect(try contents(root) == [conflict.conflictPath: "other"])
            try files.resolve(conflict, .useConflictCopy)
            #expect(try contents(root) == ["a.txt": "other"])
        }
    }
}
