import Foundation

public enum ProtectionEvent: Equatable, Sendable {
    case networkSnapshotUpdated(NetworkSnapshot)
    case systemWoke
    case captiveProbeCompleted(CaptiveProbeResult)
    case dohVerifyCompleted(success: Bool, errorMessage: String?)
    case healthCheckFailed
    case setEnabled(Bool)
    case setDisableIPv6(Bool)
    case restoreAndPauseForQuit
    case resumeFromAppLaunch
    case forceReprobe
    case proxyBindFailed(String)
}

public enum ProtectionAction: Equatable, Sendable {
    case revertToLocalDNS
    case applySecureDNS
    case applyIPv6Disabled
    case restoreIPv6
    case resetDoHConnections
    case flushSystemDNSCache
    case runCaptiveProbe
    case scheduleCaptiveReprobe(seconds: TimeInterval)
    case runDoHVerification
    case scheduleHealthCheck(seconds: TimeInterval)
    case cancelTimers
}

/// Pure, deterministic state machine controlling captive-portal handoff and encrypted 1.1.1.1 DNS switching.
public struct ProtectionStateMachine: Sendable {
    public private(set) var state: ProtectionState = .offline
    public private(set) var isEnabled: Bool
    public private(set) var userExplicitlyPaused: Bool
    public private(set) var disableIPv6: Bool
    public private(set) var lastSnapshot: NetworkSnapshot = NetworkSnapshot()
    public private(set) var lastNetworkFingerprint: String?
    public private(set) var captivePortalURL: String?
    public private(set) var lastError: String?
    private var captiveRetryCount: Int = 0

    public let captiveReprobeInterval: TimeInterval
    public let unreachableRetryInterval: TimeInterval
    public let dohRetryInterval: TimeInterval
    public let healthCheckInterval: TimeInterval

    public init(
        isEnabled: Bool = true,
        userExplicitlyPaused: Bool = false,
        disableIPv6: Bool = false,
        captiveReprobeInterval: TimeInterval = 2.0,
        unreachableRetryInterval: TimeInterval = 3.0,
        dohRetryInterval: TimeInterval = 5.0,
        healthCheckInterval: TimeInterval = 60.0
    ) {
        self.isEnabled = isEnabled
        self.userExplicitlyPaused = userExplicitlyPaused
        self.disableIPv6 = disableIPv6
        self.captiveReprobeInterval = captiveReprobeInterval
        self.unreachableRetryInterval = unreachableRetryInterval
        self.dohRetryInterval = dohRetryInterval
        self.healthCheckInterval = healthCheckInterval
        if !isEnabled {
            self.state = .pausedLocalDNS
        }
    }

