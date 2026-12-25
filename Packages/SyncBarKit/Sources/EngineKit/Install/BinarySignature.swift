import Foundation
import Security

/// The last line of defense: whatever file ends up being run must have been signed by the Syncthing project.
enum BinarySignature {
    /// Signed with an Apple-issued certificate of Kastelo AB, the company behind Syncthing's Mac builds.
    private static let requirement = #"anchor apple generic and identifier "syncthing" and certificate leaf[subject.OU] = "LQE5SYM783""#

    /// Checks every byte of every architecture in the file. Takes about a tenth of a second.
    static func verify(_ binary: URL) throws(EngineError) {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        try check(SecStaticCodeCreateWithPath(binary as CFURL, [], &code))
        try check(SecRequirementCreateWithString(Self.requirement as CFString, [], &requirement))
        guard let code, let requirement else { throw .untrustedSignature("The signature can’t be read.") }
        // Without the network, so that being offline neither slows this down nor changes the outcome.
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures).union(.noNetworkAccess)
        try check(SecStaticCodeCheckValidity(code, flags, requirement))
    }

    private static func check(_ status: OSStatus) throws(EngineError) {
        switch status {
        case errSecSuccess: return
        case errSecCSStaticCodeNotFound: throw .untrustedSignature("The file is missing.")
        case errSecCSUnsigned: throw .untrustedSignature("It isn’t signed at all.")
        case errSecCSReqFailed: throw .untrustedSignature("It was signed by someone other than the Syncthing project.")
        case errSecCSSignatureFailed, errSecCSBadMainExecutable: throw .untrustedSignature("The file is damaged or was changed after it was signed.")
        default: throw .untrustedSignature((SecCopyErrorMessageString(status, nil) as String?).map { "macOS says: \($0)." } ?? "Error \(status).")
        }
    }
}
