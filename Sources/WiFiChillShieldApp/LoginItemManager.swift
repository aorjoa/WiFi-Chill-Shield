import Foundation
import ServiceManagement

/// Manages auto-start at login via macOS native `SMAppService.mainApp`.
@MainActor
final class LoginItemManager: ObservableObject {
    @Published private(set) var isEnabled: Bool = false
    @Published private(set) var requiresSystemSettingsApproval: Bool = false
    @Published private(set) var lastError: String?

    init() {
        refresh()
    }

    func refresh() {
        let status = SMAppService.mainApp.status
        switch status {
        case .enabled:
            isEnabled = true
            requiresSystemSettingsApproval = false
        case .requiresApproval:
            isEnabled = true
            requiresSystemSettingsApproval = true
        case .notRegistered, .notFound:
            isEnabled = false
            requiresSystemSettingsApproval = false
        @unknown default:
            isEnabled = false
            requiresSystemSettingsApproval = false
        }
    }

    func setEnabled(_ enable: Bool) {
        lastError = nil
        do {
            if enable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastError = error.localizedDescription
        }
        refresh()
    }

    /// Registers launch-at-login automatically on first launch when running as a bundled `.app`.
    func enableByDefaultOnFirstRun() {
        let key = "com.wifichillshield.didRegisterDefaultLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        UserDefaults.standard.set(true, forKey: key)
        if SMAppService.mainApp.status == .notRegistered {
            setEnabled(true)
        }
    }
}
