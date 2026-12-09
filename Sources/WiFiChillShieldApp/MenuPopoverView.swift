import SwiftUI
import AppKit
import WiFiChillShieldCore

struct MenuPopoverView: View {
    @ObservedObject var ipcClient: DaemonIPCClient
    @ObservedObject var loginItem: LoginItemManager
    @ObservedObject var autoLoginStore: CaptiveAutoLoginStore
    @ObservedObject var autoLoginManager: CaptiveAutoLoginManager
    let onSettingsVisibilityChanged: (Bool) -> Void
    let onOpenCaptivePortal: (String?, String?) -> Void
    let onQuit: () -> Void

    @State private var showingSettings = false
    @State private var isInstallingHelper = false
    @State private var actionError: String?
    @State private var showingUninstallConfirmation = false

    var body: some View {
        Group {
            if showingSettings {
                SettingsView(autoLoginStore: autoLoginStore) {
                    setShowingSettings(false)
                }
            } else {
                mainView
            }
        }
        .onAppear {
            ipcClient.refreshHelperInstalledStatus()
            loginItem.refresh()
        }
        .onDisappear {
            if showingSettings {
                setShowingSettings(false)
            }
        }
    }

    private var mainView: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            Divider()

            if !ipcClient.helperInstalled || !ipcClient.isConnected {
                helperSetupSection
                Divider()
            } else {
                if ipcClient.hasLegacyExternalHelper {
                    legacyMigrationSection
                    Divider()
                } else if ipcClient.status.daemonVersion != WiFiChillShieldConstants.daemonVersion {
                    helperReloadSection
                    Divider()
                }
                controlsSection
                Divider()
                interfacesSection
                Divider()
            }

            preferencesSection

