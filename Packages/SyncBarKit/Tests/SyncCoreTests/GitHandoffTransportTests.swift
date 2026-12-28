import Foundation
import ServerSetup
import Testing
@testable import SyncCore

@Suite struct GitHandoffTransportTests {
    @Test func sshConnectsNoninteractivelyAndProtectsTheHostKey() throws {
        let command = try GitHandoffTransport.command(on: SSHTarget(destination: "sam@agentbox", port: 2222))
        #expect(command.program == "/usr/bin/ssh")
        for option in ["-T", "BatchMode=yes", "StrictHostKeyChecking=yes", "ForwardAgent=no", "ClearAllForwardings=yes", "ControlPath=none"] {
            #expect(command.arguments.contains(option))
        }
        #expect(Array(command.arguments.dropLast().suffix(4)) == ["-p", "2222", "--", "sam@agentbox"])
        let remote = try #require(command.arguments.last)
        #expect(remote.hasPrefix("python3 -I "))
        #expect(!remote.contains("agentbox"))
        #expect(try GitHandoffTransport.command(on: SSHTarget(destination: "other")).arguments.last == remote)
    }

    @Test func refusesUnsafeAddressesBeforeStartingSSH() {
        for destination in ["", "-oProxyCommand=foo", "user@-option", "user@bad;name", "user@$(cmd)", "bad\nhost", "host:0"] {
            #expect(throws: ActionError.self) { try GitHandoffTransport.command(on: SSHTarget(destination: destination)) }
        }
        for port in [0, -1, 65536] {
            #expect(throws: ActionError.self) { try GitHandoffTransport.command(on: SSHTarget(destination: "box", port: port)) }
        }
    }

    @Test func deliversJSONWithoutShellExpansionAndDrainsBothPipes() async throws {
        // Fill stdout before reading a request larger than the pipe buffer.
        let script = """
        import json, sys
        assert sys.flags.isolated
        sys.stdout.write(' ' * 200000)
        sys.stdout.flush()
        json.dump(json.load(sys.stdin), sys.stdout)
        """
        let input = ["path": "Quotes ' \" $(echo) ; abc\n🛟/ä", "pack": String(repeating: "abcd", count: 512_000)]
        let output = try await GitHandoffTransport.run(script: script, request: JSONEncoder().encode(input), on: nil)
        #expect(try JSONDecoder().decode([String: String].self, from: output) == input)
    }

