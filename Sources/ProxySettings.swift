import Foundation
import Network

/// Per-account proxy endpoint. The password is deliberately not part of
/// this value: it lives in the Keychain (see ProxyCredentialStore) and is
/// only recombined into a full URL for `.musecred` export.
struct ProxySettings: Equatable {
    enum Scheme: String, CaseIterable, Codable {
        case http
        case https
        case socks5

        var defaultPort: Int {
            switch self {
            case .http: return 80
            case .https: return 443
            case .socks5: return 1080
            }
        }
    }

    var scheme: Scheme
    var host: String
    var port: Int
    var username: String

    var isValid: Bool {
        Self.isValidHost(host) && (1...65535).contains(port)
    }

    /// Sanitized URL without any password. Safe for accounts.json.
    var sanitizedURLString: String {
        urlString(password: nil, includeUsername: !username.isEmpty)
    }

    /// Full URL for encrypted credential export. Includes credentials.
    func exportURLString(password: String) -> String {
        urlString(password: password, includeUsername: !username.isEmpty || !password.isEmpty)
    }

    private func urlString(password: String?, includeUsername: Bool) -> String {
        let hostPart = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        var authority = ""
        if includeUsername {
            authority += Self.percentEncode(username)
            if let password {
                authority += ":" + Self.percentEncode(password)
            }
            authority += "@"
        }
        authority += hostPart + ":\(port)"
        return "\(scheme.rawValue)://\(authority)"
    }

    /// Builds the Network-framework configuration used by both
    /// WKWebsiteDataStore and URLSession. `allowFailover` stays false:
    /// a configured proxy must fail closed, never silently go direct.
    func makeConfiguration(password: String) -> ProxyConfiguration? {
        guard isValid, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            return nil
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        var configuration: ProxyConfiguration
        switch scheme {
        case .http:
            configuration = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
        case .https:
            // TLS to the proxy itself; the target TLS runs inside CONNECT.
            configuration = ProxyConfiguration(
                httpCONNECTProxy: endpoint,
                tlsOptions: NWProtocolTLS.Options()
            )
        case .socks5:
            configuration = ProxyConfiguration(socksv5Proxy: endpoint)
        }
        configuration.allowFailover = false
        if !username.isEmpty {
            configuration.applyCredential(username: username, password: password)
        }
        return configuration
    }

    /// Stable fingerprint for detecting proxy changes (including password
    /// changes) without keeping the password around. Callers hash this.
    func fingerprintMaterial(password: String) -> String {
        "\(scheme.rawValue)|\(host.lowercased())|\(port)|\(username)|\(password)"
    }

    // MARK: - Parsing (legacy accounts.json values and .musecred import)

    struct Parsed {
        var settings: ProxySettings?
        var password: String
    }

    /// Why a non-empty proxy value was rejected, so the edit page can
    /// show a specific reason instead of a generic "invalid".
    enum ParseError: Error {
        case unsupportedScheme(String)
        case malformed
        case invalidHost
        case invalidPort
    }

    /// Scheme aliases seen in shared proxy links. Telegram-style
    /// `socks://` links and the `socks5h`/`socks4` spellings all map
    /// to SOCKS5 (the only SOCKS variant Network.framework speaks).
    static func scheme(forAlias text: String) -> Scheme? {
        switch text.lowercased() {
        case "http": return .http
        case "https": return .https
        case "socks", "socks5", "socks5h", "socks4", "socks4a": return .socks5
        default: return nil
        }
    }

    /// Parses `[scheme://][user[:password]@]host[:port]` following the
    /// reference rules: scheme in http/https/socks5 (plus the aliases
    /// above), default ports 80/443/1080, credentials percent-decoded
    /// exactly once, and any path/query/fragment/whitespace/control
    /// character rejects the value. A colon-less userinfo that is
    /// base64 for `user:password` (Telegram `socks://` link style) is
    /// decoded and split. Returns nil settings for an empty string;
    /// returns nil overall for an invalid non-empty value.
    ///
    /// Self-test cases (expected scheme/user/password/host/port):
    /// - `socks://dXNlcjpwYXNz@proxy.example.com:1080`
    ///   → socks5 / user / pass / proxy.example.com / 1080
    /// - `socks5://user:pass@proxy.example.com:1080`
    ///   → socks5 / user / pass / proxy.example.com / 1080
    /// - `socks5h://user@proxy.example.com` → socks5 / user / "" / … / 1080
    /// - `http://proxy.example.com:8080` → http / "" / "" / … / 8080
    /// - `proxy.example.com:8080` (no scheme) → http / "" / "" / … / 8080
    /// - `socks://plainuser@proxy.example.com:1080`
    ///   → socks5 / plainuser / "" (not base64 user:pass, kept whole)
    /// - `ftp://proxy.example.com:21` → nil (unsupportedScheme)
    /// - `socks5://proxy.example.com:99999` → nil (invalidPort)
    static func parse(_ raw: String) -> Parsed? {
        switch parseDetailed(raw) {
        case .success(let parsed): return parsed
        case .failure: return nil
        }
    }

