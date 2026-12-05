import Foundation
import Network

/// Tracks known `NWInterface` instances by BSD name (e.g. `"en0"`) so we retain the exact
/// `NWInterface` handle even while macOS marks the global unscoped path `.unsatisfied`
/// during captive portal isolation.
public final class ScopedInterfaceRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.wifichillshield.interface-registry")
    private var interfacesByName: [String: NWInterface] = [:]
    private var globalMonitor: NWPathMonitor?
    private var wifiMonitor: NWPathMonitor?

    public init() {}

    deinit {
        stop()
    }

    public func start() {
        lock.withLock {
            guard globalMonitor == nil else { return }

            let gMon = NWPathMonitor()
            gMon.pathUpdateHandler = { [weak self] path in
                self?.record(interfaces: path.availableInterfaces)
            }
            gMon.start(queue: queue)
            self.globalMonitor = gMon

            let wMon = NWPathMonitor(requiredInterfaceType: .wifi)
            wMon.pathUpdateHandler = { [weak self] path in
                self?.record(interfaces: path.availableInterfaces)
            }
            wMon.start(queue: queue)
            self.wifiMonitor = wMon
        }
    }

    public func stop() {
        lock.withLock {
            globalMonitor?.cancel()
            globalMonitor = nil
            wifiMonitor?.cancel()
            wifiMonitor = nil
        }
    }

    public func interface(named bsdName: String?) -> NWInterface? {
        guard let bsdName, !bsdName.isEmpty else { return nil }
        return lock.withLock { interfacesByName[bsdName] }
    }

    public func anyWiFiInterface() -> NWInterface? {
        lock.withLock {
            interfacesByName.values.first { $0.type == .wifi }
        }
    }

    private func record(interfaces: [NWInterface]) {
        guard !interfaces.isEmpty else { return }
        lock.withLock {
            for iface in interfaces {
                interfacesByName[iface.name] = iface
            }
        }
    }
}

public enum ScopedHTTPProxyError: Error, LocalizedError, Sendable {
    case failedToStart(String)
    case listenerTimedOut

    public var errorDescription: String? {
        switch self {
        case .failedToStart(let reason):
            return "Scoped HTTP proxy failed to start: \(reason)"
        case .listenerTimedOut:
            return "Scoped HTTP proxy listener timed out"
        }
    }
}

