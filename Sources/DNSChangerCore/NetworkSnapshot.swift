import Foundation

public struct NetworkServiceInfo: Codable, Equatable, Sendable, Hashable {
    public let serviceID: String
    public let userDefinedName: String
    public let bsdInterface: String
    public let isWiFi: Bool
    public let ipv4Addresses: [String]
    public let router: String?
    public let currentDNSServers: [String]
    public let dhcpDNSServers: [String]
    public let isIPv6Disabled: Bool

    public init(
        serviceID: String,
        userDefinedName: String,
        bsdInterface: String,
        isWiFi: Bool,
        ipv4Addresses: [String] = [],
        router: String? = nil,
        currentDNSServers: [String] = [],
        dhcpDNSServers: [String] = [],
        isIPv6Disabled: Bool = false
    ) {
        self.serviceID = serviceID
        self.userDefinedName = userDefinedName
        self.bsdInterface = bsdInterface
        self.isWiFi = isWiFi
        self.ipv4Addresses = ipv4Addresses
        self.router = router
        self.currentDNSServers = currentDNSServers
        self.dhcpDNSServers = dhcpDNSServers
        self.isIPv6Disabled = isIPv6Disabled
    }

    public var isUsingLocalProxyDNS: Bool {
        currentDNSServers == ["127.0.0.1"]
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.serviceID = try c.decode(String.self, forKey: .serviceID)
        self.userDefinedName = try c.decode(String.self, forKey: .userDefinedName)
        self.bsdInterface = try c.decode(String.self, forKey: .bsdInterface)
        self.isWiFi = try c.decode(Bool.self, forKey: .isWiFi)
        self.ipv4Addresses = try c.decodeIfPresent([String].self, forKey: .ipv4Addresses) ?? []
        self.router = try c.decodeIfPresent(String.self, forKey: .router)
        self.currentDNSServers = try c.decodeIfPresent([String].self, forKey: .currentDNSServers) ?? []
        self.dhcpDNSServers = try c.decodeIfPresent([String].self, forKey: .dhcpDNSServers) ?? []
        self.isIPv6Disabled = try c.decodeIfPresent(Bool.self, forKey: .isIPv6Disabled) ?? false
    }
}

public struct CaptiveNetworkState: Codable, Equatable, Sendable, Hashable {
    public let stage: String?
    public let waitingOnUI: Bool

    public init(stage: String? = nil, waitingOnUI: Bool = false) {
        self.stage = stage
        self.waitingOnUI = waitingOnUI
    }

    public var indicatesCaptivePortal: Bool {
        if waitingOnUI { return true }
        if let stage = stage?.lowercased() {
            return stage == "captive" || stage == "captiveportal"
        }
        return false
    }
}

public struct NetworkSnapshot: Codable, Equatable, Sendable {
    public let primaryServiceID: String?
    public let primaryInterface: String?
    public let primaryRouter: String?
    public let activeServices: [NetworkServiceInfo]
    public let wifiProfileID: String?
    public let wifiAutoJoinTimestamp: String?
    public let captiveState: CaptiveNetworkState

    public init(
        primaryServiceID: String? = nil,
        primaryInterface: String? = nil,
        primaryRouter: String? = nil,
        activeServices: [NetworkServiceInfo] = [],
        wifiProfileID: String? = nil,
        wifiAutoJoinTimestamp: String? = nil,
        captiveState: CaptiveNetworkState = CaptiveNetworkState()
    ) {
        self.primaryServiceID = primaryServiceID
        self.primaryInterface = primaryInterface
        self.primaryRouter = primaryRouter
        self.activeServices = activeServices
        self.wifiProfileID = wifiProfileID
        self.wifiAutoJoinTimestamp = wifiAutoJoinTimestamp
        self.captiveState = captiveState
    }

    public var hasActiveNetwork: Bool {
        !activeServices.isEmpty || primaryServiceID != nil
    }

    /// Deterministic fingerprint that changes whenever the user switches Wi-Fi networks,
    /// gets a new router/IP lease, or brings up/down an active network interface.
    /// Deliberately excludes `currentDNSServers` so our own DNS changes do NOT re-trigger
    /// a network-change event.
    public var networkFingerprint: String {
        let sortedServices = activeServices
            .sorted { $0.serviceID < $1.serviceID }
            .map { svc in
                "\(svc.serviceID)|\(svc.bsdInterface)|\(svc.ipv4Addresses.sorted().joined(separator: ","))|\(svc.router ?? "")|\(svc.dhcpDNSServers.joined(separator: ","))"
            }
            .joined(separator: ";")

        return [
            primaryServiceID ?? "none",
            primaryInterface ?? "none",
            primaryRouter ?? "none",
            wifiProfileID ?? "none",
            wifiAutoJoinTimestamp ?? "none",
            sortedServices
        ].joined(separator: "#")
    }
}
