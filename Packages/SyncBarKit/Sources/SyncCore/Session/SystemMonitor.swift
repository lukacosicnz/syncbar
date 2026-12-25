import AppKit
import IOKit.ps
import IOKit.pwr_mgt
import Network

/// Watches power, network and sleep, and reports changes as a stream.
@MainActor
final class SystemMonitor {
    enum Event: Sendable {
        case conditions(SystemConditions)
        /// Back from sleep, after this many seconds.
        case woke(after: TimeInterval)
        case networkChanged
    }

    private var conditions = SystemConditions()
    private var continuation: AsyncStream<Event>.Continuation?
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    private var powerSource: CFRunLoopSource?
    private let path = NWPathMonitor()
    private var network: NetworkIdentity?
    private var sleptAt: Date?

    func events() -> AsyncStream<Event> {
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        self.continuation = continuation
        begin()
        // The stream keeps the monitor alive. What `begin` has registered points to it until `end` has taken it back.
        continuation.onTermination = { _ in Task { @MainActor in self.end() } }
        return stream
    }

    private func begin() {
        conditions.isOnBattery = Self.isOnBattery()
        conditions.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        continuation?.yield(.conditions(conditions))

        path.pathUpdateHandler = { [weak self] path in Task { @MainActor in self?.update(path) } }
        path.start(queue: .main)

        observe(.default, .NSProcessInfoPowerStateDidChange) { monitor in
            monitor.change { $0.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.willSleepNotification) { $0.sleptAt = .now }
        observe(workspace, NSWorkspace.didWakeNotification) { monitor in
            monitor.continuation?.yield(.woke(after: monitor.sleptAt.map { Date.now.timeIntervalSince($0) } ?? 0))
            monitor.sleptAt = nil
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<SystemMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.change { $0.isOnBattery = SystemMonitor.isOnBattery() } }
        }, context)?.takeRetainedValue()
        if let source {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerSource = source
        }
    }

    private func end() {
        continuation = nil
        path.cancel()
        for (center, token) in observers { center.removeObserver(token) }
        observers = []
        if let powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSource, .commonModes) }
        powerSource = nil
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor (SystemMonitor) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if let self { action(self) } }
        }
        observers.append((center, token))
    }

    private func change(_ mutate: (inout SystemConditions) -> Void) {
        var new = conditions
        mutate(&new)
        guard new != conditions else { return }
        conditions = new
        continuation?.yield(.conditions(new))
    }

    private func update(_ path: NWPath) {
        change {
            $0.isOffline = path.status != .satisfied
            $0.isExpensive = path.status == .satisfied && path.isExpensive
            $0.isConstrained = path.status == .satisfied && path.isConstrained
        }
        guard path.status == .satisfied else { return }
        // A path has many properties that come and go, mostly in the first moments. Only another network matters.
        let current = NetworkIdentity(interface: path.availableInterfaces.first?.name, gateways: Set(path.gateways))
        if let network, network != current { continuation?.yield(.networkChanged) }
        network = current
    }

    private struct NetworkIdentity: Equatable {
        var interface: String?
        var gateways: Set<NWEndpoint>
    }

    private static func isOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return type as String == kIOPMBatteryPowerKey
    }
}

/// Keeps the Mac from idling to sleep while something is transferring. The display may still turn off, and
/// closing the lid still sleeps.
struct SleepBlocker {
    private var assertion: IOPMAssertionID?

    mutating func set(_ isActive: Bool) {
        if isActive, assertion == nil {
            var id = IOPMAssertionID(0)
            let result = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Files are syncing" as CFString, &id)
            if result == kIOReturnSuccess { assertion = id }
        } else if !isActive, let assertion {
            IOPMAssertionRelease(assertion)
            self.assertion = nil
        }
    }
}
