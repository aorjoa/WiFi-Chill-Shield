import AppKit
import SwiftUI
import Combine
import WiFiChillShieldCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var cancellables: Set<AnyCancellable> = []
    private var eventMonitor: Any?
    private var lastRenderedStyle: MenuBarIconRenderer.VisualStyle?
    private var lastStatusToolTip: String?

    private let ipcClient = DaemonIPCClient()
    private let loginItem = LoginItemManager()
    private let autoLoginStore = CaptiveAutoLoginStore()
    private let interfaceRegistry = ScopedInterfaceRegistry()
    private lazy var autoLoginManager = CaptiveAutoLoginManager(
        store: autoLoginStore,
        interfaceRegistry: interfaceRegistry
    ) { [weak self] in
        self?.ipcClient.forceReprobe()
    }
    private lazy var captivePortalWindow = CaptivePortalWindowController(
        interfaceRegistry: interfaceRegistry
    ) { [weak self] in
        self?.ipcClient.forceReprobe()
    }
    private var isShowingSettings = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure agent-only menu bar app behavior (no Dock icon)
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.action = #selector(togglePopover(_:))
            button.target = self
            button.toolTip = "WiFi Chill Shield — Secure 1.1.1.1 DoH"
        }

        let contentView = MenuPopoverView(
            ipcClient: ipcClient,
            loginItem: loginItem,
            autoLoginStore: autoLoginStore,
            autoLoginManager: autoLoginManager,
            onSettingsVisibilityChanged: { [weak self] showing in
                self?.updateSettingsPopoverBehavior(showingSettings: showing)
            },
            onOpenCaptivePortal: { [weak self] urlString, iface in
                self?.popover.performClose(nil)
                self?.captivePortalWindow.open(portalURLString: urlString, primaryInterface: iface)
            },
            onQuit: { [weak self] in
                self?.quitCleanly()
            }
        )

        let pop = NSPopover()
        pop.contentSize = NSSize(width: 310, height: 360)
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self
        pop.contentViewController = NSHostingController(rootView: contentView)
        self.popover = pop

        // Reactively update the tiny menu bar icon and captive auto-login whenever daemon state changes
        Publishers.CombineLatest(ipcClient.$status, ipcClient.$isConnected)
            .receive(on: RunLoop.main)
            .sink { [weak self] status, connected in
                self?.updateStatusBarIcon(state: status.state, connected: connected)
                if connected {
                    self?.autoLoginManager.observeDaemonStatus(status)
                    if status.state.isSecureActive {
                        self?.captivePortalWindow.close()
                    }
                }
            }
            .store(in: &cancellables)

        updateStatusBarIcon(state: ipcClient.status.state, connected: ipcClient.isConnected)

        // Enable launch at login automatically on first run from /Applications/WiFi Chill Shield.app
        loginItem.enableByDefaultOnFirstRun()

        // Auto-register built-in SMAppService.daemon on fresh installs (skipped if legacy external helper exists
        // or if the user explicitly disabled the built-in helper). Note: macOS reports `.notFound` before first register().
        if Bundle.main.bundleURL.pathExtension == "app",
           !HelperInstaller.hasLegacyExternalHelper(),
           !HelperInstaller.isUserDisabledBuiltInHelper {
            let builtIn = HelperInstaller.builtInStatus()
            if builtIn == .notRegistered || builtIn == .notFound {
                _ = try? HelperInstaller.registerBuiltInHelper()
            } else if builtIn == .enabled {
                // If the daemon was previously unloaded externally (e.g. uninstall.sh + install.sh),
                // BTM can still report `.enabled` with no active launchd job. Recover once automatically.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    guard let self,
                          !self.ipcClient.isConnected,
                          !HelperInstaller.hasLegacyExternalHelper(),
                          !HelperInstaller.isUserDisabledBuiltInHelper,
                          HelperInstaller.builtInStatus() == .enabled else {
                        return
                    }
                    _ = try? await HelperInstaller.ensureRegisteredBuiltInHelper()
                    self.ipcClient.reconnectNow()
                }
            }
        }

        // Connect to background helper daemon
        ipcClient.start()
    }

    private func installPopoverDismissMonitorIfNeeded() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown, !self.isShowingSettings else { return }
            self.popover.performClose(nil)
        }
    }

    private func removePopoverDismissMonitor() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removePopoverDismissMonitor()
        ipcClient.setPopoverVisible(false)
    }

    private func updateSettingsPopoverBehavior(showingSettings: Bool) {
        isShowingSettings = showingSettings
        popover.behavior = showingSettings ? .applicationDefined : .transient
    }

    func applicationWillTerminate(_ notification: Notification) {
        removePopoverDismissMonitor()
    }

    private func updateStatusBarIcon(state: ProtectionState, connected: Bool) {
        guard let button = statusItem.button else { return }
        let style = MenuBarIconRenderer.visualStyle(for: state, connectedToDaemon: connected)
        let tooltip = connected
            ? "WiFi Chill Shield — \(state.displayTitle)"
            : "WiFi Chill Shield — Helper not connected"
        if style != lastRenderedStyle {
            lastRenderedStyle = style
            button.image = MenuBarIconRenderer.image(for: style)
        }
        if tooltip != lastStatusToolTip {
            lastStatusToolTip = tooltip
            button.toolTip = tooltip
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            ipcClient.refreshHelperInstalledStatus()
            ipcClient.setPopoverVisible(true)
            loginItem.refresh()
            installPopoverDismissMonitorIfNeeded()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func quitCleanly() {
        popover.performClose(nil)
        ipcClient.restoreAndPauseBeforeQuit()
        NSApp.terminate(nil)
    }
}

public enum WiFiChillShieldAppLauncher {
    @MainActor
    public static func run() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
