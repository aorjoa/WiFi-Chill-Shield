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
    public let lastSuccessDate: Date?

    public init(
        queriesForwarded: UInt64,
        lastLatencyMs: Double?,
        lastEndpoint: String?,
        lastSuccessDate: Date? = nil
    ) {
        self.queriesForwarded = queriesForwarded
        self.lastLatencyMs = lastLatencyMs
        self.lastEndpoint = lastEndpoint
        self.lastSuccessDate = lastSuccessDate
    }
}

/// Lightweight native Swift UDP + TCP DNS server bound to 127.0.0.1:<port> that forwards
/// wire-format DNS queries to a `DoHTransport` (Cloudflare 1.1.1.1 DoH) with bounded TTL caching,
/// in-flight query coalescing, and concurrency limits.
public final class LocalDNSProxy: @unchecked Sendable {
    private struct CacheEntry {
        let response: Data
        let expiresAt: UInt64 // DispatchTime uptimeNanoseconds
        let endpoint: String
    }

    private let transport: any DoHTransport
    private let requestedPort: UInt16
    private let ioQueue = DispatchQueue(label: "com.wifichillshield.local-dns-proxy.io", qos: .utility)
    private let tcpIOQueue = DispatchQueue(label: "com.wifichillshield.local-dns-proxy.tcp", qos: .utility, attributes: .concurrent)
    private let stateLock = NSLock()

    private let maxCacheEntries = 512
    private let maxInFlightQueries = 64
    private let maxConcurrentTCPClients = 16

    private var udpFD: Int32 = -1
    private var tcpFD: Int32 = -1
    private var udpSource: DispatchSourceRead?
    private var tcpSource: DispatchSourceRead?
    private var boundPortValue: UInt16 = 0
    private var isRunningValue: Bool = false

    private var queriesForwarded: UInt64 = 0
    private var lastLatencyMs: Double?
    private var lastEndpoint: String?
    private var lastSuccessDate: Date?

