import Foundation

public enum CaptiveProvider: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case aisWiFi = "ais_wifi"
    case trueWiFi = "true_wifi"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .aisWiFi:
            return "AIS WiFi"
        case .trueWiFi:
            return "True WiFi"
        }
    }

    public var ssidHint: String {
        switch self {
        case .aisWiFi:
            return "@ AIS SUPER WiFi / AISwifi"
        case .trueWiFi:
            return "@ TRUEWIFI / TrueMove H"
        }
    }

    public var usernamePlaceholder: String {
        switch self {
        case .aisWiFi:
            return "08xxxxxxxx"
        case .trueWiFi:
            return "Username or 08xxxxxxxx"
        }
    }

    public var credentialHelpText: String {
        switch self {
        case .aisWiFi:
            return "AIS WiFi username & password (dial *388*1#)"
        case .trueWiFi:
            return "TrueID / mobile & WiFi password (dial *871*4#)"
        }
    }

    public var keychainAccount: String {
        "captive-provider-\(rawValue)"
    }
}

public struct CaptiveProviderSettings: Codable, Equatable, Sendable {
    public let provider: CaptiveProvider
    public var isEnabled: Bool
    public var username: String

    public init(provider: CaptiveProvider, isEnabled: Bool = false, username: String = "") {
        self.provider = provider
        self.isEnabled = isEnabled
        self.username = username
    }
}

/// Identifies whether a captive portal page belongs to AIS WiFi or True WiFi
/// using the navigated URL host/path, page title, and a short text snippet.
public enum CaptivePortalMatcher {
    private static let aisHostKeywords = [
        "ais.co.th",
        "ais.th",
        "aiswifi"
    ]

    private static let trueHostKeywords = [
        "trueinternet.co.th",
        "truewifi.net",
        "truewifi",
        "truecorp.co.th",
        "trueid.net"
    ]

    private static let aisContentKeywords = [
        "ais super wifi",
        "ais wifi",
        "aiswifi",
        "ais smart login"
    ]

    private static let trueContentKeywords = [
        "truewifi",
        "true wi-fi",
        "true wifi",
        "truemove h wifi",
        "trueinternet"
    ]

    public static func match(url: URL?, pageTitle: String?, bodySnippet: String?) -> CaptiveProvider? {
        if let host = url?.host?.lowercased() {
            if aisHostKeywords.contains(where: { host == $0 || host.hasSuffix(".\($0)") || host.contains($0) }) {
                return .aisWiFi
            }
            if trueHostKeywords.contains(where: { host == $0 || host.hasSuffix(".\($0)") || host.contains($0) }) {
                return .trueWiFi
            }
        }

        let path = url?.absoluteString.lowercased() ?? ""
        if path.contains("aiswifi") || path.contains("ais_wifi") {
            return .aisWiFi
        }
        if path.contains("truewifi") || path.contains("wifiauthen") {
            return .trueWiFi
        }

        let combinedText = [pageTitle, bodySnippet]
            .compactMap { $0?.lowercased() }
            .joined(separator: " ")

        if !combinedText.isEmpty {
            if aisContentKeywords.contains(where: { combinedText.contains($0) }) {
                return .aisWiFi
            }
            if trueContentKeywords.contains(where: { combinedText.contains($0) }) {
                return .trueWiFi
            }
        }

        return nil
    }
}

public enum CaptiveLoginScriptResult: String, Codable, Equatable, Sendable {
    case submitted = "submitted"
    case captchaDetected = "captcha_detected"
    case formNotFound = "form_not_found"
}

/// Builds safe, JSON-parameterized JavaScript snippets for inspecting and submitting
/// AIS WiFi and True WiFi captive portal login forms inside `WKWebView`.
public enum CaptiveLoginScriptBuilder {
    private struct FillPayload: Encodable {
        let provider: String
        let username: String
        let password: String
    }

