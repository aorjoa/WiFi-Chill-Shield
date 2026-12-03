import Foundation

public enum DoHError: Error, LocalizedError, Sendable {
    case invalidQuery
    case httpStatus(Int, endpoint: String)
    case invalidResponse
    case allEndpointsFailed(lastError: String)

    public var errorDescription: String? {
        switch self {
        case .invalidQuery:
            return "Invalid DNS wire query"
        case .httpStatus(let code, let endpoint):
            return "DoH endpoint \(endpoint) returned HTTP \(code)"
        case .invalidResponse:
            return "DoH endpoint returned an invalid DNS wire response"
        case .allEndpointsFailed(let lastError):
            return "All DoH endpoints failed: \(lastError)"
        }
    }
}

public protocol DoHTransport: Sendable {
    func forward(query: Data) async throws -> (response: Data, endpoint: String, latencyMs: Double)
    func verifyConnectivity() async throws -> String
    func resetConnections() async
}

/// RFC 8484 DNS-over-HTTPS client targeting Cloudflare 1.1.1.1 / 1.0.0.1 IP-SAN endpoints.
/// Because the URL host is an IP literal, URLSession bypasses system DNS completely,
/// preventing bootstrap loops when system DNS points to 127.0.0.1.
public actor CloudflareDoHClient: DoHTransport {
    public let endpoints: [URL]
    public let requestTimeout: TimeInterval
    public let failureThreshold: Int

    private var session: URLSession
    private var activeEndpointIndex: Int = 0
    private var consecutiveFailures: Int = 0
    private var failureThresholdNotified: Bool = false
    private var onFailureThresholdReached: (@Sendable () -> Void)?

    public init(
        endpoints: [URL] = [
            URL(string: WiFiChillShieldConstants.primaryDoHEndpoint)!,
            URL(string: WiFiChillShieldConstants.secondaryDoHEndpoint)!
        ],
        requestTimeout: TimeInterval = 4.0,
        failureThreshold: Int = 3,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.endpoints = endpoints
        self.requestTimeout = requestTimeout
        self.failureThreshold = max(1, failureThreshold)
        self.session = Self.makeSession(timeout: requestTimeout, customConfig: sessionConfiguration)
    }

    public func setFailureThresholdHandler(_ handler: (@Sendable () -> Void)?) {
        self.onFailureThresholdReached = handler
    }

    public func resetConnections() async {
        session.invalidateAndCancel()
        session = Self.makeSession(timeout: requestTimeout, customConfig: nil)
        activeEndpointIndex = 0
        consecutiveFailures = 0
        failureThresholdNotified = false
    }

    public func currentEndpointString() -> String {
        guard !endpoints.isEmpty else { return WiFiChillShieldConstants.primaryDoHEndpoint }
        return endpoints[activeEndpointIndex % endpoints.count].absoluteString
    }

    public func verifyConnectivity() async throws -> String {
        let probeQuery = DNSWireProtocol.makeAQuery(domain: "one.one.one.one", transactionID: 0x1111)
        let result = try await forward(query: probeQuery)
        guard let header = DNSWireProtocol.parseHeader(result.response), header.isResponse else {
            throw DoHError.invalidResponse
        }
        return result.endpoint
    }

    public func forward(query: Data) async throws -> (response: Data, endpoint: String, latencyMs: Double) {
        guard let queryHeader = DNSWireProtocol.parseHeader(query) else {
            throw DoHError.invalidQuery
        }
        guard !endpoints.isEmpty else {
            throw DoHError.allEndpointsFailed(lastError: "No DoH endpoints configured")
        }

        let startIndex = activeEndpointIndex % endpoints.count
        var lastErrorDescription = "Unknown error"

        for offset in 0..<endpoints.count {
            let idx = (startIndex + offset) % endpoints.count
            let endpoint = endpoints[idx]

            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.httpBody = query
            request.timeoutInterval = requestTimeout
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("application/dns-message", forHTTPHeaderField: "Content-Type")
            request.setValue("application/dns-message", forHTTPHeaderField: "Accept")

            let startTime = DispatchTime.now().uptimeNanoseconds
            do {
                let (data, urlResponse) = try await session.data(for: request)
                let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startTime) / 1_000_000.0

                guard let httpResponse = urlResponse as? HTTPURLResponse else {
                    lastErrorDescription = "Non-HTTP response from \(endpoint.absoluteString)"
                    continue
                }
                guard httpResponse.statusCode == 200 else {
                    lastErrorDescription = "HTTP \(httpResponse.statusCode) from \(endpoint.absoluteString)"
                    continue
                }
                guard data.count >= DNSWireProtocol.headerLength else {
                    lastErrorDescription = "Short DNS response (\(data.count) bytes)"
                    continue
                }

                let normalized = DNSWireProtocol.settingTransactionID(queryHeader.transactionID, in: data)
                activeEndpointIndex = idx
                consecutiveFailures = 0
                failureThresholdNotified = false
                return (normalized, endpoint.absoluteString, elapsedMs)
            } catch {
                lastErrorDescription = error.localizedDescription
            }
        }

        consecutiveFailures += 1
        if consecutiveFailures >= failureThreshold && !failureThresholdNotified {
            failureThresholdNotified = true
            let handler = onFailureThresholdReached
            if let handler {
                Task.detached { handler() }
            }
        }
        throw DoHError.allEndpointsFailed(lastError: lastErrorDescription)
    }

    private static func makeSession(
        timeout: TimeInterval,
        customConfig: URLSessionConfiguration?
    ) -> URLSession {
        let config = customConfig ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout + 2.0, 6.0)
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: config)
    }
}