    private var cache: [DNSWireProtocol.QuestionKey: CacheEntry] = [:]
    private var inFlight: [DNSWireProtocol.QuestionKey: Task<(Data, String, Double)?, Never>] = [:]
    private var activeQueryCount: Int = 0
    private var activeTCPClientCount: Int = 0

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
            lastEndpoint: lastEndpoint,
            lastSuccessDate: lastSuccessDate
        )
    }

    /// Clears the in-memory DNS response cache (called on network switch or DoH reset).
    public func clearCache() {
        stateLock.withLock {
            cache.removeAll(keepingCapacity: false)
        }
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
        cache.removeAll(keepingCapacity: false)
        let pendingTasks = Array(inFlight.values)
        inFlight.removeAll(keepingCapacity: false)
        stateLock.unlock()

        for task in pendingTasks {
            task.cancel()
        }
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

            // Fast path: serve unexpired cache hit inline on ioQueue without even spawning a Task!
            if let cachedReply = lookupCachedResponse(for: queryData) {
                sendUDPReply(fd: fd, data: cachedReply, to: capturedAddr, addrLen: capturedLen)
                continue
            }

            let admitted = stateLock.withLock { () -> Bool in
                if activeQueryCount >= maxInFlightQueries {
                    return false
                }
                activeQueryCount += 1
                return true
            }
            guard admitted else {
                if let servFail = DNSWireProtocol.makeServFailResponse(for: queryData) {
                    sendUDPReply(fd: fd, data: servFail, to: capturedAddr, addrLen: capturedLen)
                }
                continue
            }

            Task { [weak self] in
                guard let self else { return }
                defer {
                    self.stateLock.withLock {
                        self.activeQueryCount = max(0, self.activeQueryCount - 1)
                    }
                }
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

            let admittedTCP = stateLock.withLock { () -> Bool in
                if activeTCPClientCount >= maxConcurrentTCPClients {
                    return false
                }
                activeTCPClientCount += 1
                return true
            }
            guard admittedTCP else {
                Darwin.close(clientFD)
                continue
            }

            // Configure short blocking timeouts for the accepted TCP client socket
            let flags = fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
            }
            var timeout = timeval(tv_sec: 2, tv_usec: 500_000)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSigPipe: Int32 = 1
            _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            serveTCPClient(clientFD: clientFD)
        }
    }

    private func serveTCPClient(clientFD: Int32) {
        Task { [weak self] in
            defer {
                Darwin.close(clientFD)
                self?.stateLock.withLock {
                    if let s = self {
                        s.activeTCPClientCount = max(0, s.activeTCPClientCount - 1)
                    }
                }
            }
            guard let self else { return }

            // Handle up to 16 sequential RFC 1035 TCP DNS messages on one connection.
            // Blocking read/write runs on `tcpIOQueue` so Swift Concurrency's cooperative thread pool is never blocked.
            for _ in 0..<16 {
                guard let lenBytes = await self.readExactAsync(fd: clientFD, count: 2) else { break }
                let msgLen = (Int(lenBytes[0]) << 8) | Int(lenBytes[1])
                guard msgLen >= DNSWireProtocol.headerLength, msgLen <= 65535 else { break }
                guard let query = await self.readExactAsync(fd: clientFD, count: msgLen) else { break }

                guard let reply = await self.resolveQuery(query), reply.count <= 65535 else { break }
                var framed = Data(capacity: 2 + reply.count)
                framed.append(UInt8((reply.count >> 8) & 0xFF))
                framed.append(UInt8(reply.count & 0xFF))
                framed.append(reply)

                if !(await self.writeAllAsync(fd: clientFD, data: framed)) {
                    break
                }
            }
        }
    }

    private func readExactAsync(fd: Int32, count: Int) async -> Data? {
        await withCheckedContinuation { continuation in
            tcpIOQueue.async {
                continuation.resume(returning: Self.readExact(fd: fd, count: count))
            }
        }
    }

    private func writeAllAsync(fd: Int32, data: Data) async -> Bool {
        await withCheckedContinuation { continuation in
            tcpIOQueue.async {
                continuation.resume(returning: Self.writeAll(fd: fd, data: data))
            }
        }
    }

    private func lookupCachedResponse(for query: Data) -> Data? {
        guard let header = DNSWireProtocol.parseHeader(query),
              let key = DNSWireProtocol.extractQuestionKey(from: query) else {
            return nil
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let hit: CacheEntry? = stateLock.withLock {
            guard let entry = cache[key] else { return nil }
            if entry.expiresAt > now {
                queriesForwarded += 1
                lastEndpoint = entry.endpoint
                return entry
            }
            cache.removeValue(forKey: key)
            return nil
        }
        guard let hit else { return nil }
        return DNSWireProtocol.settingTransactionID(header.transactionID, in: hit.response)
    }

    private func resolveQuery(_ query: Data) async -> Data? {
        if let cached = lookupCachedResponse(for: query) {
            return cached
        }

        guard let header = DNSWireProtocol.parseHeader(query) else {
            return nil
        }

        if let key = DNSWireProtocol.extractQuestionKey(from: query) {
            let (task, isLeader): (Task<(Data, String, Double)?, Never>, Bool) = stateLock.withLock {
                if let existing = inFlight[key] {
                    return (existing, false)
                }
                let created = Task<(Data, String, Double)?, Never> { [weak self] in
                    guard let self else { return nil }
                    do {
                        let result = try await self.transport.forward(query: query)
                        self.storeInCacheIfEligible(key: key, response: result.response, endpoint: result.endpoint)
                        return (result.response, result.endpoint, result.latencyMs)
                    } catch {
                        return nil
                    }
                }
                inFlight[key] = created
                return (created, true)
            }

            let outcome = await task.value
            if isLeader {
                stateLock.withLock {
                    _ = inFlight.removeValue(forKey: key)
                }
            }

            if let (response, endpoint, latencyMs) = outcome {
                stateLock.withLock {
                    queriesForwarded += 1
                    lastLatencyMs = latencyMs
                    lastEndpoint = endpoint
                    lastSuccessDate = Date()
                }
                return DNSWireProtocol.settingTransactionID(header.transactionID, in: response)
            }
            return DNSWireProtocol.makeServFailResponse(for: query)
        }

        // Fallback for non-standard/multi-question queries (uncached)
        do {
            let result = try await transport.forward(query: query)
            stateLock.withLock {
                queriesForwarded += 1
                lastLatencyMs = result.latencyMs
                lastEndpoint = result.endpoint
                lastSuccessDate = Date()
            }
            return result.response
        } catch {
            return DNSWireProtocol.makeServFailResponse(for: query)
        }
    }

    private func storeInCacheIfEligible(key: DNSWireProtocol.QuestionKey, response: Data, endpoint: String) {
        guard let ttlSeconds = DNSWireProtocol.extractCacheTTL(from: response) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let expiresAt = now &+ UInt64(ttlSeconds * 1_000_000_000)

        stateLock.withLock {
            if cache.count >= maxCacheEntries {
                // First evict expired entries; if still full, drop the earliest-expiring quarter
                cache = cache.filter { $0.value.expiresAt > now }
                if cache.count >= maxCacheEntries {
                    let dropCount = max(1, maxCacheEntries / 4)
                    let oldestKeys = cache.sorted { $0.value.expiresAt < $1.value.expiresAt }
                        .prefix(dropCount)
                        .map(\.key)
                    for k in oldestKeys {
                        cache.removeValue(forKey: k)
                    }
                }
            }
            cache[key] = CacheEntry(response: response, expiresAt: expiresAt, endpoint: endpoint)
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
