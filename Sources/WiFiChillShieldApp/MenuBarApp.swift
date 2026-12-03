import AppKit
import SwiftUI
import Combine
import WiFiChillShieldCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var cancellables: Set<AnyCancellable> = []
    private var eventMonitor: Any?

    private let ipcClient = DaemonIPCClient()
    private let loginItem = LoginItemManager()
    private let autoLoginStore = CaptiveAutoLoginStore()
    private lazy var autoLoginManager = CaptiveAutoLoginManager(store: autoLoginStore) { [weak self] in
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
            onQuit: { [weak self] in
                self?.quitCleanly()
            }
        )

        let pop = NSPopover()
        pop.contentSize = NSSize(width: 310, height: 360)
        pop.behavior = .transient
        pop.animates = true
        pop.contentViewController = NSHostingController(rootView: contentView)
        self.popover = pop

        // Reactively update the tiny menu bar icon and captive auto-login whenever daemon state changes
        Publishers.CombineLatest(ipcClient.$status, ipcClient.$isConnected)
            .receive(on: RunLoop.main)
            .sink { [weak self] status, connected in
                self?.updateStatusBarIcon(state: status.state, connected: connected)
                if connected {
                    self?.autoLoginManager.observeDaemonStatus(status)
                }
            }
            .store(in: &cancellables)

        updateStatusBarIcon(state: ipcClient.status.state, connected: ipcClient.isConnected)

        // Enable launch at login automatically on first run from /Applications/WiFi Chill Shield.app
        loginItem.enableByDefaultOnFirstRun()

        // Connect to background helper daemon
        ipcClient.start()

        // Dismiss popover when clicking outside (paused while editing credentials in Settings)
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown, !self.isShowingSettings else { return }
            self.popover.performClose(nil)
        }
    }

    private func updateSettingsPopoverBehavior(showingSettings: Bool) {
        isShowingSettings = showingSettings
        popover.behavior = showingSettings ? .applicationDefined : .transient
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    private func updateStatusBarIcon(state: ProtectionState, connected: Bool) {
        guard let button = statusItem.button else { return }
        let style = MenuBarIconRenderer.visualStyle(for: state, connectedToDaemon: connected)
        button.image = MenuBarIconRenderer.image(for: style)
        button.toolTip = connected
            ? "WiFi Chill Shield — \(state.displayTitle)"
            : "WiFi Chill Shield — Helper not connected"
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            ipcClient.refreshHelperInstalledStatus()
            loginItem.refresh()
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
