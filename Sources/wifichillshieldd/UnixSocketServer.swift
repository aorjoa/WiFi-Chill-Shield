import Foundation
import Darwin
import SystemConfiguration
import WiFiChillShieldCore

/// Authenticated local Unix Domain Socket server for IPC between `WiFi Chill Shield.app` and `wifichillshieldd`.
final class UnixSocketServer: @unchecked Sendable {
    private let socketPath: String
    private let queue = DispatchQueue(label: "com.wifichillshield.unix-socket-server", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    private final class ClientConnection {
        let fd: Int32
        let readSource: DispatchSourceRead
        var buffer = Data()

        init(fd: Int32, readSource: DispatchSourceRead) {
            self.fd = fd
            self.readSource = readSource
        }
    }

    private var clients: [Int32: ClientConnection] = [:]
    private var onCommand: (@Sendable (DaemonCommand, @escaping @Sendable (DaemonMessage) -> Void) -> Void)?
    private var onClientConnected: (@Sendable (@escaping @Sendable (DaemonMessage) -> Void) -> Void)?

    init(socketPath: String = WiFiChillShieldConstants.socketPath) {
        self.socketPath = socketPath
    }

    deinit {
        stop()
    }

    var connectedClientCount: Int {
        queue.sync { clients.count }
    }

    func start(
        onClientConnected: @escaping @Sendable (@escaping @Sendable (DaemonMessage) -> Void) -> Void,
        onCommand: @escaping @Sendable (DaemonCommand, @escaping @Sendable (DaemonMessage) -> Void) -> Void
    ) throws {
        try queue.sync {
            self.onClientConnected = onClientConnected
            self.onCommand = onCommand

            unlink(socketPath)

            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }

            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
            }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = socketPath.utf8CString
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            guard pathBytes.count <= maxLen else {
                Darwin.close(fd)
                throw POSIXError(.ENAMETOOLONG)
            }

            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                pathBytes.withUnsafeBytes { src in
                    raw.copyMemory(from: src)
                }
            }

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindRes == 0 else {
                let err = errno
                Darwin.close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EADDRINUSE)
            }

            // Allow root and staff group (logged-in macOS users) to connect; peer UID is verified on accept.
            if let staff = getgrnam("staff") {
                _ = chown(socketPath, 0, staff.pointee.gr_gid)
            }
            _ = chmod(socketPath, 0o660)

            guard Darwin.listen(fd, 16) == 0 else {
                let err = errno
                Darwin.close(fd)
                unlink(socketPath)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                self?.acceptPendingClients()
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }

            self.listenFD = fd
            self.acceptSource = source
            source.resume()
            DaemonLog.info("IPC Unix socket listening at \(socketPath)")
        }
    }

    func stop() {
        queue.sync {
            for (_, client) in clients {
                client.readSource.cancel()
            }
            clients.removeAll()
            acceptSource?.cancel()
            acceptSource = nil
            listenFD = -1
            unlink(socketPath)
        }
    }

    func broadcast(_ message: DaemonMessage) {
        guard let encoded = try? IPCFraming.encodeLine(message) else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let fds = Array(self.clients.keys)
            for fd in fds {
                if !self.writeAll(fd: fd, data: encoded) {
                    self.disconnectClient(fd: fd)
                }
            }
        }
    }

    // MARK: - Private

    private func acceptPendingClients() {
        while true {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.accept(listenFD, saPtr, &len)
                }
            }
            if clientFD < 0 { break }

            guard isAuthorizedPeer(fd: clientFD) else {
                DaemonLog.error("Rejected unauthorized IPC client connection")
                Darwin.close(clientFD)
                continue
            }

            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            let readSource = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            let connection = ClientConnection(fd: clientFD, readSource: readSource)
            clients[clientFD] = connection

            readSource.setEventHandler { [weak self] in
                self?.readFromClient(fd: clientFD)
            }
            readSource.setCancelHandler {
                Darwin.close(clientFD)
            }
            readSource.resume()

            let sendReply: @Sendable (DaemonMessage) -> Void = { [weak self] message in
                self?.send(message, to: clientFD)
            }
            onClientConnected?(sendReply)
        }
    }

    private func isAuthorizedPeer(fd: Int32) -> Bool {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else {
            return false
        }
        if euid == 0 { return true }

        var consoleUID: uid_t = 0
        var consoleGID: gid_t = 0
        if let _ = SCDynamicStoreCopyConsoleUser(nil, &consoleUID, &consoleGID) {
            return euid == consoleUID
        }
        // Fallback when no GUI console user is reported (e.g. headless test): allow non-system user UIDs >= 500
        return euid >= 500
    }

    private func readFromClient(fd: Int32) {
        guard let client = clients[fd] else { return }
        var temp = [UInt8](repeating: 0, count: 4096)

        while true {
            let n = Darwin.read(fd, &temp, temp.count)
            if n > 0 {
                client.buffer.append(contentsOf: temp[0..<n])
                if client.buffer.count > 65536 {
                    disconnectClient(fd: fd)
                    return
                }
                processLines(for: client)
            } else if n == 0 {
                disconnectClient(fd: fd)
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                disconnectClient(fd: fd)
                return
            }
        }
    }

    private func processLines(for client: ClientConnection) {
        while let newlineIdx = client.buffer.firstIndex(of: 0x0A) {
            let lineData = client.buffer.subdata(in: client.buffer.startIndex..<newlineIdx)
            client.buffer.removeSubrange(client.buffer.startIndex...newlineIdx)
            guard !lineData.isEmpty else { continue }

            do {
                let command = try IPCFraming.decodeLine(DaemonCommand.self, from: lineData)
                let fd = client.fd
                let reply: @Sendable (DaemonMessage) -> Void = { [weak self] message in
                    self?.send(message, to: fd)
                }
                onCommand?(command, reply)
            } catch {
                send(.ack(ok: false, message: "Invalid command JSON"), to: client.fd)
            }
        }
    }

    private func send(_ message: DaemonMessage, to fd: Int32) {
        guard let encoded = try? IPCFraming.encodeLine(message) else { return }
        queue.async { [weak self] in
            guard let self, self.clients[fd] != nil else { return }
            if !self.writeAll(fd: fd, data: encoded) {
                self.disconnectClient(fd: fd)
            }
        }
    }

    private func disconnectClient(fd: Int32) {
        guard let client = clients.removeValue(forKey: fd) else { return }
        client.readSource.cancel()
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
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
