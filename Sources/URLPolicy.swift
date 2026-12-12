import Foundation

/// Host/scheme classification for in-app vs external navigation.
/// Conservative rules: a host is trusted only when it is exactly the domain
/// or a proper subdomain of it, so look-alikes such as `evilmuse.ai` or
/// `muse.ai.evil.example` never match.
enum URLPolicy {
    static let homeURL = URL(string: "https://muse.ai")
        ?? URL(fileURLWithPath: "/")

    /// Schemes allowed to load inside the web view.
    static let inAppSchemes: Set<String> = ["http", "https", "about", "blob", "data", "javascript"]

    private static let museDomains = ["muse.ai"]
    /// Identity / sign-in domains that must stay in-app so the account's
    /// isolated data store keeps the whole login flow.
    private static let authDomains = [
        "muse.ai",
        "meta.ai",
        "meta.com",
        "facebook.com",
        "instagram.com",
        "accounts.google.com",
        "appleid.apple.com"
    ]
    /// Origins allowed media-capture permission without a prompt.
    private static let mediaTrustedDomains = [
        "muse.ai",
        "meta.ai",
        "metaaiusercontent.com",
        "ecto1usercontent.com"
    ]

    static func hostMatches(_ host: String, domains: [String]) -> Bool {
        let normalized = host.lowercased()
        return domains.contains { domain in
            normalized == domain || normalized.hasSuffix("." + domain)
        }
    }

    static func isMuseHost(_ host: String?) -> Bool {
        guard let host else { return false }
        return hostMatches(host, domains: museDomains)
    }

    static func isAuthHost(_ host: String?) -> Bool {
        guard let host else { return false }
        return hostMatches(host, domains: authDomains)
    }

    /// Meta Accounts Center hosts where the signed-in account email
    /// is displayed (verified on device: the email lives there, not
    /// anywhere on muse.ai). Deliberately an exact-host list plus
    /// accountscenter subdomains — not all of facebook.com /
    /// instagram.com, where a DOM email scan could harvest unrelated
    /// addresses.
    static func isMetaAccountCenterHost(_ host: String?) -> Bool {
        guard let host else { return false }
        let normalized = host.lowercased()
        let exactHosts: Set<String> = [
            "meta.com",
            "www.meta.com",
            "accountscenter.meta.com",
            "accountscenter.facebook.com",
            "accountscenter.instagram.com",
        ]
        if exactHosts.contains(normalized) { return true }
        return normalized.hasSuffix(".accountscenter.meta.com")
            || normalized.hasSuffix(".accountscenter.facebook.com")
            || normalized.hasSuffix(".accountscenter.instagram.com")
    }

    static func isMediaTrustedHost(_ host: String?) -> Bool {
        guard let host else { return false }
        return hostMatches(host, domains: mediaTrustedDomains)
    }

    /// True when the page is a regular external site (not Muse, not a
    /// sign-in flow) and the "return" bar should be shown.
    static func isExternalPage(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        return !isMuseHost(url.host) && !isAuthHost(url.host)
    }
}
