import Foundation
import Network
import WiFiChillShieldCore

enum DaemonLog {
    private static let maxLogFileBytes: UInt64 = 262_144

    static func trimIfOversized() {
        let path = WiFiChillShieldConstants.logPath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64,
              size > maxLogFileBytes else {
            return
        }
        // Truncate in place so launchd's stderr file descriptor stays valid
        _ = truncate(path, 0)
    }

    static func info(_ message: String) {
        write(level: "INFO", message: message)
    }

    static func error(_ message: String) {
        write(level: "ERROR", message: message)
    }

    private static func write(level: String, message: String) {
        let line = "[\(Date().ISO8601Format())] [\(level)] \(message)\n"
        fputs(line, stderr)
        fflush(stderr)
    }
}

private struct DaemonPersistedConfig: Codable {
    var userExplicitlyPaused: Bool
    var disableIPv6: Bool

    init(userExplicitlyPaused: Bool = false, disableIPv6: Bool = false) {
        self.userExplicitlyPaused = userExplicitlyPaused
        self.disableIPv6 = disableIPv6
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.userExplicitlyPaused = try container.decodeIfPresent(Bool.self, forKey: .userExplicitlyPaused) ?? false
        self.disableIPv6 = try container.decodeIfPresent(Bool.self, forKey: .disableIPv6) ?? false
    }
}