/// Ephemeral local HTTP / HTTPS-CONNECT proxy on `127.0.0.1:<randomPort>` that forwards
/// upstream connections through `NWConnection` explicitly scoped to a target `NWInterface`
/// (e.g. `en0`). This matches macOS `captiveagent`'s scoped networking so `WKWebView` can
/// reach captive portals (like `.@ AIS Super Wifi`) even while macOS blocks unscoped paths
/// with `NSURLErrorNotConnectedToInternet (-1009)`.
public final class ScopedHTTPProxy: @unchecked Sendable {
    private let targetInterface: NWInterface?
    private let fallbackInterfaceType: NWInterface.InterfaceType?
    private let queue = DispatchQueue(label: "com.wifichillshield.scoped-http-proxy", qos: .userInitiated)
    private let lock = NSLock()

    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: ProxySession] = [:]
    private var boundPortValue: UInt16 = 0

    public var boundPort: UInt16 {
        lock.withLock { boundPortValue }
    }

    public init(
        targetInterface: NWInterface? = nil,
        fallbackInterfaceType: NWInterface.InterfaceType? = nil
    ) {
        self.targetInterface = targetInterface
        self.fallbackInterfaceType = fallbackInterfaceType
    }

    deinit {
        stop()
    }

    public func start() async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let newListener = try NWListener(using: params)

        return try await withCheckedThrowingContinuation { continuation in
            let resumedLock = NSLock()
            nonisolated(unsafe) var resumed = false

            let finish: @Sendable (Result<UInt16, Error>) -> Void = { result in
                let shouldResume = resumedLock.withLock { () -> Bool in
                    if resumed { return false }
                    resumed = true
                    return true
                }
                guard shouldResume else { return }
                continuation.resume(with: result)
            }

            newListener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let port = newListener.port?.rawValue ?? 0
                    guard port > 0 else {
                        finish(.failure(ScopedHTTPProxyError.failedToStart("Invalid port 0")))
                        return
                    }
                    self?.lock.withLock {
                        self?.listener = newListener
                        self?.boundPortValue = port
                    }
                    finish(.success(port))

                case .failed(let error):
                    newListener.cancel()
                    finish(.failure(ScopedHTTPProxyError.failedToStart(error.localizedDescription)))

                case .cancelled:
                    finish(.failure(ScopedHTTPProxyError.failedToStart("Listener cancelled")))

                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] clientConn in
                self?.handleNewClient(clientConn)
            }

            newListener.start(queue: queue)

            queue.asyncAfter(deadline: .now() + 3.0) {
                finish(.failure(ScopedHTTPProxyError.listenerTimedOut))
            }
        }
    }

    public func stop() {
        let (listenerToCancel, sessionsToClose) = lock.withLock { () -> (NWListener?, [ProxySession]) in
            let l = listener
            let s = Array(activeConnections.values)
            listener = nil
            boundPortValue = 0
            activeConnections.removeAll()
            return (l, s)
        }
        listenerToCancel?.cancel()
        for session in sessionsToClose {
            session.close()
        }
    }

    // MARK: - Connection Handling

    private func handleNewClient(_ clientConn: NWConnection) {
        let session = ProxySession(
            client: clientConn,
            upstreamParameters: makeUpstreamParameters(),
            queue: queue
        ) { [weak self] finishedSession in
            self?.lock.withLock {
                _ = self?.activeConnections.removeValue(forKey: ObjectIdentifier(finishedSession))
            }
        }
        lock.withLock {
            activeConnections[ObjectIdentifier(session)] = session
        }
        session.start()
    }

    private func makeUpstreamParameters() -> NWParameters {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let targetInterface {
            params.requiredInterface = targetInterface
        } else if let fallbackInterfaceType {
            params.requiredInterfaceType = fallbackInterfaceType
        }
        return params
    }

    // MARK: - HTTP Request Parser (Exposed Internally for Unit Testing)

    enum ParsedProxyRequest: Equatable {
        case connect(host: String, port: UInt16, trailingData: Data)
        case httpForward(host: String, port: UInt16, rewrittenRequest: Data)
    }

    static func parseProxyHeader(_ raw: Data) -> ParsedProxyRequest? {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let sepRange = raw.range(of: separator) else { return nil }

        let headerData = raw.subdata(in: raw.startIndex..<sepRange.lowerBound)
        let trailingData = raw.subdata(in: sepRange.upperBound..<raw.endIndex)
        guard let headerString = String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1) else {
            return nil
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return nil }

        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let version = String(parts[2])

        if method == "CONNECT" {
            let (host, port) = splitHostPort(target, defaultPort: 443)
            guard !host.isEmpty else { return nil }
            return .connect(host: host, port: port, trailingData: trailingData)
        }

        // Plain HTTP proxy request: e.g. `GET http://captive.apple.com/hotspot-detect.html HTTP/1.1`
        var targetHost = ""
        var targetPort: UInt16 = 80
        var originPath = target

        if let url = URL(string: target), let host = url.host, !host.isEmpty {
            targetHost = host
            targetPort = UInt16(url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80))
            let path = url.path.isEmpty ? "/" : url.path
            if let query = url.query {
                originPath = "\(path)?\(query)"
            } else {
                originPath = path
            }
        } else {
            // Fallback: extract Host header if request target was already origin-form
            for line in lines.dropFirst() {
                if line.lowercased().hasPrefix("host:") {
                    let hostVal = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    let split = splitHostPort(hostVal, defaultPort: 80)
                    targetHost = split.0
                    targetPort = split.1
                    break
                }
            }
        }

        guard !targetHost.isEmpty else { return nil }

        var rewrittenLines: [String] = ["\(method) \(originPath) \(version)"]
        var hasConnectionHeader = false
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("proxy-connection:") || lower.hasPrefix("proxy-authorization:") {
                continue
            }
            if lower.hasPrefix("connection:") {
                hasConnectionHeader = true
                rewrittenLines.append("Connection: close")
                continue
            }
            rewrittenLines.append(line)
        }
        if !hasConnectionHeader {
            rewrittenLines.append("Connection: close")
        }

        var rewritten = Data((rewrittenLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if !trailingData.isEmpty {
            rewritten.append(trailingData)
        }
        return .httpForward(host: targetHost, port: targetPort, rewrittenRequest: rewritten)
    }

    private static func splitHostPort(_ value: String, defaultPort: UInt16) -> (String, UInt16) {
        if value.hasPrefix("["), let closeBracket = value.firstIndex(of: "]") {
            let host = String(value[value.index(after: value.startIndex)..<closeBracket])
            let remainder = value[value.index(after: closeBracket)...]
            if remainder.hasPrefix(":"), let p = UInt16(remainder.dropFirst()) {
                return (host, p)
            }
            return (host, defaultPort)
        }
        if let colon = value.lastIndex(of: ":"), let p = UInt16(value[value.index(after: colon)...]) {
            let host = String(value[..<colon])
            return (host, p)
        }
        return (value, defaultPort)
    }
}

