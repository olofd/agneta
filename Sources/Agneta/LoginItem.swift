// "Open Agneta at login", as macOS has it: on, off, or waiting for the user to allow it in System Settings (turned off
// there, or a first registration not approved yet). What's shown is always what macOS says, read again after each
// change, so a change that fails never leaves the switch showing what isn't so.
import Observation
import ServiceManagement

@MainActor @Observable
final class LoginItem {
    enum State: Equatable { case on, off, needsApproval }

    private(set) var state: State = .off
    /// Why the last change didn't take, in words.
    private(set) var problem: String?

    @ObservationIgnored private let status: () -> SMAppService.Status
    @ObservationIgnored private let register: () throws -> Void
    @ObservationIgnored private let unregister: () throws -> Void

    init(
        status: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
        register: @escaping () throws -> Void = { try SMAppService.mainApp.register() },
        unregister: @escaping () throws -> Void = { try SMAppService.mainApp.unregister() }
    ) {
        self.status = status
        self.register = register
        self.unregister = unregister
        refresh()
    }

    func refresh() {
        switch status() {
        case .enabled: state = .on
        case .requiresApproval: state = .needsApproval
        default: state = .off
        }
    }

    /// Turns it on or off, then shows what macOS has now.
    func set(_ on: Bool) {
        do {
            if on { try register() } else { try unregister() }
            problem = nil
        } catch {
            let change = on ? "add Agneta to" : "remove Agneta from"
            problem = "macOS didn't \(change) your login items (\(error.localizedDescription))."
        }
        refresh()
    }

    func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}
