import Foundation
import SyncthingKit
import Testing
@testable import SyncCore

struct GitHandoffRuleTests {
    private func list(_ lines: [String], expanded: [String]) throws -> IgnoreList {
        let data = try JSONEncoder().encode(["ignore": lines, "expanded": expanded])
        return try JSONDecoder().decode(IgnoreList.self, from: data)
    }

    @Test(arguments: ["/absolute", "extra//slash", "repo/", "..", "x/../y", "./repo", ".git", ".GIT/logs",
                      "x/.stfolder", "x/.stversions", ".stignore", "*", "foo?", "a[b]", "a{b,c}", "a\\b", "a\n!.git", "a\0b"])
    func rejectsPatternsAndTraversal(_ path: String) {
        #expect(throws: ActionError.self) { try GitHandoffRule(path: path) }
    }

    @Test func checksTheEffectiveMatchersInOrder() throws {
        let rule = try GitHandoffRule(path: "Apps/Test Repo")
        let scoped = ["/Apps/Test Repo/.git", "/Apps/Test Repo/.git/**"]
        let mac = ["(?i)/apps/test repo/.git", "(?i)/apps/test repo/.git/**"]
        let include = ["#include sync-ignore.txt"]
        #expect(rule.literal == scoped[0])
        #expect(try rule.protects(list(include, expanded: scoped)))
        #expect(try rule.protects(list(include, expanded: mac + ["(?i)!.git"])))
        #expect(try rule.installing(in: list(include, expanded: mac)) == nil)
        for expanded in [[], [scoped[0]], [scoped[1]], ["/.git", "/.git/**"], ["/apps/test repo/.git", "/apps/test repo/.git/**"],
                         ["(?i)!.git"] + mac, ["(?d)(?i)**/.git"] + mac, ["!/Apps/Test Repo/.git/HEAD"] + scoped] {
            #expect(try !rule.protects(list([rule.literal], expanded: expanded)))
        }
        let broad = try list([".git"], expanded: [".git", "**/.git", ".git/**", "**/.git/**"])
        #expect(try rule.installing(in: broad) == nil)
        #expect(try GitHandoffRule(path: "").installing(in: broad) == nil)
    }

    @Test func sharedIgnoresKeepTheSpellingFromTheCaseSensitiveDevice() throws {
        let mac = try list([], expanded: ["(?d)(?i)deriveddata", "(?i)/app/pods", "(?i)mac-only", "(?i)!.env", "(?i)after"])
        let linux = try list([], expanded: ["(?d)DerivedData", "/App/Pods", "linux-only", "after"])
        #expect(GitHandoffRule.commonLiterals(mac, linux) == ["/App/Pods", "DerivedData"])
        #expect(GitHandoffRule.commonLiterals(linux, mac) == ["/App/Pods", "DerivedData"])
    }

    @Test func preservesDirectivesAndMovesAnOverriddenRuleAheadOfIncludes() throws {
        let rule = try GitHandoffRule(path: "")
        let original = ["// keep", "#escape=|", "", "#include sync-ignore.txt", "/.git", "tmp"]
        let rules = try list(original, expanded: ["!.git", "/.git", "/.git/**", "tmp"])
        #expect(try rule.installing(in: rules) == ["// keep", "#escape=|", "", "/.git", "#include sync-ignore.txt", "tmp"])
        let unsafe = try list(["#escape=."], expanded: [])
        #expect(throws: ActionError.self) { try rule.installing(in: unsafe) }
    }
}
