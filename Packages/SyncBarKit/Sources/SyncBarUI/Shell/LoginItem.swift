import Observation
import ServiceManagement

/// "Open SyncBar at login". macOS is the source of truth: the user can change this in System Settings at
/// any time, so nothing is stored here.
@Observable
final class LoginItem {
    static let shared = LoginItem()

    private(set) var isEnabled = false
    /// Registered, but switched off or not yet approved in System Settings.
    private(set) var needsApproval = false
    private(set) var errorMessage: String?

    private init() { refresh() }

    func refresh() {
        // A bare executable (tests, screenshots) has nothing to register.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let status = SMAppService.mainApp.status
        isEnabled = status == .enabled || status == .requiresApproval
        needsApproval = status == .requiresApproval
    }

    func set(_ enabled: Bool) {
        errorMessage = nil
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            errorMessage = error.localizedDescription
        }
        refresh()
    }

    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}
