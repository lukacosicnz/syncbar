import Foundation

/// Narrows every tab of the activity window down to a folder, a search, or both.
nonisolated struct ActivityFilter: Equatable, Sendable {
    var folderID: String?
    var search = ""

    init(folderID: String? = nil, search: String = "") {
        self.folderID = folderID
        self.search = search
    }

    var term: String { search.trimmingCharacters(in: .whitespaces) }
    var isActive: Bool { folderID != nil || !term.isEmpty }

    func matches(folderID: String, path: String) -> Bool {
        includes(folderID) && (term.isEmpty || path.localizedStandardContains(term))
    }

    func includes(_ folderID: String) -> Bool { self.folderID == nil || self.folderID == folderID }
}
