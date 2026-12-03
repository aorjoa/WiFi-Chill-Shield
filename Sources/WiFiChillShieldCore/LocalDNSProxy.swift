import Foundation
import Darwin

public enum LocalDNSProxyError: Error, LocalizedError, Sendable {
    case socketCreationFailed(Int32)
    case bindFailed(port: UInt16, errno: Int32)
    case listenFailed(Int32)
    case portInUse(UInt16)

    public var errorDescription: String? {
        switch self {
        case .socketCreationFailed(let code):
            return "Failed to create socket (errno \(code))"
        case .bindFailed(let port, let code):
            return "Failed to bind 127.0.0.1:\(port) (errno \(code))"
        case .listenFailed(let code):
            return "Failed to listen on TCP socket (errno \(code))"
        case .portInUse(let port):
            return "Port \(port) on 127.0.0.1 is already in use by another process"
        }
    }
}

public struct ProxyStats: Sendable, Equatable {
    public let queriesForwarded: UInt64
    public let lastLatencyMs: Double?
    public let lastEndpoint: String?
}

/// Lightweight native Swift UDP + TCP DNS server bound to 127.0.0.1:<port> that forwards
/// wire-format DNS queries to a `DoHTransport` (Cloudflare 1.1.1.1 DoH).
public final class LocalDNSProxy: @unchecked Sendable {
    private let transport: any DoHTransport
    private let requestedPort: UInt16
    private let ioQueue = DispatchQueue(label: "com.wifichillshield.local-dns-proxy.io", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = NSLock()

    private var udpFD: Int32 = -1
    private var tcpFD: Int32 = -1
    private var udpSource: DispatchSourceRead?
    private var tcpSource: DispatchSourceRead?
    private var boundPortValue: UInt16 = 0
    private var isRunningValue: Bool = false

    private var queriesForwarded: UInt64 = 0
    private var lastLatencyMs: Double?
    private var lastEndpoint: String?

    public init(port: UInt16 = 53, transport: any DoHTransport) {
        self.requestedPort = port
        self.transport = transport
    }

    deinit {
        stop()
    }

    public var boundPort: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return boundPortValue
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isRunningValue
    }

    public var stats: ProxyStats {
        stateLock.lock()
        defer { stateLock.unlock() }
        return ProxyStats(
            queriesForwarded: queriesForwarded,
            lastLatencyMs: lastLatencyMs,
            lastEndpoint: lastEndpoint
        )
    }

    public func start() throws {
        stateLock.lock()
        if isRunningValue {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        // Bind TCP first so when requestedPort == 0 we obtain an ephemeral port and bind UDP to the same port.
        let newTCPFD = try createAndBindSocket(type: SOCK_STREAM, port: requestedPort)
        guard Darwin.listen(newTCPFD, 128) == 0 else {
            let err = errno
            Darwin.close(newTCPFD)
            throw LocalDNSProxyError.listenFailed(err)
        }

        let actualPort = Self.socketPort(fd: newTCPFD) ?? requestedPort
        let newUDPFD: Int32
        do {
            newUDPFD = try createAndBindSocket(type: SOCK_DGRAM, port: actualPort)
        } catch {
            Darwin.close(newTCPFD)
            throw error
        }

        let newUDPSource = DispatchSource.makeReadSource(fileDescriptor: newUDPFD, queue: ioQueue)
        newUDPSource.setEventHandler { [weak self] in
            self?.handleUDPReadable(fd: newUDPFD)
        }
        newUDPSource.setCancelHandler {
            Darwin.close(newUDPFD)
        }

        let newTCPSource = DispatchSource.makeReadSource(fileDescriptor: newTCPFD, queue: ioQueue)
        newTCPSource.setEventHandler { [weak self] in
            self?.handleTCPAccept(listenFD: newTCPFD)
        }
        newTCPSource.setCancelHandler {
            Darwin.close(newTCPFD)
        }

        stateLock.lock()
        self.udpFD = newUDPFD
        self.tcpFD = newTCPFD
        self.udpSource = newUDPSource
        self.tcpSource = newTCPSource
        self.boundPortValue = actualPort
        self.isRunningValue = true
        stateLock.unlock()

        newUDPSource.resume()
        newTCPSource.resume()
    }

    public func stop() {
        stateLock.lock()
        let uSource = udpSource
        let tSource = tcpSource
        udpSource = nil
        tcpSource = nil
        udpFD = -1
        tcpFD = -1
        boundPortValue = 0
        isRunningValue = false
        stateLock.unlock()

        uSource?.cancel()
        tSource?.cancel()
    }

    private func createAndBindSocket(type: Int32, port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, type, 0)
        guard fd >= 0 else {
            throw LocalDNSProxyError.socketCreationFailed(errno)
        }

        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if bindResult != 0 {
            let err = errno
            Darwin.close(fd)
            if err == EADDRINUSE {
                throw LocalDNSProxyError.portInUse(port)
            }
            throw LocalDNSProxyError.bindFailed(port: port, errno: err)
        }

        return fd
    }

