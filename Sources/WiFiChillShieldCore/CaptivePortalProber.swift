import Foundation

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
/// 1. macOS `CaptiveNetwork` state (`WaitingOnUI` / `Stage`)
/// 2. Non-redirecting HTTP GET to `http://captive.apple.com/hotspot-detect.html`
public final class AppleCaptivePortalProber: CaptiveProbing, @unchecked Sendable {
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
        if captiveState.indicatesCaptivePortal {
            return .captiveDetected(redirectURL: nil)
        }

        // Use a fresh ephemeral session per probe so DNS changes (DHCP vs 127.0.0.1) take effect immediately.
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
            if body.localizedCaseInsensitiveContains("<BODY>Success</BODY>") ||
                body.trimmingCharacters(in: .whitespacesAndNewlines) == "Success" {
                return .clear
            }

            return .captiveDetected(redirectURL: nil)
        } catch {
            return .unreachable(reason: error.localizedDescription)
        }
    }
}
