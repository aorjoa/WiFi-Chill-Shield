import Foundation
import SystemConfiguration
import SystemConfiguration.CaptiveNetwork
import IOKit
import IOKit.pwr_mgt
import WiFiChillShieldCore

/// Manages macOS network service inspection, SCDynamicStore notifications,
/// SCPreferences DNS switching, power wake monitoring, and DNS cache flushing.
final class SystemNetworkController: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.wifichillshield.system-network", qos: .utility)
    private var dynamicStore: SCDynamicStore?
    private var debounceWorkItem: DispatchWorkItem?

    private var powerRootPort: io_connect_t = 0
    private var powerNotificationPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0

    private var managedServiceIDs: Set<String> = []
    private var disabledIPv6ServiceIDs: Set<String> = []
    private var onNetworkChange: (@Sendable (NetworkSnapshot) -> Void)?
    private var onSystemWake: (@Sendable () -> Void)?

    // Standard IOKit power management message codes (from IOKit/IOMessage.h)
    private static let kMsgCanSystemSleep: UInt32 = 0xE0000270
    private static let kMsgSystemWillSleep: UInt32 = 0xE0000280
    private static let kMsgSystemHasPoweredOn: UInt32 = 0xE0000300

    init() {
        self.managedServiceIDs = Self.loadServiceIDs(from: WiFiChillShieldConstants.managedServicesPath)
        self.disabledIPv6ServiceIDs = Self.loadServiceIDs(from: WiFiChillShieldConstants.managedIPv6Path)
    }

    deinit {
        stopMonitoring()
    }

    func startMonitoring(
        onNetworkChange: @escaping @Sendable (NetworkSnapshot) -> Void,
        onSystemWake: @escaping @Sendable () -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.onNetworkChange = onNetworkChange
            self.onSystemWake = onSystemWake
            self.setupDynamicStore()
            self.setupPowerNotifications()

            // Emit initial snapshot immediately
            let initial = self.readNetworkSnapshotSync()
            onNetworkChange(initial)
        }
    }

    func stopMonitoring() {
        queue.sync {
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            if let store = dynamicStore {
                SCDynamicStoreSetDispatchQueue(store, nil)
                dynamicStore = nil
            }
            if powerNotifier != 0 {
                IODeregisterForSystemPower(&powerNotifier)
                powerNotifier = 0
            }
            if let port = powerNotificationPort {
                IONotificationPortDestroy(port)
                powerNotificationPort = nil
            }
            if powerRootPort != 0 {
                IOServiceClose(powerRootPort)
                powerRootPort = 0
            }
        }
    }

    func currentSnapshot() -> NetworkSnapshot {
        queue.sync {
            readNetworkSnapshotSync()
        }
    }

    /// Sets DNS to `["127.0.0.1"]` (and optionally disables IPv6) on all active managed services
    /// in a single `SCPreferences` transaction. Returns `true` if any system setting changed.
    @discardableResult
    func applySecureDNS(alsoDisableIPv6: Bool = false) -> Bool {
        queue.sync {
            let snapshot = readNetworkSnapshotSync()
            let targetIDs = snapshot.activeServices.map(\.serviceID)
            guard !targetIDs.isEmpty else { return false }

            guard let prefs = SCPreferencesCreate(nil, "com.wifichillshield.helper" as CFString, nil) else {
                DaemonLog.error("SCPreferencesCreate failed when applying secure DNS")
                return false
            }
            guard lockPreferences(prefs) else {
                DaemonLog.error("Failed to lock SCPreferences when applying secure DNS")
                return false
            }
            defer { SCPreferencesUnlock(prefs) }

            var dnsChanged = false
            var ipv6Changed = false
            for serviceID in targetIDs {
                guard let service = SCNetworkServiceCopy(prefs, serviceID as CFString) else { continue }
                if setDNSServers(["127.0.0.1"], on: service) {
                    dnsChanged = true
                }
                managedServiceIDs.insert(serviceID)

                if alsoDisableIPv6,
                   let ipv6Proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv6),
                   SCNetworkProtocolGetEnabled(ipv6Proto),
                   SCNetworkProtocolSetEnabled(ipv6Proto, false) {
                    ipv6Changed = true
                    disabledIPv6ServiceIDs.insert(serviceID)
                }
            }

            let changed = dnsChanged || ipv6Changed
            if changed {
                if !SCPreferencesCommitChanges(prefs) || !SCPreferencesApplyChanges(prefs) {
                    DaemonLog.error("SCPreferences commit/apply failed when applying secure network settings")
                    return false
                }
                if dnsChanged {
                    DaemonLog.info("Applied 127.0.0.1 DNS to \(targetIDs.count) active service(s)")
                }
                if ipv6Changed {
                    DaemonLog.info("Disabled IPv6 on \(disabledIPv6ServiceIDs.count) active service(s)")
                }
            }
            Self.saveServiceIDs(managedServiceIDs, to: WiFiChillShieldConstants.managedServicesPath)
            if alsoDisableIPv6 {
                Self.saveServiceIDs(disabledIPv6ServiceIDs, to: WiFiChillShieldConstants.managedIPv6Path)
            }
            return changed
        }
    }

    /// Disables IPv6 on all currently active managed network services while preserving
    /// each service's underlying ConfigMethod (e.g. Automatic or LinkLocal) for clean restoration.
    @discardableResult
    func applyIPv6Disabled() -> Bool {
        queue.sync {
            let snapshot = readNetworkSnapshotSync()
            let targetIDs = snapshot.activeServices.map(\.serviceID)
            guard !targetIDs.isEmpty else { return false }

            guard let prefs = SCPreferencesCreate(nil, "com.wifichillshield.helper" as CFString, nil) else {
                DaemonLog.error("SCPreferencesCreate failed when disabling IPv6")
                return false
            }
            guard lockPreferences(prefs) else {
                DaemonLog.error("Failed to lock SCPreferences when disabling IPv6")
                return false
            }
            defer { SCPreferencesUnlock(prefs) }

            var changed = false
            for serviceID in targetIDs {
                guard let service = SCNetworkServiceCopy(prefs, serviceID as CFString),
                      let ipv6Proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv6) else {
                    continue
                }
                if SCNetworkProtocolGetEnabled(ipv6Proto) {
                    if SCNetworkProtocolSetEnabled(ipv6Proto, false) {
                        changed = true
                        disabledIPv6ServiceIDs.insert(serviceID)
                    }
                }
            }

            if changed {
                if !SCPreferencesCommitChanges(prefs) || !SCPreferencesApplyChanges(prefs) {
                    DaemonLog.error("SCPreferences commit/apply failed when disabling IPv6")
                    return false
                } else {
                    DaemonLog.info("Disabled IPv6 on \(disabledIPv6ServiceIDs.count) active service(s)")
                }
            }
            Self.saveServiceIDs(disabledIPv6ServiceIDs, to: WiFiChillShieldConstants.managedIPv6Path)
            return changed
        }
    }

    /// Restores IPv6 on every service previously disabled by WiFi Chill Shield, leaving any
    /// services where the user had manually disabled IPv6 untouched.
    @discardableResult
    func restoreIPv6() -> Bool {
        queue.sync {
            guard !disabledIPv6ServiceIDs.isEmpty else { return false }

            guard let prefs = SCPreferencesCreate(nil, "com.wifichillshield.helper" as CFString, nil) else {
                DaemonLog.error("SCPreferencesCreate failed when restoring IPv6")
                return false
            }
            guard lockPreferences(prefs) else {
                DaemonLog.error("Failed to lock SCPreferences when restoring IPv6")
                return false
            }
            defer { SCPreferencesUnlock(prefs) }

            var changed = false
            for serviceID in disabledIPv6ServiceIDs {
                guard let service = SCNetworkServiceCopy(prefs, serviceID as CFString),
                      let ipv6Proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv6) else {
                    continue
                }
                if !SCNetworkProtocolGetEnabled(ipv6Proto) {
                    if SCNetworkProtocolSetEnabled(ipv6Proto, true) {
                        changed = true
                        DaemonLog.info("Restored IPv6 on service \(serviceID)")
                    }
                }
            }

            disabledIPv6ServiceIDs.removeAll()

            if changed {
                if !SCPreferencesCommitChanges(prefs) || !SCPreferencesApplyChanges(prefs) {
                    DaemonLog.error("SCPreferences commit/apply failed when restoring IPv6")
                    return false
                }
            }
            Self.saveServiceIDs(disabledIPv6ServiceIDs, to: WiFiChillShieldConstants.managedIPv6Path)
            return changed
        }
    }

    /// Restores DHCP/local DNS (`Empty`) (and optionally restores IPv6) on managed services
    /// in a single `SCPreferences` transaction. Returns `true` if any system setting changed.
    @discardableResult
    func revertToLocalDNS(alsoRestoreIPv6: Bool = false) -> Bool {
        queue.sync {
            guard let prefs = SCPreferencesCreate(nil, "com.wifichillshield.helper" as CFString, nil) else {
                DaemonLog.error("SCPreferencesCreate failed when reverting to local DNS")
                return false
            }
            guard lockPreferences(prefs) else {
                DaemonLog.error("Failed to lock SCPreferences when reverting to local DNS")
                return false
            }
            defer { SCPreferencesUnlock(prefs) }

            let allServices = (SCNetworkServiceCopyAll(prefs) as? [SCNetworkService]) ?? []
            var changed = false

            for service in allServices {
                guard let sid = SCNetworkServiceGetServiceID(service) as String? else { continue }
                let current = readConfiguredDNSServers(from: service)
                if current == ["127.0.0.1"] {
                    if setDNSServers(nil, on: service) {
                        changed = true
                        DaemonLog.info("Restored DHCP local DNS on service \(sid)")
                    }
                }
                managedServiceIDs.remove(sid)

                if alsoRestoreIPv6, disabledIPv6ServiceIDs.contains(sid),
                   let ipv6Proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv6),
                   !SCNetworkProtocolGetEnabled(ipv6Proto),
                   SCNetworkProtocolSetEnabled(ipv6Proto, true) {
                    changed = true
                    DaemonLog.info("Restored IPv6 on service \(sid)")
                }
            }

            if alsoRestoreIPv6 {
                disabledIPv6ServiceIDs.removeAll()
            }

            if changed {
                if !SCPreferencesCommitChanges(prefs) || !SCPreferencesApplyChanges(prefs) {
                    DaemonLog.error("SCPreferences commit/apply failed when restoring local network settings")
                    return false
                }
            }
            Self.saveServiceIDs(managedServiceIDs, to: WiFiChillShieldConstants.managedServicesPath)
            if alsoRestoreIPv6 {
                Self.saveServiceIDs(disabledIPv6ServiceIDs, to: WiFiChillShieldConstants.managedIPv6Path)
            }
            return changed
        }
    }

    func flushSystemDNSCache() {
        runUtility("/usr/bin/dscacheutil", arguments: ["-flushcache"])
        runUtility("/usr/bin/killall", arguments: ["-HUP", "mDNSResponder"])
    }

    /// Notifies macOS CaptiveNetwork (via the official `CNMarkPortalOnline` API) that an interface
    /// has completed captive authentication and now passes `captive.apple.com` verification,
    /// releasing the interface from macOS Captive Isolation immediately.
    func markPortalOnline(interface bsdName: String) {
        let ok = CNMarkPortalOnline(bsdName as CFString)
        DaemonLog.info("CNMarkPortalOnline(\(bsdName)) -> \(ok)")
    }

    // MARK: - Private: Dynamic Store & Power Notifications

    private func setupDynamicStore() {
        var context = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            let controller = Unmanaged<SystemNetworkController>.fromOpaque(info).takeUnretainedValue()
            controller.scheduleDebouncedSnapshot()
        }

        guard let store = SCDynamicStoreCreate(nil, "com.wifichillshield.daemon" as CFString, callback, &context) else {
            DaemonLog.error("Failed to create SCDynamicStore")
            return
        }

        let keys: [CFString] = [
            "State:/Network/Global/IPv4" as CFString,
            "State:/Network/Global/IPv6" as CFString
        ]
        let patterns: [CFString] = [
            "State:/Network/Interface/.*/IPv4" as CFString,
            "State:/Network/Interface/.*/AirPort" as CFString,
            "State:/Network/Interface/.*/CaptiveNetwork" as CFString,
            "State:/Network/Service/.*/DHCP" as CFString,
            "State:/Network/Service/.*/IPv4" as CFString,
            "State:/Network/Service/.*/DNS" as CFString
        ]

        SCDynamicStoreSetNotificationKeys(store, keys as CFArray, patterns as CFArray)
        SCDynamicStoreSetDispatchQueue(store, queue)
        self.dynamicStore = store
    }

    private func scheduleDebouncedSnapshot() {
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let snapshot = self.readNetworkSnapshotSync()
            self.onNetworkChange?(snapshot)
        }
        debounceWorkItem = item
        queue.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    private func setupPowerNotifications() {
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceInterestCallback = { refcon, _, messageType, messageArgument in
            guard let refcon else { return }
            let controller = Unmanaged<SystemNetworkController>.fromOpaque(refcon).takeUnretainedValue()
            switch messageType {
            case SystemNetworkController.kMsgCanSystemSleep,
                 SystemNetworkController.kMsgSystemWillSleep:
                IOAllowPowerChange(controller.powerRootPort, Int(bitPattern: messageArgument))
            case SystemNetworkController.kMsgSystemHasPoweredOn:
                DaemonLog.info("System woke from sleep; scheduling network re-check")
                controller.queue.asyncAfter(deadline: .now() + 1.0) {
                    controller.onSystemWake?()
                }
            default:
                break
            }
        }

        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = 0
        let rootPort = IORegisterForSystemPower(refcon, &notifyPort, callback, &notifier)
        if rootPort != 0, let notifyPort {
            IONotificationPortSetDispatchQueue(notifyPort, queue)
            self.powerRootPort = rootPort
            self.powerNotificationPort = notifyPort
            self.powerNotifier = notifier
        } else {
            DaemonLog.error("Failed to register for IOKit system power notifications")
        }
    }

    // MARK: - Private: Reading Network Snapshot

    private func readNetworkSnapshotSync() -> NetworkSnapshot {
        let store = dynamicStore ?? SCDynamicStoreCreate(nil, "com.wifichillshield.reader" as CFString, nil, nil)
        guard let store else { return NetworkSnapshot() }

        let globalIPv4 = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any]
        let globalIPv6 = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv6" as CFString) as? [String: Any]

        let primaryServiceID = (globalIPv4?["PrimaryService"] as? String) ?? (globalIPv6?["PrimaryService"] as? String)
        let primaryInterface = (globalIPv4?["PrimaryInterface"] as? String) ?? (globalIPv6?["PrimaryInterface"] as? String)
        let primaryRouter = (globalIPv4?["Router"] as? String) ?? (globalIPv6?["Router"] as? String)

        var activeServices: [NetworkServiceInfo] = []
        var wifiProfileID: String?
        var wifiAutoJoinTimestamp: String?
        var combinedCaptiveState = CaptiveNetworkState()

        if let prefs = SCPreferencesCreate(nil, "com.wifichillshield.reader" as CFString, nil),
           let services = SCNetworkServiceCopyAll(prefs) as? [SCNetworkService] {
            for service in services {
                guard SCNetworkServiceGetEnabled(service) else { continue }
                guard let serviceID = SCNetworkServiceGetServiceID(service) as String? else { continue }
                guard let interface = SCNetworkServiceGetInterface(service) else { continue }
                guard let bsdName = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }

                // Ignore loopback and virtual VPN tunnels
                if bsdName.hasPrefix("lo") || bsdName.hasPrefix("utun") || bsdName.hasPrefix("ipsec") || bsdName.hasPrefix("ppp") {
                    continue
                }

                let ipv4State = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(serviceID)/IPv4" as CFString) as? [String: Any]
                let ipv6State = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(serviceID)/IPv6" as CFString) as? [String: Any]

                let ipv4Addresses = (ipv4State?["Addresses"] as? [String]) ?? []
                let ipv6Addresses = (ipv6State?["Addresses"] as? [String]) ?? []
                guard !ipv4Addresses.isEmpty || !ipv6Addresses.isEmpty else {
                    continue
                }

                let router = (ipv4State?["Router"] as? String) ?? (ipv6State?["Router"] as? String)
                let userDefinedName = (SCNetworkServiceGetName(service) as String?) ?? bsdName
                let interfaceType = SCNetworkInterfaceGetInterfaceType(interface)
                let isWiFi = (interfaceType == kSCNetworkInterfaceTypeIEEE80211) || userDefinedName.localizedCaseInsensitiveContains("wi-fi")

                let currentDNS = readConfiguredDNSServers(from: service)
                let dhcpDNS = readDHCPDNSServers(store: store, serviceID: serviceID)
                let ipv6Disabled = isIPv6Disabled(on: service)

                activeServices.append(
                    NetworkServiceInfo(
                        serviceID: serviceID,
                        userDefinedName: userDefinedName,
                        bsdInterface: bsdName,
                        isWiFi: isWiFi,
                        ipv4Addresses: ipv4Addresses,
                        router: router,
                        currentDNSServers: currentDNS,
                        dhcpDNSServers: dhcpDNS,
                        isIPv6Disabled: ipv6Disabled
                    )
                )

                if isWiFi {
                    if let airport = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(bsdName)/AirPort" as CFString) as? [String: Any] {
                        if let pid = airport["ProfileID"] as? String {
                            wifiProfileID = pid
                        }
                        if let ts = airport["AutoJoinTimestamp"] {
                            wifiAutoJoinTimestamp = "\(ts)"
                        }
                    }
                }

                if let captive = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(bsdName)/CaptiveNetwork" as CFString) as? [String: Any] {
                    let stage = captive["Stage"] as? String
                    let waiting = (captive["WaitingOnUI"] as? Bool) ?? ((captive["WaitingOnUI"] as? NSNumber)?.boolValue ?? false)
                    let state = CaptiveNetworkState(stage: stage, waitingOnUI: waiting)
                    if state.indicatesCaptivePortal || combinedCaptiveState.stage == nil {
                        combinedCaptiveState = state
                    }
                }
            }
        }

        return NetworkSnapshot(
            primaryServiceID: primaryServiceID,
            primaryInterface: primaryInterface,
            primaryRouter: primaryRouter,
            activeServices: activeServices,
            wifiProfileID: wifiProfileID,
            wifiAutoJoinTimestamp: wifiAutoJoinTimestamp,
            captiveState: combinedCaptiveState
        )
    }

    private func isIPv6Disabled(on service: SCNetworkService) -> Bool {
        guard let ipv6Proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeIPv6) else {
            return true
        }
        return !SCNetworkProtocolGetEnabled(ipv6Proto)
    }

    private func readConfiguredDNSServers(from service: SCNetworkService) -> [String] {
        guard let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS),
              let config = SCNetworkProtocolGetConfiguration(proto) as? [String: Any],
              let servers = config[kSCPropNetDNSServerAddresses as String] as? [String] else {
            return []
        }
        return servers
    }

    private func readDHCPDNSServers(store: SCDynamicStore, serviceID: String) -> [String] {
        guard let dhcp = SCDynamicStoreCopyValue(store, "State:/Network/Service/\(serviceID)/DHCP" as CFString) as? [String: Any],
              let opt6 = dhcp["Option_6"] as? Data else {
            return []
        }
        var servers: [String] = []
        let bytes = [UInt8](opt6)
        var i = 0
        while i + 3 < bytes.count {
            servers.append("\(bytes[i]).\(bytes[i+1]).\(bytes[i+2]).\(bytes[i+3])")
            i += 4
        }
        return servers
    }

    private func setDNSServers(_ servers: [String]?, on service: SCNetworkService) -> Bool {
        var proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS)
        if proto == nil {
            guard SCNetworkServiceAddProtocolType(service, kSCNetworkProtocolTypeDNS) else {
                return false
            }
            proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeDNS)
        }
        guard let dnsProto = proto else { return false }

        var config = (SCNetworkProtocolGetConfiguration(dnsProto) as? [String: Any]) ?? [:]
        let key = kSCPropNetDNSServerAddresses as String
        let existing = config[key] as? [String]

        if let servers {
            if existing == servers { return false }
            config[key] = servers
        } else {
            if existing == nil { return false }
            config.removeValue(forKey: key)
        }

        if config.isEmpty {
            return SCNetworkProtocolSetConfiguration(dnsProto, nil)
        } else {
            return SCNetworkProtocolSetConfiguration(dnsProto, config as CFDictionary)
        }
    }

    private func lockPreferences(_ prefs: SCPreferences) -> Bool {
        if SCPreferencesLock(prefs, true) { return true }
        SCPreferencesSynchronize(prefs)
        return SCPreferencesLock(prefs, true)
    }

    private func runUtility(_ path: String, arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    // MARK: - Crash-Recovery Managed Services Persistence

    private static func loadServiceIDs(from path: String) -> Set<String> {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(ids)
    }

    private static func saveServiceIDs(_ ids: Set<String>, to path: String) {
        let dirURL = URL(fileURLWithPath: WiFiChillShieldConstants.supportDirectory, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Array(ids).sorted()) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }
}
