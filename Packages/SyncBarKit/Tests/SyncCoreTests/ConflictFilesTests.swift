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
        try body(root, files, ConflictedFile(folderID: "docs", folderName: "Docs", path: "a.txt", conflictPath: copy, current: .init(), other: .init()))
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
            #expect(try contents(root) == [conflict.conflictPath: "other"])
            try files.resolve(conflict, .useConflictCopy)
            #expect(try contents(root) == ["a.txt": "other"])
        }
    }
}
