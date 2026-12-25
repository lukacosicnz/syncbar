import Foundation
import Testing
@testable import ServerSetup

@Suite struct HealthReadingsTests {
    /// What a laptop with Linux reported. The time since the last look comes from the difference.
    @Test func readsWhatLinuxReports() {
        var readings = HealthReadings()
        let memory = "MemTotal:       31491868 kB MemFree:        21062196 kB MemAvailable:   29351444 kB Buffers:          537188 kB Cached:          7777520 kB"
        #expect(readings.add("battery", "72 Not charging") == nil)
        #expect(readings.add("memory", memory) == nil)
        let first = readings.add("processor", "1000 0 500 98000 500 0 0 0 7 0")
        #expect(first == ServerHealth(processor: nil, memoryUsed: 2_140_424 * 1024, memoryTotal: 31_491_868 * 1024, battery: .init(level: 0.72, power: .pluggedIn)))

        _ = readings.add("memory", memory)
        // 100 ticks more: 20 at work, 10 taken by other machines on the same hardware, 65 idle, 5 waiting for the disk.
        let second = readings.add("processor", "1010 5 505 98065 505 0 0 10 9 0")
        #expect(second?.processor == 0.3)
        #expect(second?.battery == nil, "it was taken out")
    }

    @Test func theProcessorIsAveragedOverTheLastFewSeconds() {
        var readings = HealthReadings()
        _ = readings.add("memory", "MemTotal: 1000 kB MemAvailable: 400 kB")
        // Busy for a hundred ticks, then not at all.
        let loads = [(0, 0), (100, 0), (100, 100), (100, 200), (100, 300)].map { readings.add("processor", "\($0) 0 0 \($1)")?.processor }
        #expect(loads == [nil, 1, 0.5, 100.0 / 300, 0])
    }

    @Test func readsWhatMacOSReports() {
        var readings = HealthReadings()
        _ = readings.add("battery", "80 AC attached")
        _ = readings.add("memory", "MemTotal: 50331648 kB MemUsed: 33360480 kB")
        let health = readings.add("idle", "88")
        #expect(health?.processor.map { ($0 * 100).rounded() } == 12)
        #expect(health?.memoryUsed == 33_360_480 * 1024 && health?.memoryTotal == 48 << 30)
        #expect(health?.battery == .init(level: 0.8, power: .pluggedIn))
    }

    @Test(arguments: [
        (["55 Charging"], 0.55, .charging), (["55 charging"], 0.55, .charging), (["99 finishing charge"], 0.99, .charging), (["8 Discharging"], 0.08, .discharging),
        (["100 Full"], 1, .pluggedIn), (["100 charged"], 1, .pluggedIn), (["40"], 0.4, .pluggedIn), (["100 Unknown", "0 Discharging"], 0.5, .discharging),
    ] as [([String], Double, ServerHealth.Battery.Power)])
    func understandsBatteries(_ reports: [String], _ level: Double, _ power: ServerHealth.Battery.Power) {
        var readings = HealthReadings()
        for report in reports { _ = readings.add("battery", report) }
        _ = readings.add("memory", "MemTotal: 1000 kB MemAvailable: 400 kB")
        #expect(readings.add("processor", "1 1 1 1")?.battery == .init(level: level, power: power))
    }

    @Test func anOldKernelDoesNotSayWhatIsAvailable() {
        var readings = HealthReadings()
        _ = readings.add("memory", "MemTotal: 1000 kB MemFree: 100 kB Buffers: 50 kB Cached: 250 kB")
        let health = readings.add("processor", "1 1 1 1")
        #expect(health?.memoryUsed == Int64(614_400))
    }

    /// A laptop with 32 GB, of which the kernel gets 30. In a container with 8 GB, the modules are those of its host.
    @Test(arguments: [(31_491_868, 33_554_432, 33_554_432), (8_388_608, 33_554_432, 8_388_608), (33_554_432, 16_777_216, 33_554_432), (978_944, 1_048_576, 1_048_576)])
    func showsTheMemoryThatIsInstalled(_ total: Int64, _ installed: Int64, _ shown: Int64) {
        var readings = HealthReadings()
        _ = readings.add("memory", "MemTotal: \(total) kB MemAvailable: \(total - 1000) kB MemInstalled: \(installed) kB")
        let health = readings.add("processor", "1 1 1 1")
        #expect(health?.memoryTotal == shown * 1024 && health?.memoryUsed == Int64(1_024_000))
    }

    /// The server may be anything and say anything.
    @Test(arguments: [
        ("memory", ""), ("memory", "MemTotal: 0 kB"), ("memory", "MemTotal: -5 kB"), ("memory", "MemTotal: 9223372036854775807 kB MemAvailable: -9223372036854775808 kB"), ("memory", "MemTotal:"),
        ("battery", ""), ("battery", "101 Full"), ("battery", "nan Full"), ("battery", "-1"), ("processor", ""), ("processor", "1 2 3"), ("processor", "inf inf inf nan"), ("idle", "nan"), ("idle", "101"), ("idle", ""), ("other", "x"),
    ])
    func nonsenseDoesNoHarm(_ fact: String, _ value: String) {
        var readings = HealthReadings()
        #expect(readings.add(fact, value) == nil)
        _ = readings.add("memory", "MemTotal: 1000 kB MemAvailable: 2000 kB")
        _ = readings.add("processor", "9223372036854775807 9223372036854775807 1 9223372036854775807")
        // Restarted in between: less than before.
        #expect(readings.add("processor", "5 5 5 5") == ServerHealth(processor: nil, memoryUsed: 0, memoryTotal: 1_024_000))
    }
}