    /// Returns a JSON string with `{ url, title, bodySnippet, hasPasswordField, hasCaptcha }`.
    public static let inspectionScript: String = """
    (() => {
      const bodyText = (document.body && document.body.innerText) ? document.body.innerText.slice(0, 1200) : "";
      const hasPasswordField = !!document.querySelector('input[type="password"]');
      const hasCaptcha = !!(
        document.querySelector('iframe[src*="recaptcha" i], iframe[src*="hcaptcha" i], iframe[src*="turnstile" i]') ||
        document.querySelector('.g-recaptcha, .h-captcha, .cf-turnstile, [data-sitekey]') ||
        document.querySelector('input[name*="captcha" i], input[id*="captcha" i], img[src*="captcha" i], img[id*="captcha" i]')
      );
      return JSON.stringify({
        url: window.location.href || "",
        title: document.title || "",
        bodySnippet: bodyText,
        hasPasswordField: hasPasswordField,
        hasCaptcha: hasCaptcha
      });
    })();
    """

    /// Generates a self-contained JS script that safely injects JSON-encoded credentials into
    /// visible login fields and submits the form, aborting immediately if a CAPTCHA is present.
    public static func fillAndSubmitScript(
        provider: CaptiveProvider,
        username: String,
        password: String
    ) throws -> String {
        let payload = FillPayload(
            provider: provider.rawValue,
            username: username,
            password: password
        )
        let jsonData = try JSONEncoder().encode(payload)
        guard let jsonString = String(data: jsonData, encoding: .utf8) else {
            throw NSError(domain: "CaptiveLoginScriptBuilder", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to encode credentials payload"
            ])
        }

        // Embed the JSON object directly as a JS object literal; JSONEncoder escapes quotes,
        // backslashes, control characters, and Unicode safely.
        // Also escape U+2028/U+2029 line separators and `</script` defensively.
        let safeJSONLiteral = jsonString
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
            .replacingOccurrences(of: "</", with: "<\\/")

