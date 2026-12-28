import Foundation

/// Looks for trouble before a folder is shared, instead of explaining it afterwards. Works on paths and
/// attributes only and never lists a folder's contents, which could trigger a privacy prompt.
public enum FolderPathCheck {
    public struct Finding: Sendable, Equatable, Identifiable {
        public enum Severity: Sendable { case blocking, warning, note }
        public var severity: Severity
        public var title: String
        public var message: String
        public var id: String { title + message }

        /// For a folder that a server offers, if the place for it isn't empty.
        public static func exists(offeredBy server: String) -> Finding {
            Finding(severity: .note, title: "This folder already exists", message: "Its files and those from \(server) are combined. Where they differ, both versions are kept.")
        }
    }

    /// - Parameters:
    ///   - folders: folders already being synced, leaving out the one being edited.
    ///   - former: places that were synced before.
    ///   - offers: folders that servers offer.
    public static func evaluate(_ path: String, existing folders: [Folder], former: [String] = [], offers: [IncomingRequest] = [], home: String = NSHomeDirectory()) -> [Finding] {
        let chosen = normalized(path)
        // Syncthing follows a link here, so where it leads counts as well.
        let target = (chosen as NSString).resolvingSymlinksInPath, places = [chosen, target]
        var findings: [Finding] = []
        func add(_ severity: Finding.Severity, _ title: String, _ message: String) { findings.append(Finding(severity: severity, title: title, message: message)) }

        guard target.hasPrefix("/") else {
            add(.blocking, "Choose a folder", "Pick a folder on this Mac to sync.")
            return findings
        }

        for folder in folders {
            let other = normalized(folder.path)
            if places.contains(where: { isSame($0, other) }) { add(.blocking, "Already syncing", "“\(folder.name)” already uses this folder.") }
            else if places.contains(where: { contains(other, $0) }) { add(.blocking, "Inside another synced folder", "This folder is part of “\(folder.name)”, so it’s already being synced.") }
            else if places.contains(where: { contains($0, other) }) { add(.blocking, "Contains a synced folder", "“\(folder.name)” is inside this folder. Syncing both would copy the same files twice.") }
        }

        let homePath = (normalized(home) as NSString).resolvingSymlinksInPath
        let library = homePath + "/Library"
        if isSame(target, "/") || isSame(target, "/Users") || isSame(target, "/System") || isSame(target, "/Volumes") || contains("/System", target) {
            add(.blocking, "System location", "This location belongs to macOS and can’t be synced.")
        } else if isSame(target, homePath) {
            add(.blocking, "Your whole home folder", "It includes app data that changes constantly and breaks when copied. Choose a folder inside it, such as Documents.")
        } else if contains(library + "/Mobile Documents", target) || isSame(target, library + "/Mobile Documents") || contains(library + "/CloudStorage", target) || isSame(target, library + "/CloudStorage") {
            add(.warning, "Already synced by a cloud service", "Files that iCloud or another service keeps online only can’t be read here, and two services changing the same files can cause conflicts.")
        } else if contains(library, target) || isSame(target, library) {
            add(.warning, "App data", "Apps keep live databases in Library. Copying them while an app is running can damage them.")
        }

        if ConflictedFile.gitDirectory(in: target) != nil {
            add(.warning, "Inside Git data", "Git updates several files together. Syncing them separately can damage the repository. Choose a different folder.")
        } else if !findings.isBlocked, FileManager.default.fileExists(atPath: target + "/.git") {
            add(.warning, "Git repository", "Keep .git excluded on both devices. In Folder Settings, turn on automatic Git Handoff to create a missing checkout after the files sync.")
        }

        let packages = ["photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "sparsebundle", "app"]
        if let ext = target.split(separator: "/").lazy.map({ ($0 as NSString).pathExtension.lowercased() }).first(where: { packages.contains($0) }) {
            add(.warning, "This is a package, not a folder", "A “.\(ext)” package only works when all of its parts match. Close the app that uses it before syncing, on both sides.")
        }

        if !findings.isBlocked, former.contains(where: { old in places.contains { isSamePlace(old, $0) } }) {
            add(.note, "Synced before", "It continues with the copies on your servers. Files that only one side has are copied to the other.")
        } else if !findings.isBlocked {
            for case .folder(_, let label, _, let server, _) in offers where label.compare((chosen as NSString).lastPathComponent, options: .caseInsensitive) == .orderedSame {
                add(.warning, "\(server) offers a folder with this name", "To sync with that one, choose it from the offered folders instead. Otherwise this becomes a second folder on the server.")
            }
        }
        if contains("/Volumes", target) {
            let volume = target.split(separator: "/").dropFirst().first.map(String.init) ?? "The disk"
            add(.note, "On an external disk", "Syncing pauses while “\(volume)” isn’t connected and continues when it’s back.")
        }
        if ["Desktop", "Documents", "Downloads"].contains(where: { isSame(target, homePath + "/" + $0) || contains(homePath + "/" + $0, target) }) {
            add(.note, "macOS may ask for permission", "This location is protected. Allow access for Syncthing if you’re asked.")
        }

        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: target, isDirectory: &isDirectory), !isDirectory.boolValue {
            add(.blocking, "That’s a file", "Choose a folder instead.")
        }
        return findings
    }

    /// Where a folder goes that a server offers: back to where it was on this Mac, or else into the home folder.
    ///
    /// Its name is up to the server. If there's already something with that name here, another one is suggested,
    /// because everything in the folder would be sent to the server. Whoever wants that can still choose it.
    public static func suggestion(for name: String, former: String?, home: String = NSHomeDirectory()) -> String {
        if let former { return former }
        let clean = String(name.map { $0 == "/" || $0 == ":" || $0.unicodeScalars.contains { $0.properties.generalCategory == .control } ? "-" : $0 }.drop { $0 == "." || $0.isWhitespace }.prefix(100))
            .trimmingCharacters(in: .whitespaces)
        let base = home + "/" + (clean.isEmpty ? "Synced Folder" : clean)
        func isTaken(_ path: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: path)) != nil }
        guard isTaken(base) else { return base }
        return (2...).lazy.map { "\(base) \($0)" }.first { !isTaken($0) } ?? base
    }

    static func isSamePlace(_ a: String, _ b: String) -> Bool { isSame(normalized(a), normalized(b)) }

    /// macOS volumes are case-insensitive by default, so "~/documents" and "~/Documents" are one folder.
    private static func isSame(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
    private static func contains(_ parent: String, _ child: String) -> Bool {
        child.count > parent.count && child.lowercased().hasPrefix(parent == "/" ? "/" : parent.lowercased() + "/")
    }
    private static func normalized(_ path: String) -> String {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        let standard = (expanded as NSString).standardizingPath
        return standard.count > 1 && standard.hasSuffix("/") ? String(standard.dropLast()) : standard
    }
}

extension [FolderPathCheck.Finding] {
    public var isBlocked: Bool { contains { $0.severity == .blocking } }
}