    @Test func neverTrustsPartialOutputOrExposesDiagnostics() async {
        let script = """
        import sys
        print("private data" * 50000, file=sys.stderr)
        print('{"success":true}')
        sys.exit(1)
        """
        let failure = await #expect(throws: ActionError.self) {
            try await GitHandoffTransport.run(script: script, request: Data(repeating: 0x20, count: 2_000_000), on: nil)
        }
        #expect(failure?.message.contains("private data") == false)
    }

    @Test func boundsTransferSizeInBothDirections() async {
        let failure = await #expect(throws: ActionError.self) {
            try await GitHandoffTransport.run(script: "print('x' * 100000)", request: Data("{}".utf8), on: nil, timeout: .seconds(5), maximumBytes: 1024)
        }
        #expect(failure?.message.contains("too large") == true)
        await #expect(throws: ActionError.self) {
            try await GitHandoffTransport.run(script: "print(1)", request: Data(repeating: 0x20, count: 1025), on: nil, timeout: .seconds(5), maximumBytes: 1024)
        }
    }

    @Test func handlesTimeoutAndCancellationWhileWaitingOnInput() async throws {
        let script = "import time; time.sleep(20)"
        let data = Data(repeating: 0x20, count: 1_000_000)
        let start = ContinuousClock.now
        let failure = await #expect(throws: ActionError.self) {
            try await GitHandoffTransport.run(script: script, request: data, on: nil, timeout: .milliseconds(200), maximumBytes: 2_000_000)
        }
        #expect(failure?.message.contains("timed out") == true)
        let task = Task { try await GitHandoffTransport.run(script: script, request: data, on: nil) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    @Test func streamsBinaryFramesWithHeartbeatsAndBackpressure() async throws {
        let script = #"""
        import hashlib, json, struct, sys
        inp, out = sys.stdin.buffer, sys.stdout.buffer
        def write_frame(kind, payload=b""):
            out.write(struct.pack(">cI", kind, len(payload)) + payload)
            out.flush()
        def read_exact(n):
            buf = bytearray()
            while len(buf) < n:
                p = inp.read(n - len(buf))
                if not p: return None
                buf.extend(p)
            return bytes(buf)
        def read_frame():
            h = read_exact(5)
            if not h: return None, b""
            k, l = struct.unpack(">cI", h)
            return k, (read_exact(l) if l else b"")
        k, payload = read_frame()
        assert k == b"M"
        req = json.loads(payload)
        if req["role"] == "sender":
            write_frame(b"H")
            write_frame(b"M", json.dumps({"ready": True}).encode())
            chunk = bytes(range(256)) * 1024  # 256 KiB binary with non-UTF8 bytes
            h = hashlib.sha256()
            for i in range(12):
                write_frame(b"D", chunk)
                h.update(chunk)
                if i == 5:
                    write_frame(b"H")
            write_frame(b"E")
            write_frame(b"M", json.dumps({"sha256": h.hexdigest()}).encode())
        else:
            h = hashlib.sha256()
            total = 0
            while True:
                fk, fp = read_frame()
                if fk == b"H":
                    write_frame(b"H")
                elif fk == b"D":
                    h.update(fp)
                    total += len(fp)
                elif fk == b"E":
                    break
                else:
                    sys.exit(1)
            write_frame(b"H")
            write_frame(b"M", json.dumps({"sha256": h.hexdigest(), "bytes": total}).encode())
        """#
        let result = try await GitHandoffTransport.stream(
            script: script,
            senderRequest: JSONEncoder().encode(["role": "sender"]),
            from: nil,
            makeReceiverRequest: { _ in try JSONEncoder().encode(["role": "receiver"]) },
            to: nil,
            idleTimeout: .seconds(15)
        )
        let trailer = try JSONDecoder().decode([String: String].self, from: try #require(result.senderTrailer))
        struct Recv: Decodable { let sha256: String; let bytes: Int }
        let recv = try JSONDecoder().decode(Recv.self, from: try #require(result.receiverResponse))
        #expect(result.packBytes == Int64(12 * 256 * 1024))
        #expect(recv.bytes == 12 * 256 * 1024)
        #expect(recv.sha256 == trailer["sha256"])
    }

    @Test func runFramedHandlesHeartbeatsAndStreamSupportsEarlyReturnAndCancellation() async throws {
        let framedScript = #"""
        import json, struct, sys, time
        inp, out = sys.stdin.buffer, sys.stdout.buffer
        hdr = inp.read(5)
        k, l = struct.unpack(">cI", hdr)
        assert k == b"M"
        req = json.loads(inp.read(l))
        for _ in range(3):
            out.write(struct.pack(">cI", b"H", 0)); out.flush()
            time.sleep(0.05)
        resp = json.dumps({"echo": req["v"]}).encode()
        out.write(struct.pack(">cI", b"M", len(resp)) + resp); out.flush()
        """#
        let out = try await GitHandoffTransport.runFramed(
            script: framedScript,
            request: JSONEncoder().encode(["v": "ok"]),
            on: nil,
            idleTimeout: .seconds(5)
        )
        #expect(try JSONDecoder().decode([String: String].self, from: out) == ["echo": "ok"])

        // Early stop when makeReceiverRequest returns nil (e.g. reuse header or sender error).
        let earlyScript = #"""
        import json, struct, sys
        inp, out = sys.stdin.buffer, sys.stdout.buffer
        _, l = struct.unpack(">cI", inp.read(5))
        _ = inp.read(l)
        resp = json.dumps({"reuse": True}).encode()
        out.write(struct.pack(">cI", b"M", len(resp)) + resp); out.flush()
        """#
        let early = try await GitHandoffTransport.stream(
            script: earlyScript,
            senderRequest: Data("{}".utf8),
            from: nil,
            makeReceiverRequest: { _ in nil },
            to: nil,
            idleTimeout: .seconds(5)
        )
        #expect(early.receiverResponse == nil && early.senderTrailer == nil && early.packBytes == 0)

        // Cancellation mid-stream finishes quickly.
        let slowScript = #"""
        import struct, sys, time
        inp, out = sys.stdin.buffer, sys.stdout.buffer
        _, l = struct.unpack(">cI", inp.read(5))
        _ = inp.read(l)
        time.sleep(20)
        """#
        let start = ContinuousClock.now
        let task = Task {
            try await GitHandoffTransport.stream(
                script: slowScript,
                senderRequest: Data("{}".utf8),
                from: nil,
                makeReceiverRequest: { _ in Data("{}".utf8) },
                to: nil,
                idleTimeout: .seconds(30)
            )
        }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}