            if let errorText = actionError ?? ipcClient.status.lastError ?? loginItem.lastError {
                Text(errorText)
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 310)
    }

    private func setShowingSettings(_ visible: Bool) {
        showingSettings = visible
        onSettingsVisibilityChanged(visible)
    }

    // MARK: - Sections

    private var headerSection: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .strokeBorder(statusColor, lineWidth: 2)
                    .frame(width: 28, height: 28)
                Image(systemName: statusSymbolName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(statusColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle)
                    .font(.headline)
                    .lineLimit(1)
                Text(headerSubtitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)

            Button {
                setShowingSettings(true)
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                    if autoLoginStore.hasAnyConfiguredEnabledProvider {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 6, height: 6)
                            .offset(x: -2, y: 2)
                    }
                }
            }
            .buttonStyle(.plain)
            .help("Auto Sign-In Settings (AIS WiFi & True WiFi)")
        }
    }

    private var helperSetupSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if ipcClient.hasLegacyExternalHelper {
                Text("Switch to Built-In Helper")
                    .font(.subheadline.weight(.semibold))
                Text("Remove the older /Library helper and enable the built-in WiFi Chill Shield helper for zero-prompt future updates.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    migrateToBuiltInHelperAction()
                } label: {
                    HStack {
                        if isInstallingHelper {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Switch to Built-In Helper…")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isInstallingHelper)
            } else if ipcClient.builtInHelperStatus == .requiresApproval {
                Text("Approve Built-In Helper")
                    .font(.subheadline.weight(.semibold))
                Text("Enable WiFi Chill Shield in System Settings → General → Login Items & Extensions so it can manage encrypted 1.1.1.1 DNS silently.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    HelperInstaller.openLoginItemsSettings()
                } label: {
                    Label("Open Login Items Settings…", systemImage: "gear")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            } else {
                Text(ipcClient.builtInHelperStatus == .enabled ? "Starting Built-In Helper…" : "Enable Built-In Helper")
                    .font(.subheadline.weight(.semibold))
                Text("WiFi Chill Shield includes a built-in helper inside the app bundle. Enable it once to encrypt DNS via 1.1.1.1 DoH with no repeated password prompts.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    enableBuiltInHelperAction()
                } label: {
                    HStack {
                        if isInstallingHelper {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text("Enable Built-In Helper")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isInstallingHelper)
            }
        }
    }

    private var legacyMigrationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Built-In Helper Available")
                .font(.caption.weight(.semibold))
                .foregroundColor(.orange)
            Text("Switch from the older /Library helper to the built-in app helper so future updates require zero password prompts.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                migrateToBuiltInHelperAction()
            } label: {
                HStack {
                    if isInstallingHelper {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text("Switch to Built-In Helper…")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
            .disabled(isInstallingHelper)
        }
    }

    private var helperReloadSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Reloading Built-In Helper (v\(ipcClient.status.daemonVersion) → v\(WiFiChillShieldConstants.daemonVersion))")
                .font(.caption.weight(.semibold))
                .foregroundColor(.orange)
            Button {
                ipcClient.reloadDaemon()
            } label: {
                Text("Reload Built-In Helper")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
        }
    }

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Auto-Protect with 1.1.1.1 DoH")
                        .font(.subheadline.weight(.medium))
                    Text("Encrypted DNS after captive login is ready")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { ipcClient.status.isEnabled },
                    set: { ipcClient.setEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Disable IPv6")
                        .font(.subheadline.weight(.medium))
                    Text("Prevents IPv6 DNS leaks while protected")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { ipcClient.status.disableIPv6 },
                    set: { ipcClient.setDisableIPv6($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            if ipcClient.status.state == .captivePortalWaiting {
                captiveAutoLoginBanner

                Button {
                    openCaptivePortalPage()
                } label: {
                    Label("Open Captive Login Page", systemImage: "safari")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
            } else if case .succeeded(let provider) = autoLoginManager.uiStatus {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.caption)
                    Text("Signed in to \(provider.displayName) automatically")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            HStack {
                Button {
                    ipcClient.forceReprobe()
                } label: {
                    Label("Re-check Network", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                if ipcClient.status.state.isSecureActive {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("\(ipcClient.status.queriesForwarded) encrypted queries")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        if let latency = ipcClient.status.lastLatencyMs {
                            Text(String(format: "1.1.1.1 DoH • %.0f ms", latency))
                                .font(.caption2)
                                .foregroundColor(.green)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var captiveAutoLoginBanner: some View {
        switch autoLoginManager.uiStatus {
        case .checkingPortal:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Checking captive portal for auto sign-in…")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        case .signingIn(let provider):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Signing in to \(provider.displayName)…")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        case .submitted(let provider):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Submitted \(provider.displayName) — verifying internet…")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        case .needsManualAction(_, let reason):
            VStack(alignment: .leading, spacing: 6) {
                Text(reason)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if autoLoginStore.hasAnyConfiguredEnabledProvider {
                    Button {
                        autoLoginManager.retryNow(
                            portalURLString: ipcClient.status.captivePortalURL,
                            primaryInterface: ipcClient.status.primaryInterface
                        )
                    } label: {
                        Label("Retry Auto Sign-In", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        case .idle, .succeeded:
            EmptyView()
        }
    }

    private var interfacesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Active Network Interfaces")
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)

            if ipcClient.status.activeServices.isEmpty {
                Text("No active network connection")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(ipcClient.status.activeServices, id: \.serviceID) { service in
                    HStack {
                        Image(systemName: service.isWiFi ? "wifi" : "network")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(service.userDefinedName)
                                .font(.caption.weight(.medium))
                            Text(service.bsdInterface)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        HStack(spacing: 4) {
                            if service.isIPv6Disabled {
                                Text("IPv6 Off")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        Capsule().fill(Color.blue.opacity(0.16))
                                    )
                                    .foregroundColor(.blue)
                            }
                            Text(service.isUsingLocalProxyDNS ? "1.1.1.1 DoH" : "Local DHCP")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule().fill(
                                        service.isUsingLocalProxyDNS
                                            ? Color.green.opacity(0.18)
                                            : Color.secondary.opacity(0.15)
                                    )
                                )
                                .foregroundColor(service.isUsingLocalProxyDNS ? .green : .secondary)
                        }
                    }
                }
            }
        }
    }

    private var preferencesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text("Launch at Login")
                    .font(.subheadline)
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { loginItem.isEnabled },
                    set: { loginItem.setEnabled($0) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            if loginItem.requiresSystemSettingsApproval {
                Text("Approve WiFi Chill Shield in System Settings → Login Items.")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        }
    }

    private var footerSection: some View {
        HStack {
            if ipcClient.helperInstalled {
                if showingUninstallConfirmation {
                    Button("Confirm Disable", role: .destructive) {
                        showingUninstallConfirmation = false
                        disableHelperAction()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("Cancel") {
                        showingUninstallConfirmation = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button("Disable Helper…") {
                        showingUninstallConfirmation = true
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
            }

            Spacer()

            Button("Quit") {
                onQuit()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    // MARK: - Derived Styling

    private var statusColor: Color {
        guard ipcClient.isConnected else { return .secondary }
        switch ipcClient.status.state {
        case .secureDNSActive:
            return Color(red: 0.16, green: 0.80, blue: 0.34)
        case .probingLocalDNS, .captivePortalWaiting, .verifyingDoH:
            return .orange
        case .pausedLocalDNS, .offline:
            return .secondary
        case .error:
            return .red
        }
    }

    private var statusSymbolName: String {
        guard ipcClient.isConnected else { return "shield" }
        switch ipcClient.status.state {
        case .secureDNSActive:
            return "checkmark.shield"
        case .probingLocalDNS, .captivePortalWaiting, .verifyingDoH:
            return "wifi.exclamationmark"
        case .pausedLocalDNS:
            return "shield"
        case .offline:
            return "wifi.slash"
        case .error:
            return "exclamationmark.triangle"
        }
    }

    private var headerTitle: String {
        guard ipcClient.isConnected else {
            return ipcClient.helperInstalled ? "Connecting to Helper…" : "Setup Needed"
        }
        return ipcClient.status.state.displayTitle
    }

    private var headerSubtitle: String {
        guard ipcClient.isConnected else {
            return "Local DHCP DNS active"
        }
        switch ipcClient.status.state {
        case .secureDNSActive:
            return "DNS encrypted via Cloudflare \(ipcClient.status.dohEndpoint)"
        case .captivePortalWaiting:
            return "Using local DHCP DNS until captive login completes"
        case .probingLocalDNS:
            return "Testing network with local DHCP DNS…"
        case .verifyingDoH:
            return "Captive check passed — verifying 1.1.1.1 HTTPS…"
        case .pausedLocalDNS:
            return "Protection paused — using local DHCP DNS"
        case .offline:
            return "Waiting for an active network interface"
        case .error:
            return "Reverted to local DHCP DNS for safety"
        }
    }

    // MARK: - Actions

    private func enableBuiltInHelperAction() {
        actionError = nil
        isInstallingHelper = true
        Task { @MainActor in
            do {
                let status = try await HelperInstaller.ensureRegisteredBuiltInHelper()
                isInstallingHelper = false
                ipcClient.refreshHelperInstalledStatus()
                if status == .requiresApproval {
                    HelperInstaller.openLoginItemsSettings()
                } else {
                    ipcClient.reconnectNow()
                }
            } catch {
                isInstallingHelper = false
                actionError = error.localizedDescription
            }
        }
    }

    private func migrateToBuiltInHelperAction() {
        actionError = nil
        isInstallingHelper = true
        Task.detached {
            do {
                let status = try HelperInstaller.migrateFromLegacyHelper()
                await MainActor.run {
                    isInstallingHelper = false
                    ipcClient.refreshHelperInstalledStatus()
                    if status == .requiresApproval {
                        HelperInstaller.openLoginItemsSettings()
                    } else {
                        ipcClient.reconnectNow()
                    }
                }
            } catch {
                await MainActor.run {
                    isInstallingHelper = false
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func disableHelperAction() {
        actionError = nil
        isInstallingHelper = true
        Task { @MainActor in
            do {
                if ipcClient.hasLegacyExternalHelper {
                    try await Task.detached {
                        try HelperInstaller.removeLegacyExternalHelper()
                    }.value
                }
                if HelperInstaller.builtInStatus() == .enabled || HelperInstaller.builtInStatus() == .requiresApproval {
                    try await HelperInstaller.unregisterBuiltInHelper()
                }
                isInstallingHelper = false
                ipcClient.reconnectNow()
            } catch {
                isInstallingHelper = false
                actionError = error.localizedDescription
            }
        }
    }

    private func openCaptivePortalPage() {
        let wifiIface = ipcClient.status.activeServices.first(where: \.isWiFi)?.bsdInterface
            ?? ipcClient.status.primaryInterface
        onOpenCaptivePortal(ipcClient.status.captivePortalURL, wifiIface)
    }
}
