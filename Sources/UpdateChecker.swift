import Foundation

/// Checks the GitHub Releases of this app's own repository for a newer
/// version. Failures are silent (returns nil).
enum UpdateChecker {
    struct UpdateInfo: Equatable {
        var version: String
        var downloadPageURL: URL
    }

    private static let latestReleaseAPI =
        "https://api.github.com/repos/Misskey24/muse-launcher-ios/releases/latest"

    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// Returns update info when a strictly newer release exists, an
    /// empty-version marker when up to date is not distinguished here:
    /// callers treat nil as "no update or check failed".
    static func check() async -> UpdateInfo? {
        guard let url = URL(string: latestReleaseAPI) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = object["tag_name"] as? String,
                  let page = object["html_url"] as? String,
                  let pageURL = URL(string: page) else {
                return nil
            }
            let latest = normalize(tag)
            guard compare(latest, currentVersion) == .orderedDescending else {
                return nil
            }
            return UpdateInfo(version: latest, downloadPageURL: pageURL)
        } catch {
            return nil
        }
    }

    /// True when the check itself succeeded (regardless of update), used to
    /// distinguish "up to date" from "check failed" in settings.
    static func checkWithStatus() async -> (succeeded: Bool, update: UpdateInfo?) {
        guard let url = URL(string: latestReleaseAPI) else { return (false, nil) }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = object["tag_name"] as? String,
                  let page = object["html_url"] as? String,
                  let pageURL = URL(string: page) else {
                return (false, nil)
            }
            let latest = normalize(tag)
            if compare(latest, currentVersion) == .orderedDescending {
                return (true, UpdateInfo(version: latest, downloadPageURL: pageURL))
            }
            return (true, nil)
        } catch {
            return (false, nil)
        }
    }

    /// Strips a leading "v" and any "+build" suffix.
    static func normalize(_ version: String) -> String {
        var result = version.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.lowercased().hasPrefix("v") {
            result.removeFirst()
        }
        if let plus = result.firstIndex(of: "+") {
            result = String(result[..<plus])
        }
        return result
    }

    /// Numeric segment comparison; a release version beats a prerelease
    /// of the same numbers (e.g. 1.2.0 > 1.2.0-beta).
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func split(_ version: String) -> (numbers: [Int], isPrerelease: Bool) {
            let parts = version.split(separator: "-", maxSplits: 1)
            // "".split(...) is empty; never subscript it.
            let numbers = (parts.first ?? "").split(separator: ".").map { Int($0) ?? 0 }
            return (numbers, parts.count > 1)
        }
        let a = split(lhs)
        let b = split(rhs)
        let count = max(a.numbers.count, b.numbers.count)
        for index in 0..<count {
            let av = index < a.numbers.count ? a.numbers[index] : 0
            let bv = index < b.numbers.count ? b.numbers[index] : 0
            if av != bv {
                return av < bv ? .orderedAscending : .orderedDescending
            }
        }
        if a.isPrerelease == b.isPrerelease { return .orderedSame }
        return a.isPrerelease ? .orderedAscending : .orderedDescending
    }
}