    public mutating func handle(_ event: ProtectionEvent) -> [ProtectionAction] {
        switch event {
        case .proxyBindFailed(let message):
            lastError = message
            state = .error(message)
            return [.cancelTimers, .revertToLocalDNS, .restoreIPv6, .flushSystemDNSCache]

        case .setEnabled(let enabled):
            let wasAlreadyActive = isEnabled && state == .secureDNSActive
            isEnabled = enabled
            userExplicitlyPaused = !enabled
            lastError = nil
            if !enabled {
                captivePortalURL = nil
                state = .pausedLocalDNS
                return [.cancelTimers, .revertToLocalDNS, .restoreIPv6, .flushSystemDNSCache]
            }
            if wasAlreadyActive {
                return []
            }
            return beginProbingIfOnline()

        case .setDisableIPv6(let disabled):
            disableIPv6 = disabled
            guard isEnabled, state == .secureDNSActive else {
                return disabled ? [] : [.restoreIPv6]
            }
            return disabled ? [.applyIPv6Disabled, .flushSystemDNSCache] : [.restoreIPv6, .flushSystemDNSCache]

        case .restoreAndPauseForQuit:
            isEnabled = false
            // Preserve userExplicitlyPaused so launching the app next time resumes automatically
            // unless the user had explicitly paused protection.
            captivePortalURL = nil
            state = .pausedLocalDNS
            return [.cancelTimers, .revertToLocalDNS, .restoreIPv6, .flushSystemDNSCache]

        case .resumeFromAppLaunch:
            guard !userExplicitlyPaused else {
                isEnabled = false
                state = .pausedLocalDNS
                return []
            }
            if !isEnabled {
                isEnabled = true
                return beginProbingIfOnline()
            }
            return []

        case .forceReprobe:
            guard isEnabled else { return [] }
            lastError = nil
            return beginProbingIfOnline()

        case .systemWoke:
            guard isEnabled else { return [] }
            guard lastSnapshot.hasActiveNetwork else {
                state = .offline
                return [.cancelTimers, .revertToLocalDNS]
            }
            // After sleep/wake, revert to local DHCP DNS and re-verify captive login + DoH
            return beginProbingIfOnline()

        case .networkSnapshotUpdated(let snapshot):
            let previousCaptiveWaiting = lastSnapshot.captiveState.indicatesCaptivePortal
            let previousFingerprint = lastNetworkFingerprint
            lastSnapshot = snapshot

            if !snapshot.hasActiveNetwork {
                lastNetworkFingerprint = nil
                captivePortalURL = nil
                if isEnabled {
                    state = .offline
                } else {
                    state = .pausedLocalDNS
                }
                return [.cancelTimers, .revertToLocalDNS, .restoreIPv6]
            }

            if !isEnabled {
                lastNetworkFingerprint = snapshot.networkFingerprint
                state = .pausedLocalDNS
                return []
            }

            if case .error = state {
                // Keep fatal proxy error until resolved
                return []
            }

            let newFingerprint = snapshot.networkFingerprint
            let networkChanged = (previousFingerprint == nil) || (previousFingerprint != newFingerprint)
            lastNetworkFingerprint = newFingerprint

            if networkChanged {
                // Always revert to local DHCP DNS on any network/Wi-Fi/interface change
                // so captive portals load reliably before switching to encrypted 1.1.1.1 DoH.
                return beginProbingIfOnline()
            }

            // Same network fingerprint: inspect macOS CaptiveNetwork transitions
            if snapshot.captiveState.indicatesCaptivePortal {
                if state == .secureDNSActive || state == .verifyingDoH {
                    captiveRetryCount = 0
                    state = .captivePortalWaiting
                    return [
                        .cancelTimers,
                        .revertToLocalDNS,
                        .restoreIPv6,
                        .flushSystemDNSCache,
                        .resetDoHConnections,
                        .scheduleCaptiveReprobe(seconds: captiveReprobeInterval)
                    ]
                }
                return []
            }

            // CaptiveNetwork WaitingOnUI just cleared: probe immediately!
            if previousCaptiveWaiting && !snapshot.captiveState.indicatesCaptivePortal && state == .captivePortalWaiting {
                captiveRetryCount = 0
                state = .probingLocalDNS
                return [.cancelTimers, .runCaptiveProbe]
            }

            // If we are in secureDNSActive and an active service lost 127.0.0.1 or IPv6 off, re-apply it.
            if state == .secureDNSActive {
                var repairActions: [ProtectionAction] = []
                if snapshot.activeServices.contains(where: { !$0.isUsingLocalProxyDNS }) {
                    repairActions.append(.applySecureDNS)
                }
                if disableIPv6 && snapshot.activeServices.contains(where: { !$0.isIPv6Disabled }) {
                    repairActions.append(.applyIPv6Disabled)
                }
                return repairActions
            }

            return []

        case .captiveProbeCompleted(let result):
            guard isEnabled else { return [] }
            guard lastSnapshot.hasActiveNetwork else {
                state = .offline
                return [.cancelTimers, .revertToLocalDNS]
            }

            switch result {
            case .clear:
                // Keep captivePortalURL until DoH verification actually succeeds (so fallback keeps the real portal URL)
                state = .verifyingDoH
                return [.cancelTimers, .runDoHVerification]

            case .captiveDetected(let redirectURL):
                if let redirectURL, !redirectURL.isEmpty {
                    captivePortalURL = redirectURL
                }
                let delay = nextBackoffInterval(base: captiveReprobeInterval)
                state = .captivePortalWaiting
                return [.cancelTimers, .scheduleCaptiveReprobe(seconds: delay)]

            case .unreachable(let reason):
                lastError = reason
                let delay = nextBackoffInterval(base: unreachableRetryInterval)
                state = .captivePortalWaiting
                return [.cancelTimers, .scheduleCaptiveReprobe(seconds: delay)]
            }

        case .dohVerifyCompleted(let success, let errorMessage):
            guard isEnabled else { return [] }
            guard lastSnapshot.hasActiveNetwork else {
                state = .offline
                return [.cancelTimers, .revertToLocalDNS]
            }

            if success {
                lastError = nil
                captivePortalURL = nil
                captiveRetryCount = 0
                state = .secureDNSActive
                var actions: [ProtectionAction] = [.cancelTimers, .applySecureDNS]
                if disableIPv6 {
                    actions.append(.applyIPv6Disabled)
                }
                actions.append(.flushSystemDNSCache)
                actions.append(.scheduleHealthCheck(seconds: healthCheckInterval))
                return actions
            } else {
                lastError = errorMessage ?? "Unable to reach 1.1.1.1 DoH"
                let delay = nextBackoffInterval(base: dohRetryInterval)
                state = .captivePortalWaiting
                // Stay on local DHCP DNS so internet isn't disrupted; retry with gentle backoff
                return [
                    .cancelTimers,
                    .revertToLocalDNS,
                    .scheduleCaptiveReprobe(seconds: delay)
                ]
            }

        case .healthCheckFailed:
            guard isEnabled, state == .secureDNSActive else { return [] }
            // Likely mid-session captive portal expiration or upstream outage: revert to local DNS & re-probe
            return beginProbingIfOnline()
        }
    }

    private mutating func nextBackoffInterval(base: TimeInterval) -> TimeInterval {
        // Gentle backoff when parked on an unauthenticated hotspot: 1x, 1.5x, 2.5x, 4x, 6x (capped at 15s)
        let multipliers: [Double] = [1.0, 1.5, 2.5, 4.0, 6.0]
        let idx = min(captiveRetryCount, multipliers.count - 1)
        captiveRetryCount += 1
        return min(base * multipliers[idx], max(base, 15.0))
    }

    private mutating func beginProbingIfOnline() -> [ProtectionAction] {
        guard lastSnapshot.hasActiveNetwork else {
            state = .offline
            captiveRetryCount = 0
            return [.cancelTimers, .revertToLocalDNS, .restoreIPv6]
        }
        captivePortalURL = nil
        captiveRetryCount = 0
        state = .probingLocalDNS
        return [
            .cancelTimers,
            .revertToLocalDNS,
            .restoreIPv6,
            .flushSystemDNSCache,
            .resetDoHConnections,
            .runCaptiveProbe
        ]
    }
}
