import Foundation
import Network

public enum CaptiveProbeResult: Equatable, Sendable {
    case clear
    case captiveDetected(redirectURL: String?)
    case unreachable(reason: String)
}

public protocol CaptiveProbing: Sendable {
    func probe(captiveState: CaptiveNetworkState) async -> CaptiveProbeResult
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Do NOT follow captive redirects; return nil so we inspect the 3xx response directly.
        completionHandler(nil)
    }
}

/// Checks whether the current network is behind a captive portal using:
/// 1. Interface-scoped `NWConnection` HTTP GET (when a target `NWInterface` is provided, matching
///    macOS `captiveagent` so probes succeed even while `en0` is in macOS Captive Isolation)
/// 2. Ephemeral non-redirecting `URLSession` HTTP GET to `http://captive.apple.com/hotspot-detect.html`
/// 3. Fallback interpretation of macOS `CaptiveNetwork` state (`WaitingOnUI` / `Stage`)
public final class AppleCaptivePortalProber: CaptiveProbing, @unchecked Sendable {
    private static let scopedProbeQueue = DispatchQueue(
        label: "com.wifichillshield.scoped-captive-probe",
        qos: .utility
    )

    public let probeURL: URL
    public let timeout: TimeInterval
    private let sessionConfigurationFactory: @Sendable () -> URLSessionConfiguration
    private let delegate = NoRedirectDelegate()

    public init(
        probeURL: URL = URL(string: WiFiChillShieldConstants.captiveProbeURL)!,
        timeout: TimeInterval = 4.0,
        sessionConfigurationFactory: (@Sendable () -> URLSessionConfiguration)? = nil
    ) {
        self.probeURL = probeURL
        self.timeout = timeout
        self.sessionConfigurationFactory = sessionConfigurationFactory ?? {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = timeout + 1.0
            config.waitsForConnectivity = false
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            config.httpShouldSetCookies = false
            config.urlCache = nil
            return config
        }
    }

    public func probe(captiveState: CaptiveNetworkState) async -> CaptiveProbeResult {
        await probeViaURLSession(captiveState: captiveState)
    }

    /// Probes `probeURL` using an `NWConnection` explicitly scoped to `interface` (e.g. `en0`)
    /// so captive redirects and post-login `200 Success` are detected even while macOS blocks
    /// unscoped apps during `CaptiveNetwork.WaitingOnUI == TRUE`.
    public func probe(captiveState: CaptiveNetworkState, interface: NWInterface?) async -> CaptiveProbeResult {
        if let interface, probeURL.scheme?.lowercased() == "http" {
            let scopedResult = await Self.probeViaScopedNWConnection(
                url: probeURL,
                interface: interface,
                timeout: timeout
            )
            switch scopedResult {
            case .clear, .captiveDetected:
                return scopedResult
            case .unreachable:
                // Fall back to standard URLSession probe before concluding unreachable/captive
                break
            }
        }
        return await probeViaURLSession(captiveState: captiveState)
    }

