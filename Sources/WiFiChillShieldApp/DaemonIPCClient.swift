import Foundation
import Darwin
import WiFiChillShieldCore

/// Auto-reconnecting Unix Domain Socket client communicating with `wifichillshieldd`.
@MainActor
final class DaemonIPCClient: ObservableObject {
    @Published private(set) var status: DaemonStatus = DaemonStatus(state: .pausedLocalDNS, isEnabled: false)
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var helperInstalled: Bool = false
    @Published private(set) var builtInHelperStatus: BuiltInHelperStatus = .notRegistered
    @Published private(set) var hasLegacyExternalHelper: Bool = false

    private let socketPath: String
    private let ioQueue = DispatchQueue(label: "com.wifichillshield.app.ipc-client", qos: .utility)
    private var didAttemptAutoReload = false
    private var isPopoverVisible = false
    private var deferredStatus: DaemonStatus?

    // Accessed only on ioQueue
    nonisolated(unsafe) private var socketFD: Int32 = -1
    nonisolated(unsafe) private var readSource: DispatchSourceRead?
    nonisolated(unsafe) private var receiveBuffer = Data()
    nonisolated(unsafe) private var shouldRun = false
    nonisolated(unsafe) private var sentLaunchResume = false
    nonisolated(unsafe) private var reconnectAttempts = 0

    init(socketPath: String = WiFiChillShieldConstants.socketPath) {
        self.socketPath = socketPath
        let status = HelperInstaller.builtInStatus()
        let legacy = HelperInstaller.hasLegacyExternalHelper()
        self.builtInHelperStatus = status
        self.hasLegacyExternalHelper = legacy
        self.helperInstalled = status == .enabled || status == .requiresApproval || legacy
    }

