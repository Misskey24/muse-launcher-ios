import Foundation
import WebKit

/// Cookie access per account data store. `getAllCookies` includes HttpOnly
/// cookies, which is what makes credential export/import possible.
///
/// Threading: `WKWebsiteDataStore(forIdentifier:)` traps when called off
/// the main thread (WebKit main-thread assertion, seen in the v1.1.0
/// crash log on iOS 27). Every method that creates a data store or
/// touches its cookie store is therefore @MainActor; only pure value
/// helpers (domain checks, cookie classification) stay nonisolated.
enum CookieService {
    static let sessionCookieName = "hatch_sess"

    @MainActor
    static func dataStore(for accountID: UUID) -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: accountID)
    }

    @MainActor
    static func allCookies(for accountID: UUID) async -> [HTTPCookie] {
        let store = dataStore(for: accountID).httpCookieStore
        return await withCheckedContinuation { continuation in
            store.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    @MainActor
    static func setCookie(_ cookie: HTTPCookie, for accountID: UUID) async {
        let store = dataStore(for: accountID).httpCookieStore
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.setCookie(cookie) {
                continuation.resume()
            }
        }
    }

    /// Domain rule from the credential format spec: after removing one
    /// leading dot the domain must be exactly muse.ai or a subdomain of it.
    static func isMuseCookieDomain(_ domain: String) -> Bool {
        var host = domain.lowercased()
        if host.hasPrefix(".") {
            host.removeFirst()
        }
        guard host == "muse.ai" || host.hasSuffix(".muse.ai") else {
            return false
        }
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard (1...63).contains(label.count),
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
            else {
                return false
            }
        }
        return true
    }

    /// Login state from the session cookie: a persistent, unexpired
    /// `hatch_sess` on muse.ai means signed in; a session-only cookie is
    /// reported as unknown rather than guessing; absence means signed out.
    @MainActor
    static func loginState(for accountID: UUID) async -> LoginState {
        let cookies = await allCookies(for: accountID)
        return loginState(from: cookies)
    }

    static func loginState(from cookies: [HTTPCookie]) -> LoginState {
        let candidates = cookies.filter {
            $0.name == sessionCookieName && isMuseCookieDomain($0.domain) && $0.path == "/"
        }
        if candidates.isEmpty {
            return .loggedOut
        }
        let now = Date()
        for cookie in candidates {
            if let expires = cookie.expiresDate, expires > now {
                return .loggedIn
            }
        }
        // Only session cookies (or expired ones we cannot be sure about):
        // session cookies may still be valid in the live store.
        if candidates.contains(where: { $0.expiresDate == nil }) {
            return .unknown
        }
        return .loggedOut
    }

    static func hasUsableSessionCookie(_ cookies: [HTTPCookie]) -> Bool {
        let now = Date()
        return cookies.contains { cookie in
            guard cookie.name == sessionCookieName,
                  isMuseCookieDomain(cookie.domain) else {
                return false
            }
            guard let expires = cookie.expiresDate else { return true }
            return expires > now
        }
    }
}
