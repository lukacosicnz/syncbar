import Foundation

/// A Syncthing device ID in canonical form (`XXXXXXX-XXXXXXX-…`, eight groups of seven).
///
/// People paste these out of terminals, chat messages and screenshots, so parsing is forgiving about
/// case, spaces, missing dashes and the usual look-alikes (0/O, 1/I, 8/B), and strict about the
/// embedded check digits. A typo is caught before it reaches Syncthing.
public struct DeviceID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public enum ParseError: Error, Equatable, Sendable {
        case empty
        case wrongLength(Int)
        case invalidCharacter(Character)
        /// 1-based index of the 14-character block whose check digit does not match.
        case checksumMismatch(block: Int)
    }

    /// Wraps an ID that came from Syncthing itself and is therefore already canonical.
    public init(trusted rawValue: String) { self.rawValue = rawValue }

    public init(parsing input: String) throws(ParseError) {
        var symbols: [Character] = []
        for character in input.uppercased() where !character.isWhitespace && character != "-" {
            let normalized: Character = switch character {
            case "0": "O"
            case "1": "I"
            case "8": "B"
            default: character
            }
            guard Self.alphabet.contains(normalized) else { throw .invalidCharacter(character) }
            symbols.append(normalized)
        }
        guard !symbols.isEmpty else { throw .empty }

        switch symbols.count {
        case 56:
            for block in 0..<4 {
                let slice = symbols[(block * 14)..<(block * 14 + 14)]
                guard Self.checkDigit(slice.dropLast()) == slice.last else { throw .checksumMismatch(block: block + 1) }
            }
        case 52: // Without check digits: add them.
            symbols = (0..<4).flatMap { block -> [Character] in
                let slice = symbols[(block * 13)..<(block * 13 + 13)]
                return slice + [Self.checkDigit(slice)]
            }
        default:
            throw .wrongLength(symbols.count)
        }

        rawValue = stride(from: 0, to: 56, by: 7).map { String(symbols[$0..<($0 + 7)]) }.joined(separator: "-")
    }

    /// The first group, which Syncthing also uses to refer to a device in file metadata (`modifiedBy`).
    public var short: String { String(rawValue.prefix(7)) }
    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    private static let alphabet: [Character] = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    /// Luhn mod 32, matching `lib/protocol/luhn.go`.
    private static func checkDigit(_ symbols: some Sequence<Character>) -> Character {
        var factor = 1
        var sum = 0
        for symbol in symbols {
            let addend = factor * (alphabet.firstIndex(of: symbol) ?? 0)
            factor = factor == 2 ? 1 : 2
            sum += addend / 32 + addend % 32
        }
        return alphabet[(32 - sum % 32) % 32]
    }
}

extension DeviceID.ParseError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .empty: "Enter a device ID."
        case .wrongLength(let count): "A device ID has 56 letters and digits. This one has \(count)."
        case .invalidCharacter(let character): "“\(character)” can’t appear in a device ID. Only letters A–Z and digits 2–7 are used."
        case .checksumMismatch(let block): "There’s a typo in this device ID, around groups \(block * 2 - 1) and \(block * 2). Copy it again to be safe."
        }
    }
}
