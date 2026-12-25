import Foundation
import Testing
@testable import EngineKit

@Suite(.enabled(if: Official.binary != nil)) struct SignatureTests {
    private let sandbox: Sandbox
    private let binary: URL

    init() throws {
        sandbox = try Sandbox()
        binary = sandbox("syncthing")
        try FileManager.default.copyItem(at: #require(Official.binary), to: binary)
    }

    private func refusal(_ file: URL) -> String? {
        do { try BinarySignature.verify(file) } catch { return error.localizedDescription }
        return nil
    }

    @Test func acceptsTheOfficialBuild() async throws {
        try BinarySignature.verify(binary)
        #expect(await EngineManager.version(of: binary)?.hasPrefix("v") == true)
    }

    /// A single architecture is what Syncthing replaces the universal build with when it updates itself.
    @Test(arguments: ["arm64", "x86_64"]) func acceptsASingleArchitecture(_ architecture: String) async throws {
        let thin = sandbox("thin")
        let result = await Command.run(Command(program: "/usr/bin/lipo", arguments: ["-thin", architecture, binary.path, "-output", thin.path]))
        try #require(result.succeeded, "\(result.text)")
        try BinarySignature.verify(thin)
    }

    @Test(arguments: [0.25, 0.8]) func noticesASingleChangedByte(at position: Double) throws {
        let handle = try FileHandle(forUpdating: binary) // Once in the Intel half, once in the Apple silicon half.
        let offset = UInt64(Double(try handle.seekToEnd()) * position)
        try handle.seek(toOffset: offset)
        let byte = try #require(try handle.read(upToCount: 1)?.first)
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data([byte ^ 0xFF]))
        try handle.close()
        #expect(refusal(binary)?.contains("damaged or was changed") == true)
    }

    @Test func refusesImpostors() async throws {
        let impostor = sandbox("impostor/syncthing")
        try FileManager.default.createDirectory(at: impostor.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(filePath: "/bin/echo"), to: impostor)
        #expect(refusal(impostor)?.contains("someone other than the Syncthing project") == true, "signed by Apple, but not as Syncthing")
        let signed = await Command.run(Command(program: "/usr/bin/codesign", arguments: ["--force", "--sign", "-", "--identifier", "syncthing", impostor.path]))
        try #require(signed.succeeded, "\(signed.text)")
        #expect(refusal(impostor)?.contains("someone other than the Syncthing project") == true)
    }

    @Test func refusesUnsignedCutOffAndMissingFiles() async throws {
        let handle = try FileHandle(forWritingTo: binary)
        try handle.truncate(atOffset: 5_000_000)
        #expect(refusal(binary) != nil)
        #expect(refusal(try sandbox.write("#!/bin/sh\n", to: "script"))?.contains("isn’t signed at all") == true)
        #expect(refusal(sandbox("nowhere"))?.contains("missing") == true)
    }
}