    func start() {
        refreshHelperInstalledStatus()
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.shouldRun = true
            self.connectIfNeeded()
        }
    }

    func stop() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.shouldRun = false
            self.closeConnectionOnIOQueue()
        }
    }

    func refreshHelperInstalledStatus() {
        let status = HelperInstaller.builtInStatus()
        let legacy = HelperInstaller.hasLegacyExternalHelper()
        builtInHelperStatus = status
        hasLegacyExternalHelper = legacy
        helperInstalled = status == .enabled || status == .requiresApproval || legacy
    }

    func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        if visible {
            if let deferred = deferredStatus {
                deferredStatus = nil
                status = deferred
            }
            if isConnected {
                sendCommand(.getStatus)
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        sendCommand(.setEnabled(enabled))
    }

    func setDisableIPv6(_ disabled: Bool) {
        sendCommand(.setDisableIPv6(disabled))
    }

    func forceReprobe() {
        sendCommand(.forceReprobe)
    }

    func reloadDaemon() {
        sendCommand(.reloadDaemon)
    }

    /// Synchronously requests the daemon to restore local DHCP DNS before the menu bar app quits.
    func restoreAndPauseBeforeQuit(timeout: TimeInterval = 1.5) {
        let sem = DispatchSemaphore(value: 0)
        ioQueue.async { [weak self] in
            defer { sem.signal() }
            guard let self else { return }
            self.shouldRun = false
            if self.socketFD >= 0, let data = try? IPCFraming.encodeLine(DaemonCommand.restoreAndPauseForQuit) {
                _ = self.writeAllOnIOQueue(fd: self.socketFD, data: data)
                // Brief flush wait so daemon processes the command before socket closes
                usleep(120_000)
            }
            self.closeConnectionOnIOQueue()
        }
        _ = sem.wait(timeout: .now() + timeout)
    }

    func reconnectNow() {
        refreshHelperInstalledStatus()
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.reconnectAttempts = 0
            self.closeConnectionOnIOQueue()
            self.connectIfNeeded()
        }
    }

    // MARK: - Private IO Queue Methods

    private nonisolated func sendCommand(_ command: DaemonCommand) {
        guard let encoded = try? IPCFraming.encodeLine(command) else { return }
        ioQueue.async { [weak self] in
            guard let self else { return }
            if self.socketFD < 0 {
                self.connectIfNeeded()
            }
            guard self.socketFD >= 0 else { return }
            if !self.writeAllOnIOQueue(fd: self.socketFD, data: encoded) {
                self.handleDisconnectOnIOQueue()
            }
        }
    }

    private nonisolated func connectIfNeeded() {
        guard shouldRun, socketFD < 0 else { return }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            scheduleReconnectOnIOQueue()
            return
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            pathBytes.withUnsafeBytes { src in
                raw.copyMemory(from: src)
            }
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard connectRes == 0 else {
            Darwin.close(fd)
            let shouldRefreshHelper = (reconnectAttempts == 0 || reconnectAttempts % 3 == 0)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isConnected {
                    self.isConnected = false
                }
                if shouldRefreshHelper {
                    self.refreshHelperInstalledStatus()
                }
            }
            scheduleReconnectOnIOQueue()
            return
        }

        reconnectAttempts = 0

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        self.socketFD = fd
        self.receiveBuffer.removeAll(keepingCapacity: true)

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.readIncomingOnIOQueue()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.readSource = source
        source.resume()

        Task { @MainActor [weak self] in
            self?.isConnected = true
            self?.refreshHelperInstalledStatus()
        }

        // On initial app launch, notify daemon to resume if user had not explicitly paused
        if !sentLaunchResume {
            sentLaunchResume = true
            if let data = try? IPCFraming.encodeLine(DaemonCommand.resumeFromAppLaunch) {
                _ = writeAllOnIOQueue(fd: fd, data: data)
            }
        } else if let data = try? IPCFraming.encodeLine(DaemonCommand.getStatus) {
            _ = writeAllOnIOQueue(fd: fd, data: data)
        }
    }

    private nonisolated func readIncomingOnIOQueue() {
        guard socketFD >= 0 else { return }
        var temp = [UInt8](repeating: 0, count: 4096)

        while true {
            let n = Darwin.read(socketFD, &temp, temp.count)
            if n > 0 {
                receiveBuffer.append(contentsOf: temp[0..<n])
                processLinesOnIOQueue()
            } else if n == 0 {
                handleDisconnectOnIOQueue()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                handleDisconnectOnIOQueue()
                return
            }
        }
    }

    private nonisolated func processLinesOnIOQueue() {
        while let newlineIdx = receiveBuffer.firstIndex(of: 0x0A) {
            let line = receiveBuffer.subdata(in: receiveBuffer.startIndex..<newlineIdx)
            receiveBuffer.removeSubrange(receiveBuffer.startIndex...newlineIdx)
            guard !line.isEmpty else { continue }

            if let message = try? IPCFraming.decodeLine(DaemonMessage.self, from: line) {
                switch message {
                case .status(let newStatus):
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        let wasConnected = self.isConnected
                        self.isConnected = true
                        if self.isPopoverVisible || !wasConnected || Self.hasStructuralChange(from: self.status, to: newStatus) {
                            self.deferredStatus = nil
                            self.status = newStatus
                        } else {
                            // Popover is closed and only query count / latency ticked: avoid waking SwiftUI
                            self.deferredStatus = newStatus
                        }
                        if !wasConnected {
                            self.refreshHelperInstalledStatus()
                        }
                        // If using the built-in SMAppService daemon and the app was upgraded,
                        // ask the daemon to exit cleanly so launchd KeepAlive automatically respawns
                        // the new binary from inside the updated .app bundle with zero password prompts.
                        if !self.didAttemptAutoReload,
                           !self.hasLegacyExternalHelper,
                           self.builtInHelperStatus == .enabled,
                           newStatus.daemonVersion != WiFiChillShieldConstants.daemonVersion {
                            self.didAttemptAutoReload = true
                            self.reloadDaemon()
                        }
                    }
                case .ack:
                    break
                }
            }
        }
    }

    private nonisolated func handleDisconnectOnIOQueue() {
        closeConnectionOnIOQueue()
        Task { @MainActor [weak self] in
            self?.isConnected = false
            self?.refreshHelperInstalledStatus()
        }
        scheduleReconnectOnIOQueue()
    }

    private nonisolated func closeConnectionOnIOQueue() {
        readSource?.cancel()
        readSource = nil
        socketFD = -1
        receiveBuffer.removeAll(keepingCapacity: false)
    }

    private nonisolated func scheduleReconnectOnIOQueue() {
        guard shouldRun else { return }
        let delays: [TimeInterval] = [2.0, 4.0, 8.0, 15.0]
        let delay = delays[min(reconnectAttempts, delays.count - 1)]
        reconnectAttempts = min(reconnectAttempts + 1, delays.count)
        ioQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.connectIfNeeded()
        }
    }

    private static func hasStructuralChange(from old: DaemonStatus, to new: DaemonStatus) -> Bool {
        old.state != new.state ||
        old.isEnabled != new.isEnabled ||
        old.disableIPv6 != new.disableIPv6 ||
        old.primaryInterface != new.primaryInterface ||
        old.activeServices != new.activeServices ||
        old.captivePortalURL != new.captivePortalURL ||
        old.lastError != new.lastError ||
        old.daemonVersion != new.daemonVersion
    }

    private nonisolated func writeAllOnIOQueue(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    usleep(1000)
                } else {
                    return false
                }
            }
            return true
        }
    }
}