        return """
        (() => {
          const payload = \(safeJSONLiteral);

          const isVisible = (el) => {
            if (!el) return false;
            const style = window.getComputedStyle(el);
            if (style.display === "none" || style.visibility === "hidden" || style.opacity === "0") return false;
            const rect = el.getBoundingClientRect();
            return rect.width > 0 && rect.height > 0;
          };

          const hasCaptcha = !!(
            document.querySelector('iframe[src*="recaptcha" i], iframe[src*="hcaptcha" i], iframe[src*="turnstile" i]') ||
            document.querySelector('.g-recaptcha, .h-captcha, .cf-turnstile, [data-sitekey]') ||
            document.querySelector('input[name*="captcha" i], input[id*="captcha" i], img[src*="captcha" i], img[id*="captcha" i]')
          );
          if (hasCaptcha) {
            return JSON.stringify({ status: "captcha_detected", detail: "CAPTCHA challenge detected" });
          }

          const passwordInputs = Array.from(document.querySelectorAll('input[type="password"]'));
          const passField = passwordInputs.find(isVisible) || passwordInputs[0];
          if (!passField) {
            return JSON.stringify({ status: "form_not_found", detail: "Password input not found" });
          }

          const container = passField.form || document;
          const userSelectors = [
            'input[name*="user" i]',
            'input[name*="mobile" i]',
            'input[name*="phone" i]',
            'input[name*="login" i]',
            'input[name*="account" i]',
            'input[id*="user" i]',
            'input[id*="mobile" i]',
            'input[id*="phone" i]',
            'input[id*="txtUser" i]',
            'input[type="email"]',
            'input[type="tel"]',
            'input[type="text"]',
            'input:not([type])'
          ];

          let userField = null;
          for (const sel of userSelectors) {
            const candidates = Array.from(container.querySelectorAll(sel))
              .filter(el => el !== passField && !el.disabled && !el.readOnly && el.type !== "hidden");
            const visible = candidates.find(isVisible);
            if (visible) {
              userField = visible;
              break;
            }
          }
          if (!userField) {
            for (const sel of userSelectors) {
              const candidates = Array.from(document.querySelectorAll(sel))
                .filter(el => el !== passField && !el.disabled && !el.readOnly && el.type !== "hidden");
              const visible = candidates.find(isVisible);
              if (visible) {
                userField = visible;
                break;
              }
            }
          }
          if (!userField) {
            return JSON.stringify({ status: "form_not_found", detail: "Username input not found" });
          }

          const setNativeValue = (el, val) => {
            const proto = Object.getPrototypeOf(el);
            const desc = Object.getOwnPropertyDescriptor(proto, "value")
              || Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, "value");
            if (desc && desc.set) {
              desc.set.call(el, val);
            } else {
              el.value = val;
            }
            el.dispatchEvent(new Event("input", { bubbles: true }));
            el.dispatchEvent(new Event("change", { bubbles: true }));
            el.dispatchEvent(new Event("blur", { bubbles: true }));
          };

          userField.focus();
          setNativeValue(userField, payload.username);
          passField.focus();
          setNativeValue(passField, payload.password);

          // Check any visible terms/agreement checkbox in the same form
          if (passField.form) {
            const checkboxes = Array.from(passField.form.querySelectorAll('input[type="checkbox"]'));
            for (const cb of checkboxes) {
              if (!cb.checked && !cb.disabled) {
                cb.click();
              }
            }
          }

          const submitSelectors = [
            'button[type="submit"]',
            'input[type="submit"]',
            'input[type="image"]',
            'button[id*="login" i]',
            'button[name*="login" i]',
            'input[id*="login" i]',
            'a[id*="login" i]'
          ];

          let submitEl = null;
          for (const sel of submitSelectors) {
            const found = Array.from(container.querySelectorAll(sel)).find(el => !el.disabled && isVisible(el));
            if (found) {
              submitEl = found;
              break;
            }
          }

          if (!submitEl) {
            const labelRegex = /(log\\s*in|sign\\s*in|connect|submit|ok|เข้าสู่ระบบ|เชื่อมต่อ|ตกลง|ยืนยัน)/i;
            const clickable = Array.from(container.querySelectorAll('button, input[type="button"], a[role="button"]'));
            submitEl = clickable.find(el => {
              if (el.disabled || !isVisible(el)) return false;
              const txt = (el.innerText || el.value || "").trim();
              return labelRegex.test(txt);
            }) || null;
          }

          if (submitEl) {
            submitEl.click();
            return JSON.stringify({ status: "submitted", detail: "Clicked submit control" });
          }

          if (passField.form) {
            if (typeof passField.form.requestSubmit === "function") {
              passField.form.requestSubmit();
            } else {
              passField.form.submit();
            }
            return JSON.stringify({ status: "submitted", detail: "Submitted login form" });
          }

          return JSON.stringify({ status: "form_not_found", detail: "Submit button or form not found" });
        })();
        """
    }
}

/// Prevents repeated automatic credential submissions (and potential account lockouts)
/// within the same captive portal episode.
public struct CaptiveAutoLoginAttemptTracker: Sendable {
    private var hasAttemptedCurrentEpisode: Bool = false

    public init() {}

    public mutating func shouldAttempt(for state: ProtectionState) -> Bool {
        switch state {
        case .captivePortalWaiting:
            guard !hasAttemptedCurrentEpisode else { return false }
            hasAttemptedCurrentEpisode = true
            return true
        case .secureDNSActive, .offline, .pausedLocalDNS:
            hasAttemptedCurrentEpisode = false
            return false
        case .probingLocalDNS, .verifyingDoH, .error:
            return false
        }
    }

    public mutating func observeNonCaptiveState(_ state: ProtectionState) {
        switch state {
        case .secureDNSActive, .offline, .pausedLocalDNS:
            hasAttemptedCurrentEpisode = false
        default:
            break
        }
    }

    public mutating func resetForManualRetry() {
        hasAttemptedCurrentEpisode = false
    }
}
