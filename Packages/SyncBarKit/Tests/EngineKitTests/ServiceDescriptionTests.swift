import Testing
@testable import EngineKit

@Suite struct ServiceDescriptionTests {
    @Test func readsARunningJob() {
        let service = ServiceDescription(PrintOutput.running)
        #expect(service.state == "running", "not the 'active' of its coalitions")
        #expect(service.pid == 31681 && service.runs == 1 && service.lastExit == .none)
        #expect(service.isRunning && !service.isShuttingDown)
    }

    @Test(arguments: [
        (PrintOutput.crashLooping, .code(1), true), (PrintOutput.killed, .signal(9), true), (PrintOutput.missingBinary, .code(78), true),
        (PrintOutput.idle, .code(0), false), (PrintOutput.restartPending, .code(3), false), (PrintOutput.running, .none, false),
    ] as [(String, ServiceDescription.Exit, Bool)])
    func tellsFailuresFromIntentions(_ output: String, _ exit: ServiceDescription.Exit, _ isFailure: Bool) {
        let service = ServiceDescription(output)
        #expect(service.lastExit == exit && service.lastExit.isFailure == isFailure)
    }

    @Test func aJobThatIsShuttingDownIsNotRunning() {
        let service = ServiceDescription(PrintOutput.shuttingDown)
        #expect(service.pid == 45152 && service.isShuttingDown && !service.isRunning)
    }

    @Test func beingToldToQuitIsNoFailure() {
        #expect(!ServiceDescription("\tlast terminating signal = Terminated: 15").lastExit.isFailure)
        #expect(ServiceDescription("\tlast terminating signal = Segmentation fault: 11").lastExit == .signal(11))
        #expect(ServiceDescription("\tlast terminating signal = something new").lastExit == .signal(nil))
    }

    @Test(arguments: ["", "}", "= = =", "gui/501/x = {\n}", "\tpid = -\n\tstate = \n\tlast exit code = (failed reap)", "\tpid = 99999999999999999999", "\u{0}\u{FFFD}"])
    func survivesSurprises(_ output: String) {
        let service = ServiceDescription(output)
        #expect(service.pid == nil && !service.isRunning && service.lastExit == .none)
    }

    @Test func toleratesAnotherIndentation() {
        let service = ServiceDescription("job = {\n    state = running\n    pid = 12\n    nested = {\n        state = active\n    }\n}")
        #expect(service.state == "running" && service.pid == 12)
    }
}