    private static func socketPort(fd: Int32) -> UInt16? {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let res = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                getsockname(fd, saPtr, &len)
            }
        }
        guard res == 0 else { return nil }
        return UInt16(bigEndian: addr.sin_port)
    }

    private func handleUDPReadable(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: DNSWireProtocol.maxUDPPacketSize)
        while true {
            var clientAddr = sockaddr_storage()
            var clientAddrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)

            let received = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, saPtr, &clientAddrLen)
                }
            }

            if received <= 0 {
                break
            }

            let queryData = Data(buffer[0..<received])
            let capturedAddr = clientAddr
            let capturedLen = clientAddrLen

            Task { [weak self] in
                guard let self else { return }
                let reply = await self.resolveQuery(queryData)
                guard let reply else { return }
                self.sendUDPReply(fd: fd, data: reply, to: capturedAddr, addrLen: capturedLen)
            }
        }
    }

    private func sendUDPReply(fd: Int32, data: Data, to address: sockaddr_storage, addrLen: socklen_t) {
        stateLock.lock()
        let active = isRunningValue && udpFD == fd
        stateLock.unlock()
        guard active else { return }

        var mutableAddr = address
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            withUnsafePointer(to: &mutableAddr) { addrPtr in
                addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    _ = sendto(fd, base, data.count, 0, saPtr, addrLen)
                }
            }
        }
    }

    private func handleTCPAccept(listenFD: Int32) {
        while true {
            var clientAddr = sockaddr_storage()
            var clientAddrLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.accept(listenFD, saPtr, &clientAddrLen)
                }
            }

            if clientFD < 0 {
                break
            }

            // Configure short blocking timeouts for the accepted TCP client socket
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            ioQueue.async { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.serveTCPClient(clientFD: clientFD)
            }
        }
    }

    private func serveTCPClient(clientFD: Int32) {
        Task { [weak self] in
            defer { Darwin.close(clientFD) }
            guard let self else { return }

            // Handle up to 16 sequential RFC 1035 TCP DNS messages on one connection
            for _ in 0..<16 {
                guard let lenBytes = Self.readExact(fd: clientFD, count: 2) else { break }
                let msgLen = (Int(lenBytes[0]) << 8) | Int(lenBytes[1])
                guard msgLen >= DNSWireProtocol.headerLength, msgLen <= 65535 else { break }
                guard let query = Self.readExact(fd: clientFD, count: msgLen) else { break }

                guard let reply = await self.resolveQuery(query), reply.count <= 65535 else { break }
                var framed = Data(capacity: 2 + reply.count)
                framed.append(UInt8((reply.count >> 8) & 0xFF))
                framed.append(UInt8(reply.count & 0xFF))
                framed.append(reply)

                if !Self.writeAll(fd: clientFD, data: framed) {
                    break
                }
            }
        }
    }

    private func resolveQuery(_ query: Data) async -> Data? {
        do {
            let result = try await transport.forward(query: query)
            stateLock.withLock {
                queriesForwarded += 1
                lastLatencyMs = result.latencyMs
                lastEndpoint = result.endpoint
            }
            return result.response
        } catch {
            return DNSWireProtocol.makeServFailResponse(for: query)
        }
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var totalRead = 0
        let ok = data.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while totalRead < count {
                let n = Darwin.read(fd, base.advanced(by: totalRead), count - totalRead)
                if n <= 0 { return false }
                totalRead += n
            }
            return true
        }
        return ok ? data : nil
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var totalWritten = 0
            while totalWritten < data.count {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), data.count - totalWritten)
                if n <= 0 { return false }
                totalWritten += n
            }
            return true
        }
    }
}