@Suite struct HealthScriptTests {
    /// Runs the script with a folder of its own in place of the system's. A look needs several files, and it goes on
    /// until nobody reads any more.
    private func look(_ files: [String: String], lines: Int, shell: String) throws -> [String] {
        let root = FileManager.default.temporaryDirectory.appending(path: "HealthScriptTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for (path, content) in files {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: file)
        }
        let path = root.path(percentEncoded: false)
        let script = RemoteScript(action: .watchHealth, mark: "mark").text
            .replacing("/proc/", with: path + "/proc/").replacing("/sys/", with: path + "/sys/").replacing("$(uname)", with: "Linux").replacing("sleep \"$pause\"", with: "sleep 0.05")
            .replacing("udevadm info", with: "sh '\(path)/udevadm' info")
        try Data(script.utf8).write(to: root.appending(path: "script"))
        return try FakeServer.run("\(shell) '\(path)/script' | head -n \(lines)").split(separator: "\n").map(String.init)
    }

    @Test(arguments: ["/bin/dash", "/bin/bash", "/bin/ksh"])
    func looksWhereLinuxKeepsIt(_ shell: String) throws {
        let power = "sys/class/power_supply/"
        let lines = try look([
            "proc/stat": "cpu  247449 40415 238214 206216962 43993 0 34420 0 0 0\ncpu0 1 2 3 4\nintr 5\n",
            "proc/meminfo": "MemTotal:       31491868 kB\nMemFree:        21062196 kB\nMemAvailable:   29397580 kB\nSwapTotal:      8388604 kB\nSwapCached:            0 kB\n",
            power + "AC/type": "Mains\n", power + "AC/online": "1\n",
            power + "BAT0/type": "Battery\n", power + "BAT0/capacity": "72\n", power + "BAT0/status": "Not charging\n",
            power + "BAT1/type": "Battery\n",
            "udevadm": "echo MEMORY_ARRAY_MAX_CAPACITY=68719476736\nfor n in 0 1 10; do echo MEMORY_DEVICE_${n}_SIZE=8589934592; echo MEMORY_DEVICE_${n}_VOLATILE_SIZE=8589934592; done\n",
            power + "hidpp_battery_0/type": "Battery\n", power + "hidpp_battery_0/scope": "Device\n", power + "hidpp_battery_0/capacity": "5\n",
        ], lines: 6, shell: shell)
        let one = ["mark fact battery 72 Not charging", "mark fact memory MemTotal:       31491868 kB MemFree:        21062196 kB MemAvailable:   29397580 kB MemInstalled: 25165824 kB",
                   "mark fact processor 247449 40415 238214 206216962 43993 0 34420 0 0 0"]
        #expect(lines == one + one)
    }

    @Test func aServerThatKeepsItToItselfSaysSo() throws {
        #expect(try look(["other": ""], lines: 5, shell: "/bin/dash") == ["mark fail other This server doesn’t tell how busy it is."])
    }
}

@Suite(.serialized) struct HealthProbeTests {
    private func probe(_ server: FakeServer) -> HealthProbe {
        var probe = HealthProbe()
        probe.ssh = server.ssh
        return probe
    }

    private func isClosed(_ server: FakeServer) throws -> Bool {
        kill(try #require(server.state("pid").flatMap { pid_t($0.trimmingCharacters(in: .newlines)) }), 0) != 0
    }

    /// This Mac plays the server, so these are its real numbers.
    @Test func followsAMac() async throws {
        let server = try FakeServer(shell: "/bin/zsh", system: "Darwin")
        var readings: [ServerHealth] = []
        for try await health in probe(server).readings(of: server.target) {
            readings.append(health)
            if readings.count == 2 { break }
        }
        #expect(readings.count == 2)
        for health in readings {
            #expect(health.processor.map { (0...1).contains($0) } == true)
            #expect(health.memoryTotal == Int64(ProcessInfo.processInfo.physicalMemory))
            #expect(health.memoryUsed > 1 << 30 && health.memoryUsed < health.memoryTotal)
        }
        #expect(server.state("arguments")?.contains("BatchMode=yes") == true, "it never asks for a password")
        #expect(try await server.eventually { try isClosed(server) }, "nobody listens any more")
    }

    @Test func explainsWhyItCanNot() async throws {
        let server = try FakeServer(system: "Plan 9")
        await #expect(throws: ServerSetupError.failed(step: .connect, message: "SyncBar can’t tell how busy a server with Plan 9 is.")) { for try await _ in probe(server).readings(of: server.target) {} }
        try server.set("refuse", "sam@box: Permission denied (publickey,password).\n")
        await #expect(throws: ServerSetupError.self) { for try await _ in probe(server).readings(of: server.target) {} }
        #expect(try await server.eventually { try isClosed(server) })
    }
}