/// Central orchestrator actor for `wifichillshieldd`.
actor DaemonRunner {
    private var stateMachine: ProtectionStateMachine
    private let dohClient: CloudflareDoHClient
    private let proxy: LocalDNSProxy
    private let prober: AppleCaptivePortalProber
    private let interfaceRegistry: ScopedInterfaceRegistry
    private let networkController: SystemNetworkController
    private let ipcServer: UnixSocketServer

    private var activeTimerTask: Task<Void, Never>?
    private var telemetryTask: Task<Void, Never>?
    private var probeGeneration: UInt64 = 0
    private var lastBroadcastQueries: UInt64 = 0
    private var lastBroadcastSnapshot: DaemonStatus?
    private var currentEndpoint: String = WiFiChillShieldConstants.primaryDoHEndpoint

    init() {
        let saved = Self.loadConfig()
        self.stateMachine = ProtectionStateMachine(
            isEnabled: !saved.userExplicitlyPaused,
            userExplicitlyPaused: saved.userExplicitlyPaused,
            disableIPv6: saved.disableIPv6
        )
        self.dohClient = CloudflareDoHClient()
        self.proxy = LocalDNSProxy(port: 53, transport: dohClient)
        self.prober = AppleCaptivePortalProber()
        self.interfaceRegistry = ScopedInterfaceRegistry()
        self.networkController = SystemNetworkController()
        self.ipcServer = UnixSocketServer()
    }

    func start() async {
        DaemonLog.trimIfOversized()
        DaemonLog.info("wifichillshieldd v\(WiFiChillShieldConstants.daemonVersion) starting…")

        // Ensure any stale 127.0.0.1 DNS or disabled IPv6 left from an unexpected crash/reboot is cleared before probing.
        networkController.revertToLocalDNS(alsoRestoreIPv6: true)
        interfaceRegistry.start()

        await dohClient.setFailureThresholdHandler { [weak self] in
            Task { await self?.handleEvent(.healthCheckFailed) }
        }

        // Start local DoH proxy on 127.0.0.1:53
        do {
            try proxy.start()
            DaemonLog.info("Local DoH proxy bound on 127.0.0.1:\(proxy.boundPort) (UDP + TCP)")
        } catch {
            DaemonLog.error("Failed to bind local DNS proxy on port 53: \(error.localizedDescription)")
            await handleEvent(.proxyBindFailed(error.localizedDescription))
        }

        // Start Unix socket IPC server
        do {
            try ipcServer.start(
                onClientConnected: { [weak self] reply in
                    Task {
                        guard let self else { return }
                        let status = await self.makeStatus()
                        reply(.status(status))
                    }
                },
                onCommand: { [weak self] command, reply in
                    Task {
                        guard let self else { return }
                        await self.handleCommand(command, reply: reply)
                    }
                }
            )
        } catch {
            DaemonLog.error("Failed to start IPC socket server: \(error.localizedDescription)")
        }

        // Start SCDynamicStore + IOKit wake monitoring
        networkController.startMonitoring(
            onNetworkChange: { [weak self] snapshot in
                Task { await self?.handleEvent(.networkSnapshotUpdated(snapshot)) }
            },
            onSystemWake: { [weak self] in
                Task { await self?.handleEvent(.systemWoke) }
            }
        )

        // Periodic lightweight telemetry push for connected menu bar UI when query counter advances
        telemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                await self?.broadcastTelemetryIfNeeded()
            }
        }
    }

    func shutdownAndRestore() {
        DaemonLog.info("Shutting down wifichillshieldd and restoring DHCP local DNS…")
        activeTimerTask?.cancel()
        activeTimerTask = nil
        telemetryTask?.cancel()
        telemetryTask = nil
        networkController.stopMonitoring()
        interfaceRegistry.stop()
        if networkController.revertToLocalDNS(alsoRestoreIPv6: true) {
            networkController.flushSystemDNSCache()
        }
        proxy.stop()
        ipcServer.stop()
        DaemonLog.info("Clean shutdown complete.")
    }

    // MARK: - Event & Command Handling

    private func handleCommand(_ command: DaemonCommand, reply: @escaping @Sendable (DaemonMessage) -> Void) async {
        switch command {
        case .getStatus:
            reply(.status(makeStatus()))

        case .setEnabled(let enabled):
            DaemonLog.info("Received setEnabled(\(enabled))")
            await handleEvent(.setEnabled(enabled))
            Self.saveConfig(DaemonPersistedConfig(
                userExplicitlyPaused: stateMachine.userExplicitlyPaused,
                disableIPv6: stateMachine.disableIPv6
            ))
            reply(.status(makeStatus()))

        case .setDisableIPv6(let disabled):
            DaemonLog.info("Received setDisableIPv6(\(disabled))")
            await handleEvent(.setDisableIPv6(disabled))
            Self.saveConfig(DaemonPersistedConfig(
                userExplicitlyPaused: stateMachine.userExplicitlyPaused,
                disableIPv6: stateMachine.disableIPv6
            ))
            let refreshed = networkController.currentSnapshot()
            _ = stateMachine.handle(.networkSnapshotUpdated(refreshed))
            broadcastStatus()
            reply(.status(makeStatus()))

        case .forceReprobe:
            DaemonLog.info("Received forceReprobe")
            let latest = networkController.currentSnapshot()
            _ = stateMachine.handle(.networkSnapshotUpdated(latest))
            await handleEvent(.forceReprobe)
            reply(.status(makeStatus()))

        case .restoreAndPauseForQuit:
            DaemonLog.info("Received restoreAndPauseForQuit")
            await handleEvent(.restoreAndPauseForQuit)
            reply(.ack(ok: true, message: "Local DHCP DNS restored"))

        case .resumeFromAppLaunch:
            DaemonLog.info("Received resumeFromAppLaunch")
            let latest = networkController.currentSnapshot()
            _ = stateMachine.handle(.networkSnapshotUpdated(latest))
            await handleEvent(.resumeFromAppLaunch)
            reply(.status(makeStatus()))

        case .reloadDaemon:
            DaemonLog.info("Received reloadDaemon — shutting down cleanly so launchd respawns updated bundle binary")
            reply(.ack(ok: true, message: "Reloading daemon"))
            // Allow ack to flush before exiting so launchd KeepAlive immediately starts the updated binary
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                await self?.shutdownAndRestore()
                exit(0)
            }
        }
    }

    private func handleEvent(_ event: ProtectionEvent) async {
        let previousState = stateMachine.state
        let actions = stateMachine.handle(event)
        if stateMachine.state != previousState {
            DaemonLog.info("State transition: \(previousState.displayTitle) -> \(stateMachine.state.displayTitle)")
        }
        await execute(actions)
        broadcastStatusIfChanged()
    }

    private func execute(_ actions: [ProtectionAction]) async {
        var didMutateNetworkConfig = false
        var index = 0
        while index < actions.count {
            let action = actions[index]
            let nextAction = (index + 1 < actions.count) ? actions[index + 1] : nil

            switch action {
            case .cancelTimers:
                activeTimerTask?.cancel()
                activeTimerTask = nil
                probeGeneration &+= 1

            case .revertToLocalDNS:
                if nextAction == .restoreIPv6 {
                    if networkController.revertToLocalDNS(alsoRestoreIPv6: true) {
                        didMutateNetworkConfig = true
                    }
                    index += 1
                } else if networkController.revertToLocalDNS() {
                    didMutateNetworkConfig = true
                }

            case .applySecureDNS:
                guard proxy.isRunning else {
                    DaemonLog.error("Refusing to set 127.0.0.1 DNS because local proxy is not running")
                    await handleEvent(.proxyBindFailed("Local DNS proxy on port 53 is not running"))
                    return
                }
                if nextAction == .applyIPv6Disabled {
                    if networkController.applySecureDNS(alsoDisableIPv6: true) {
                        didMutateNetworkConfig = true
                    }
                    index += 1
                } else if networkController.applySecureDNS() {
                    didMutateNetworkConfig = true
                }

            case .applyIPv6Disabled:
                if networkController.applyIPv6Disabled() {
                    didMutateNetworkConfig = true
                }

            case .restoreIPv6:
                if networkController.restoreIPv6() {
                    didMutateNetworkConfig = true
                }

            case .resetDoHConnections:
                proxy.clearCache()
                await dohClient.resetConnections()

            case .flushSystemDNSCache:
                if didMutateNetworkConfig {
                    networkController.flushSystemDNSCache()
                    didMutateNetworkConfig = false
                }

            case .runCaptiveProbe:
                let generation = probeGeneration
                let snapshot = stateMachine.lastSnapshot
                let targetIface = probeInterface(for: snapshot)
                Task { [weak self] in
                    guard let self else { return }
                    let result = await self.prober.probe(captiveState: snapshot.captiveState, interface: targetIface)
                    await self.deliverCaptiveProbeResult(result, snapshot: snapshot, generation: generation)
                }

            case .scheduleCaptiveReprobe(let seconds):
                let generation = probeGeneration
                activeTimerTask?.cancel()
                activeTimerTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    guard !Task.isCancelled else { return }
                    await self?.runScheduledCaptiveProbe(generation: generation)
                }

            case .runDoHVerification:
                let generation = probeGeneration
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        let endpoint = try await self.dohClient.verifyConnectivity()
                        await self.deliverDoHVerification(success: true, endpoint: endpoint, error: nil, generation: generation)
                    } catch {
                        await self.deliverDoHVerification(success: false, endpoint: nil, error: error.localizedDescription, generation: generation)
                    }
                }

            case .scheduleHealthCheck(let seconds):
                let generation = probeGeneration
                activeTimerTask?.cancel()
                activeTimerTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        await self?.runHealthCheck(generation: generation)
                    }
                }
            }
            index += 1
        }
    }

    private func probeInterface(for snapshot: NetworkSnapshot) -> NWInterface? {
        let wifiBSD = snapshot.activeServices.first(where: \.isWiFi)?.bsdInterface
        let preferredBSD = wifiBSD ?? snapshot.primaryInterface
        return interfaceRegistry.interface(named: preferredBSD) ?? interfaceRegistry.anyWiFiInterface()
    }

    private func deliverCaptiveProbeResult(
        _ result: CaptiveProbeResult,
        snapshot: NetworkSnapshot,
        generation: UInt64
    ) async {
        guard generation == probeGeneration else { return }
        let stageNotOnline = snapshot.captiveState.stage?.lowercased() != "online"
        let wasWaitingCaptive = stateMachine.state == .captivePortalWaiting
        if result == .clear, (snapshot.captiveState.indicatesCaptivePortal || wasWaitingCaptive || stageNotOnline) {
            // Scoped HTTP probe confirmed `captive.apple.com` returned 200 Success while macOS had not
            // yet marked the interface Online: officially call CNMarkPortalOnline and reset DoH sockets
            // so macOS releases Captive Isolation immediately for all apps and 1.1.1.1 DoH.
            let bsd = snapshot.activeServices.first(where: \.isWiFi)?.bsdInterface ?? snapshot.primaryInterface ?? "en0"
            networkController.markPortalOnline(interface: bsd)
            await dohClient.resetConnections()
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard generation == probeGeneration else { return }
        }
        await handleEvent(.captiveProbeCompleted(result))
    }

    private func runScheduledCaptiveProbe(generation: UInt64) async {
        guard generation == probeGeneration else { return }
        let snapshot = networkController.currentSnapshot()
        let targetIface = probeInterface(for: snapshot)
        let result = await prober.probe(captiveState: snapshot.captiveState, interface: targetIface)
        await deliverCaptiveProbeResult(result, snapshot: snapshot, generation: generation)
    }

    private func deliverDoHVerification(success: Bool, endpoint: String?, error: String?, generation: UInt64) async {
        guard generation == probeGeneration else { return }
        if let endpoint {
            currentEndpoint = endpoint
        }
        if !success {
            DaemonLog.error("DoH verification failed: \(error ?? "unknown error")")
            await dohClient.resetConnections()
        }
        await handleEvent(.dohVerifyCompleted(success: success, errorMessage: error))
    }

    private func runHealthCheck(generation: UInt64) async {
        guard generation == probeGeneration, stateMachine.state == .secureDNSActive else { return }
        // If real user DNS queries succeeded recently, skip the synthetic HTTPS probe to save CPU & network wakeups.
        if let lastSuccess = proxy.stats.lastSuccessDate, Date().timeIntervalSince(lastSuccess) < 50.0 {
            return
        }
        do {
            let endpoint = try await dohClient.verifyConnectivity()
            currentEndpoint = endpoint
        } catch {
            DaemonLog.error("Periodic DoH health check failed: \(error.localizedDescription)")
            guard generation == probeGeneration else { return }
            await handleEvent(.healthCheckFailed)
        }
    }

    private func makeStatus() -> DaemonStatus {
        let stats = proxy.stats
        return DaemonStatus(
            state: stateMachine.state,
            isEnabled: stateMachine.isEnabled,
            disableIPv6: stateMachine.disableIPv6,
            primaryInterface: stateMachine.lastSnapshot.primaryInterface,
            activeServices: stateMachine.lastSnapshot.activeServices,
            dohEndpoint: stats.lastEndpoint ?? currentEndpoint,
            queriesForwarded: stats.queriesForwarded,
            lastLatencyMs: stats.lastLatencyMs,
            captivePortalURL: stateMachine.captivePortalURL,
            lastError: stateMachine.lastError,
            updatedAt: Date(),
            daemonVersion: WiFiChillShieldConstants.daemonVersion
        )
    }

    private func broadcastStatus() {
        let status = makeStatus()
        lastBroadcastQueries = status.queriesForwarded
        lastBroadcastSnapshot = status
        ipcServer.broadcast(.status(status))
    }

    private func broadcastStatusIfChanged() {
        guard ipcServer.connectedClientCount > 0 else { return }
        let status = makeStatus()
        if let prev = lastBroadcastSnapshot, Self.isVisuallyEquivalent(prev, status) {
            return
        }
        lastBroadcastQueries = status.queriesForwarded
        lastBroadcastSnapshot = status
        ipcServer.broadcast(.status(status))
    }

    private static func isVisuallyEquivalent(_ lhs: DaemonStatus, _ rhs: DaemonStatus) -> Bool {
        lhs.state == rhs.state &&
        lhs.isEnabled == rhs.isEnabled &&
        lhs.disableIPv6 == rhs.disableIPv6 &&
        lhs.primaryInterface == rhs.primaryInterface &&
        lhs.activeServices == rhs.activeServices &&
        lhs.dohEndpoint == rhs.dohEndpoint &&
        lhs.queriesForwarded == rhs.queriesForwarded &&
        lhs.captivePortalURL == rhs.captivePortalURL &&
        lhs.lastError == rhs.lastError &&
        lhs.daemonVersion == rhs.daemonVersion
    }

    private func broadcastTelemetryIfNeeded() {
        guard ipcServer.connectedClientCount > 0 else { return }
        let stats = proxy.stats
        if stats.queriesForwarded != lastBroadcastQueries {
            broadcastStatus()
        }
    }

    // MARK: - Config Persistence

    private static func loadConfig() -> DaemonPersistedConfig {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: WiFiChillShieldConstants.configPath)),
              let config = try? JSONDecoder().decode(DaemonPersistedConfig.self, from: data) else {
            return DaemonPersistedConfig(userExplicitlyPaused: false)
        }
        return config
    }

    private static func saveConfig(_ config: DaemonPersistedConfig) {
        let dirURL = URL(fileURLWithPath: WiFiChillShieldConstants.supportDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(config) {
            try? data.write(to: URL(fileURLWithPath: WiFiChillShieldConstants.configPath), options: .atomic)
        }
    }
}