private final class ProxySession: @unchecked Sendable {
    private let client: NWConnection
    private let upstreamParameters: NWParameters
    private let queue: DispatchQueue
    private let onClose: (ProxySession) -> Void

    private var upstream: NWConnection?
    private var headerBuffer = Data()
    private var upstreamReady = false
    private var isClosed = false
    private let maxHeaderBytes = 32_768

    init(
        client: NWConnection,
        upstreamParameters: NWParameters,
        queue: DispatchQueue,
        onClose: @escaping (ProxySession) -> Void
    ) {
        self.client = client
        self.upstreamParameters = upstreamParameters
        self.queue = queue
        self.onClose = onClose
    }

    func start() {
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.readInitialHeaders()
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        client.start(queue: queue)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        client.stateUpdateHandler = nil
        upstream?.stateUpdateHandler = nil
        client.cancel()
        upstream?.cancel()
        upstream = nil
        onClose(self)
    }

    private func readInitialHeaders() {
        guard !isClosed else { return }
        client.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.headerBuffer.append(data)
                if let parsed = ScopedHTTPProxy.parseProxyHeader(self.headerBuffer) {
                    self.headerBuffer.removeAll(keepingCapacity: false)
                    self.connectUpstream(for: parsed)
                    return
                }
                if self.headerBuffer.count > self.maxHeaderBytes {
                    self.sendErrorAndClose("HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\n\r\n")
                    return
                }
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            self.readInitialHeaders()
        }
    }

    private func connectUpstream(for parsed: ScopedHTTPProxy.ParsedProxyRequest) {
        let host: String
        let port: UInt16
        switch parsed {
        case .connect(let h, let p, _):
            host = h
            port = p
        case .httpForward(let h, let p, _):
            host = h
            port = p
        }

        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            sendErrorAndClose("HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n")
            return
        }

        let remote = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: upstreamParameters)
        self.upstream = remote
        self.upstreamReady = false

        remote.stateUpdateHandler = { [weak self] state in
            guard let self, !self.isClosed else { return }
            switch state {
            case .ready:
                guard !self.upstreamReady else { return }
                self.upstreamReady = true
                self.beginForwarding(parsed: parsed, remote: remote)

            case .waiting:
                // If scoped path cannot connect at all, fail promptly instead of hanging forever
                if !self.upstreamReady {
                    self.queue.asyncAfter(deadline: .now() + 4.0) { [weak self] in
                        guard let self, !self.isClosed, !self.upstreamReady else { return }
                        self.sendErrorAndClose("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n")
                    }
                }

            case .failed:
                if !self.upstreamReady {
                    self.sendErrorAndClose("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n")
                } else {
                    self.close()
                }

            case .cancelled:
                self.close()

            default:
                break
            }
        }

        remote.start(queue: queue)
    }

    private func beginForwarding(parsed: ScopedHTTPProxy.ParsedProxyRequest, remote: NWConnection) {
        switch parsed {
        case .connect(_, _, let trailing):
            let established = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
            client.send(content: established, completion: .contentProcessed { [weak self] error in
                guard let self, !self.isClosed else { return }
                if error != nil {
                    self.close()
                    return
                }
                if !trailing.isEmpty {
                    remote.send(content: trailing, completion: .contentProcessed { [weak self] sendErr in
                        guard let self, !self.isClosed else { return }
                        if sendErr != nil {
                            self.close()
                            return
                        }
                        self.relay(from: self.client, to: remote)
                        self.relay(from: remote, to: self.client)
                    })
                } else {
                    self.relay(from: self.client, to: remote)
                    self.relay(from: remote, to: self.client)
                }
            })

        case .httpForward(_, _, let rewritten):
            remote.send(content: rewritten, completion: .contentProcessed { [weak self] error in
                guard let self, !self.isClosed else { return }
                if error != nil {
                    self.sendErrorAndClose("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n")
                    return
                }
                self.relay(from: self.client, to: remote)
                self.relay(from: remote, to: self.client)
            })
        }
    }

    private func relay(from source: NWConnection, to destination: NWConnection) {
        guard !isClosed else { return }
        source.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self, !self.isClosed else { return }
                    if sendError != nil || isComplete || error != nil {
                        self.close()
                        return
                    }
                    self.relay(from: source, to: destination)
                })
            } else if isComplete || error != nil {
                self.close()
            } else {
                self.relay(from: source, to: destination)
            }
        }
    }

    private func sendErrorAndClose(_ response: String) {
        guard !isClosed else { return }
        client.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            self?.close()
        })
    }
}
