import Foundation

/// A Syncthing version such as `v2.2.0` or `v2.3.0-rc.1`, in the order they were released.
struct EngineVersion: Sendable, Comparable {
    private var numbers: [Int]
    /// Whatever follows the dash. A version without it is the finished one.
    private var prerelease: [String]

    init?(_ text: String) {
        guard let match = text.wholeMatch(of: /v?(\d+(?:\.\d+)*)(?:-([0-9A-Za-z.\-]+))?(?:\+.*)?/) else { return nil }
        numbers = match.1.split(separator: ".").compactMap { Int($0) }
        prerelease = match.2?.split(separator: ".").map(String.init) ?? []
    }

    static func < (left: Self, right: Self) -> Bool {
        for index in 0..<max(left.numbers.count, right.numbers.count) {
            let (a, b) = (index < left.numbers.count ? left.numbers[index] : 0, index < right.numbers.count ? right.numbers[index] : 0)
            if a != b { return a < b }
        }
        if left.prerelease.isEmpty || right.prerelease.isEmpty { return !left.prerelease.isEmpty && right.prerelease.isEmpty }
        for (a, b) in zip(left.prerelease, right.prerelease) where a != b {
            return switch (Int(a), Int(b)) {
            case (let a?, let b?): a < b
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a < b
            }
        }
        return left.prerelease.count < right.prerelease.count
    }
}