    private func probeViaURLSession(captiveState: CaptiveNetworkState) async -> CaptiveProbeResult {
        let config = sessionConfigurationFactory()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: probeURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("CaptiveNetworkSupport-450 wispr", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                if captiveState.indicatesCaptivePortal {
                    return .captiveDetected(redirectURL: nil)
                }
                return .unreachable(reason: "Non-HTTP captive probe response")
            }

            if (300..<400).contains(http.statusCode) {
                let location = http.value(forHTTPHeaderField: "Location")
                return .captiveDetected(redirectURL: location)
            }

            guard http.statusCode == 200 else {
                return .captiveDetected(redirectURL: nil)
            }

            let body = String(data: data, encoding: .utf8) ?? ""
            if Self.isAppleSuccessBody(body) {
                return .clear
            }

            return .captiveDetected(redirectURL: nil)
        } catch {
            if captiveState.indicatesCaptivePortal {
                return .captiveDetected(redirectURL: nil)
            }
            return .unreachable(reason: error.localizedDescription)
        }
    }

    // MARK: - Scoped NWConnection Raw HTTP Probe

    static func probeViaScopedNWConnection(
        url: URL,
        interface: NWInterface?,
        timeout: TimeInterval = 4.0
    ) async -> CaptiveProbeResult {
        guard let host = url.host, !host.isEmpty else {
            return .unreachable(reason: "Invalid probe URL host")
        }
        let portNum = UInt16(url.port ?? 80)
        guard let port = NWEndpoint.Port(rawValue: portNum) else {
            return .unreachable(reason: "Invalid probe port")
        }
        let path = url.path.isEmpty ? "/" : url.path
        let targetPath = url.query.map { "\(path)?\($0)" } ?? path

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if let interface {
            params.requiredInterface = interface
        }

        let queue = Self.scopedProbeQueue
        let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)

        let rawRequest = Data(
            "GET \(targetPath) HTTP/1.1\r\nHost: \(host)\r\nUser-Agent: CaptiveNetworkSupport-450 wispr\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n".utf8
        )

        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            nonisolated(unsafe) var finished = false
            nonisolated(unsafe) var buffer = Data()

            let complete: @Sendable (CaptiveProbeResult) -> Void = { result in
                let shouldResume = lock.withLock { () -> Bool in
                    if finished { return false }
                    finished = true
                    return true
                }
                guard shouldResume else { return }
                conn.stateUpdateHandler = nil
                conn.cancel()
                continuation.resume(returning: result)
            }

            @Sendable func readMore() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, error in
                    var snapshot: Data?
                    var reachedLimit = false
                    lock.withLock {
                        if finished { return }
                        if let data, !data.isEmpty {
                            buffer.append(data)
                        }
                        if isComplete || error != nil || buffer.count >= 16_384 {
                            snapshot = buffer
                            reachedLimit = true
                        }
                    }
                    if reachedLimit, let snapshot {
                        if snapshot.isEmpty {
                            complete(.unreachable(reason: error?.localizedDescription ?? "Empty response"))
                        } else {
                            complete(Self.parseRawHTTPResponse(snapshot))
                        }
                        return
                    }
                    readMore()
                }
            }

            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: rawRequest, completion: .contentProcessed { sendError in
                        if let sendError {
                            complete(.unreachable(reason: sendError.localizedDescription))
                            return
                        }
                        readMore()
                    })
                case .failed(let error):
                    complete(.unreachable(reason: error.localizedDescription))
                case .cancelled:
                    complete(.unreachable(reason: "Cancelled"))
                default:
                    break
                }
            }

            conn.start(queue: queue)

            queue.asyncAfter(deadline: .now() + timeout) {
                let partial = lock.withLock { finished ? nil : buffer }
                if let partial, !partial.isEmpty {
                    complete(Self.parseRawHTTPResponse(partial))
                } else {
                    complete(.unreachable(reason: "Scoped captive probe timed out"))
                }
            }
        }
    }

    static func parseRawHTTPResponse(_ data: Data) -> CaptiveProbeResult {
        let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
        let headerData: Data
        let bodyData: Data
        if let range = data.range(of: separator) {
            headerData = data.subdata(in: data.startIndex..<range.lowerBound)
            bodyData = data.subdata(in: range.upperBound..<data.endIndex)
        } else {
            headerData = data
            bodyData = Data()
        }

        guard let headerString = String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1) else {
            return .unreachable(reason: "Undecodable HTTP headers")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            return .unreachable(reason: "Missing HTTP status line")
        }
        let parts = statusLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let statusCode = Int(parts[1]) else {
            return .unreachable(reason: "Invalid HTTP status line")
        }

        if (300..<400).contains(statusCode) {
            var location: String?
            for line in lines.dropFirst() {
                if line.lowercased().hasPrefix("location:") {
                    location = line.dropFirst(9).trimmingCharacters(in: .whitespacesAndNewlines)
                    break
                }
            }
            return .captiveDetected(redirectURL: location)
        }

        guard statusCode == 200 else {
            return .captiveDetected(redirectURL: nil)
        }

        let body = String(data: bodyData, encoding: .utf8) ?? ""
        if isAppleSuccessBody(body) {
            return .clear
        }
        return .captiveDetected(redirectURL: nil)
    }

    private static func isAppleSuccessBody(_ body: String) -> Bool {
        body.localizedCaseInsensitiveContains("<BODY>Success</BODY>") ||
        body.trimmingCharacters(in: .whitespacesAndNewlines) == "Success"
    }
}