    static func parseDetailed(_ raw: String) -> Result<Parsed, ParseError> {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            return .success(Parsed(settings: nil, password: ""))
        }
        guard value.count <= 8192,
              !value.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0)
                      || CharacterSet.controlCharacters.contains($0)
              }) else {
            return .failure(.malformed)
        }

        var rest = value
        var scheme: Scheme = .http
        if let range = rest.range(of: "://") {
            let schemeText = String(rest[..<range.lowerBound]).lowercased()
            guard let parsedScheme = Self.scheme(forAlias: schemeText) else {
                return .failure(.unsupportedScheme(schemeText))
            }
            scheme = parsedScheme
            rest = String(rest[range.upperBound...])
        }
        guard !rest.isEmpty,
              !rest.contains("/"), !rest.contains("?"), !rest.contains("#") else {
            return .failure(.malformed)
        }

        var username = ""
        var password = ""
        var hostPort = rest
        if let atIndex = rest.lastIndex(of: "@") {
            let userInfo = String(rest[..<atIndex])
            hostPort = String(rest[rest.index(after: atIndex)...])
            if let colon = userInfo.firstIndex(of: ":") {
                guard let decodedUser = percentDecodeOnce(String(userInfo[..<colon])),
                      let decodedPassword = percentDecodeOnce(
                          String(userInfo[userInfo.index(after: colon)...])
                      ) else {
                    return .failure(.malformed)
                }
                username = decodedUser
                password = decodedPassword
            } else if let decodedUser = percentDecodeOnce(userInfo) {
                if let split = splitBase64Credentials(decodedUser) {
                    username = split.user
                    password = split.password
                } else {
                    username = decodedUser
                }
            } else {
                return .failure(.malformed)
            }
        }

        let host: String
        var port = scheme.defaultPort
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else {
                return .failure(.invalidHost)
            }
            host = String(hostPort[hostPort.index(after: hostPort.startIndex)..<close])
            let tail = String(hostPort[hostPort.index(after: close)...])
            if !tail.isEmpty {
                guard tail.hasPrefix(":"), let parsedPort = Int(tail.dropFirst()) else {
                    return .failure(.invalidPort)
                }
                port = parsedPort
            }
        } else if let colon = hostPort.lastIndex(of: ":") {
            host = String(hostPort[..<colon])
            guard let parsedPort = Int(hostPort[hostPort.index(after: colon)...]) else {
                return .failure(.invalidPort)
            }
            port = parsedPort
        } else {
            host = hostPort
        }

        guard isValidHost(host) else { return .failure(.invalidHost) }
        guard (1...65535).contains(port) else { return .failure(.invalidPort) }
        let settings = ProxySettings(
            scheme: scheme,
            host: host,
            port: port,
            username: username
        )
        return .success(Parsed(settings: settings, password: password))
    }

    /// Telegram-style links carry `base64(user:password)` as the whole
    /// userinfo. Split only when the value is long enough, decodes as
    /// base64 (standard or URL-safe, padding optional) to printable
    /// ASCII containing a colon — so a plain username that merely
    /// looks like base64 characters is kept whole.
    private static func splitBase64Credentials(
        _ value: String
    ) -> (user: String, password: String)? {
        guard value.count >= 8 else { return nil }
        var normalized = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            normalized += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: normalized),
              let decoded = String(data: data, encoding: .ascii),
              decoded.unicodeScalars.allSatisfy({
                  (0x20...0x7E).contains($0.value)
              }),
              let colon = decoded.firstIndex(of: ":"),
              colon != decoded.startIndex else {
            return nil
        }
        return (
            user: String(decoded[..<colon]),
            password: String(decoded[decoded.index(after: colon)...])
        )
    }

    static func isValidHost(_ host: String) -> Bool {
        let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 253 else { return false }
        guard !value.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0)
                || CharacterSet.controlCharacters.contains($0)
                || "/?#@[]".contains(Character($0))
        }) else {
            return false
        }
        // IPv6 literal (stored without brackets).
        if value.contains(":") {
            return value.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
        }
        for label in value.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count),
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else {
                return false
            }
        }
        return true
    }

    private static func percentDecodeOnce(_ value: String) -> String? {
        // Reject malformed escapes instead of letting Foundation guess.
        var index = value.startIndex
        while index < value.endIndex {
            if value[index] == "%" {
                let first = value.index(after: index)
                guard first < value.endIndex, value[first].isHexDigit else { return nil }
                let second = value.index(after: first)
                guard second < value.endIndex, value[second].isHexDigit else { return nil }
                index = value.index(after: second)
            } else {
                index = value.index(after: index)
            }
        }
        return value.removingPercentEncoding
    }

    private static func percentEncode(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

/// Proxy passwords in the Keychain, keyed by account UUID. Kept in a
/// separate service from pending credential cookies.
enum ProxyCredentialStore {
    private static let service = "com.misskey24.muselauncher.proxy-passwords"

    static func password(for accountID: UUID) -> String {
        guard let data = KeychainHelper.load(
            account: accountID.uuidString,
            service: service
        ) else {
            return ""
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    @discardableResult
    static func setPassword(_ password: String, for accountID: UUID) -> Bool {
        if password.isEmpty {
            return KeychainHelper.delete(account: accountID.uuidString, service: service)
        }
        return KeychainHelper.save(
            Data(password.utf8),
            account: accountID.uuidString,
            service: service
        )
    }

    static func clearPassword(for accountID: UUID) {
        KeychainHelper.delete(account: accountID.uuidString, service: service)
    }
}

enum ProxyTester {
    struct Result {
        var succeeded: Bool
        var exitIP: String?
        var milliseconds: Int?
        /// Machine-readable outcome: ok / invalid / timeout / auth /
        /// unreachable / http / parse / network. The edit page maps
        /// these to localized, actionable messages.
        var message: String
    }

    /// Requests an IP echo service through the same ProxyConfiguration
    /// shape the web view uses. A nil settings value tests direct egress.
    static func test(settings: ProxySettings?, password: String) async -> Result {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        if let settings {
            guard let proxy = settings.makeConfiguration(password: password) else {
                return Result(succeeded: false, exitIP: nil, milliseconds: nil,
                              message: "invalid")
            }
            configuration.proxyConfigurations = [proxy]
        }
        guard let url = URL(string: "https://api.ipify.org?format=json") else {
            return Result(succeeded: false, exitIP: nil, milliseconds: nil, message: "invalid")
        }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let started = Date()
        do {
            let (data, response) = try await URLSession(configuration: configuration)
                .data(for: request)
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                return Result(succeeded: false, exitIP: nil, milliseconds: elapsed,
                              message: status == 407 || status == 401 ? "auth" : "http")
            }
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let ip = (object?["ip"] as? String)?.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            guard let ip, !ip.isEmpty, ip.count <= 64 else {
                return Result(succeeded: false, exitIP: nil, milliseconds: elapsed,
                              message: "parse")
            }
            return Result(succeeded: true, exitIP: ip, milliseconds: elapsed, message: "ok")
        } catch {
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            return Result(succeeded: false, exitIP: nil, milliseconds: elapsed,
                          message: Self.classify(error))
        }
    }

    private static func classify(_ error: Error) -> String {
        guard let urlError = error as? URLError else { return "network" }
        switch urlError.code {
        case .timedOut:
            return "timeout"
        case .userAuthenticationRequired, .userCancelledAuthentication:
            return "auth"
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
             .networkConnectionLost, .notConnectedToInternet,
             .internationalRoamingOff, .dataNotAllowed:
            return "unreachable"
        default:
            // SOCKS5 handshake/auth failures surface as generic
            // connection errors; keep them distinguishable in text.
            let text = urlError.localizedDescription.lowercased()
            if text.contains("auth") || text.contains("407") {
                return "auth"
            }
            return "network"
        }
    }
}
