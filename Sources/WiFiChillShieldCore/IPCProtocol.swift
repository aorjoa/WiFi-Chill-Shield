import Foundation

public enum WiFiChillShieldConstants {
    public static let appBundleID = "com.wifichillshield.app"
    public static let daemonLabel = "com.wifichillshield.helper"
    public static let daemonPlistName = "com.wifichillshield.helper.plist"
    public static let daemonBundleProgram = "Contents/Library/HelperTools/wifichillshieldd"
    public static let legacyDaemonLabel = "com.wifichillshield.daemon"
    public static let socketPath = "/var/run/wifichillshieldd.sock"
    public static let supportDirectory = "/Library/Application Support/WiFiChillShield"
    public static let daemonInstallPath = "/Library/Application Support/WiFiChillShield/wifichillshieldd"
    public static let launchDaemonPlistPath = "/Library/LaunchDaemons/com.wifichillshield.daemon.plist"
    public static let managedServicesPath = "/Library/Application Support/WiFiChillShield/managed-services.json"
    public static let managedIPv6Path = "/Library/Application Support/WiFiChillShield/managed-ipv6.json"
    public static let configPath = "/Library/Application Support/WiFiChillShield/config.json"
    public static let logPath = "/var/log/wifichillshieldd.log"
    public static let daemonVersion = "1.5.0"
    public static let primaryDoHEndpoint = "https://1.1.1.1/dns-query"
    public static let secondaryDoHEndpoint = "https://1.0.0.1/dns-query"
    public static let captiveProbeURL = "http://captive.apple.com/hotspot-detect.html"
}

public enum ProtectionState: Codable, Equatable, Sendable {
    case offline
    case pausedLocalDNS
    case probingLocalDNS
    case captivePortalWaiting
    case verifyingDoH
    case secureDNSActive
    case error(String)

    public var isSecureActive: Bool {
        if case .secureDNSActive = self { return true }
        return false
    }

    public var isWaitingOrProbing: Bool {
        switch self {
        case .probingLocalDNS, .captivePortalWaiting, .verifyingDoH:
            return true
        default:
            return false
        }
    }

    public var displayTitle: String {
        switch self {
        case .offline:
            return "Offline"
        case .pausedLocalDNS:
            return "Local DHCP DNS (Paused)"
        case .probingLocalDNS:
            return "Checking Network (Local DNS)"
        case .captivePortalWaiting:
            return "Waiting for Captive Login"
        case .verifyingDoH:
            return "Connecting to 1.1.1.1 DoH…"
        case .secureDNSActive:
            return "Secure DNS 1.1.1.1 Active"
        case .error(let message):
            return "Error: \(message)"
        }
    }
}

public struct DaemonStatus: Codable, Equatable, Sendable {
    public let state: ProtectionState
    public let isEnabled: Bool
    public let disableIPv6: Bool
    public let primaryInterface: String?
    public let activeServices: [NetworkServiceInfo]
    public let dohEndpoint: String
    public let queriesForwarded: UInt64
    public let lastLatencyMs: Double?
    public let captivePortalURL: String?
    public let lastError: String?
    public let updatedAt: Date
    public let daemonVersion: String

    public init(
        state: ProtectionState,
        isEnabled: Bool,
        disableIPv6: Bool = false,
        primaryInterface: String? = nil,
        activeServices: [NetworkServiceInfo] = [],
        dohEndpoint: String = WiFiChillShieldConstants.primaryDoHEndpoint,
        queriesForwarded: UInt64 = 0,
        lastLatencyMs: Double? = nil,
        captivePortalURL: String? = nil,
        lastError: String? = nil,
        updatedAt: Date = Date(),
        daemonVersion: String = WiFiChillShieldConstants.daemonVersion
    ) {
        self.state = state
        self.isEnabled = isEnabled
        self.disableIPv6 = disableIPv6
        self.primaryInterface = primaryInterface
        self.activeServices = activeServices
        self.dohEndpoint = dohEndpoint
        self.queriesForwarded = queriesForwarded
        self.lastLatencyMs = lastLatencyMs
        self.captivePortalURL = captivePortalURL
        self.lastError = lastError
        self.updatedAt = updatedAt
        self.daemonVersion = daemonVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.state = try c.decode(ProtectionState.self, forKey: .state)
        self.isEnabled = try c.decode(Bool.self, forKey: .isEnabled)
        self.disableIPv6 = try c.decodeIfPresent(Bool.self, forKey: .disableIPv6) ?? false
        self.primaryInterface = try c.decodeIfPresent(String.self, forKey: .primaryInterface)
        self.activeServices = try c.decodeIfPresent([NetworkServiceInfo].self, forKey: .activeServices) ?? []
        self.dohEndpoint = try c.decodeIfPresent(String.self, forKey: .dohEndpoint) ?? WiFiChillShieldConstants.primaryDoHEndpoint
        self.queriesForwarded = try c.decodeIfPresent(UInt64.self, forKey: .queriesForwarded) ?? 0
        self.lastLatencyMs = try c.decodeIfPresent(Double.self, forKey: .lastLatencyMs)
        self.captivePortalURL = try c.decodeIfPresent(String.self, forKey: .captivePortalURL)
        self.lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.daemonVersion = try c.decodeIfPresent(String.self, forKey: .daemonVersion) ?? "1.0.0"
    }
}

public enum DaemonCommand: Codable, Equatable, Sendable {
    case getStatus
    case setEnabled(Bool)
    case setDisableIPv6(Bool)
    case forceReprobe
    case restoreAndPauseForQuit
    case resumeFromAppLaunch
    case reloadDaemon
}

public enum DaemonMessage: Codable, Equatable, Sendable {
    case status(DaemonStatus)
    case ack(ok: Bool, message: String?)
}

public enum IPCFraming {
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try makeEncoder().encode(value)
        data.append(0x0A) // '\n'
        return data
    }

    public static func decodeLine<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }
}
