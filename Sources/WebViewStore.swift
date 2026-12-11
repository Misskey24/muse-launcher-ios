import Combine
import CryptoKit
import Foundation
import UIKit
import WebKit

struct BrowserNavigationState: Equatable {
    var canGoBack = false
    var canGoForward = false
    var isLoading = false
    var progress = 0.0
    var currentURL: URL?

    var isExternalPage: Bool {
        URLPolicy.isExternalPage(currentURL)
    }
}

/// Owns one cached WKWebView per activated account. Switching accounts
/// keeps page state; the account list order in the UI is independent.
@MainActor
final class WebViewStore: ObservableObject {
    @Published private(set) var navigationStates: [UUID: BrowserNavigationState] = [:]

    private var webViews: [UUID: WKWebView] = [:]
    private var delegates: [UUID: BrowserWebViewDelegate] = [:]
    /// Hash of the proxy settings+password each live web view was built
    /// with; a mismatch forces a rebuild so the new proxy takes effect.
    private var appliedProxyFingerprints: [UUID: String] = [:]
    /// Incremented by explicit loads so a pending initial navigation
    /// cannot overwrite a conversation the user just opened.
    private var loadGenerations: [UUID: Int] = [:]

    /// Set by the UI layer whenever theme / auto-approve / selection change.
    var themeDark: Bool = false {
        didSet { applyThemeToAll() }
    }
    var autoApproveLevel: Int = 0 {
        didSet { applyAutoApprove() }
    }
    var selectedAccountID: UUID? {
        didSet { applyAutoApprove() }
    }
    var taskBoardEnabled: Bool = false {
        didSet { applyTaskProbe() }
    }
    /// Called after a page finishes loading (login-state refresh etc.).
    var onPageFinished: ((UUID) -> Void)?

    static let homeURL = URLPolicy.homeURL
    static let safariUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"

    func webView(for account: Account) -> WKWebView {
        if let existingWebView = webViews[account.id] {
            if appliedProxyFingerprints[account.id] == proxyFingerprint(for: account) {
                return existingWebView
            }
            // Proxy changed: rebuild so the new configuration is set on
            // the data store before the replacement web view loads.
            let resumeURL = existingWebView.url
            removeWebView(for: account.id)
            return makeWebView(for: account, initialURL: resumeURL ?? Self.homeURL)
        }
        return makeWebView(for: account, initialURL: Self.homeURL)
    }

    /// Forces a rebuild (e.g. after a proxy edit) preserving the page.
    @discardableResult
    func rebuildWebView(for account: Account) -> WKWebView {
        let resumeURL = webViews[account.id]?.url
        removeWebView(for: account.id)
        return makeWebView(for: account, initialURL: resumeURL ?? Self.homeURL)
    }

    private func proxyFingerprint(for account: Account) -> String {
        let material = account.proxySettings?.fingerprintMaterial(
            password: ProxyCredentialStore.password(for: account.id)
        ) ?? "direct"
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func makeWebView(for account: Account, initialURL: URL) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // iOS 17+ persistent, per-account website data store. Cookies,
        // local storage, IndexedDB and cache are isolated by account UUID.
        // MainActor only: creating a data store off-main traps in WebKit.
        let dataStore = WKWebsiteDataStore(forIdentifier: account.id)
        var proxyUsable = true
        if let settings = account.proxySettings {
            if let proxy = settings.makeConfiguration(
                password: ProxyCredentialStore.password(for: account.id)
            ) {
                dataStore.proxyConfigurations = [proxy]
            } else {
                // Configured but unusable proxy: fail closed by not
                // navigating at all rather than silently going direct.
                proxyUsable = false
                dataStore.proxyConfigurations = []
            }
        } else {
            dataStore.proxyConfigurations = []
        }
        appliedProxyFingerprints[account.id] = proxyFingerprint(for: account)
        configuration.websiteDataStore = dataStore
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        // Apply the current theme as early as possible on each document.
        configuration.userContentController.addUserScript(WKUserScript(
            source: InjectedScripts.themeScript(dark: themeDark),
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        ))

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.customUserAgent = Self.safariUserAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.overrideUserInterfaceStyle = themeDark ? .dark : .light
        webView.backgroundColor = themeDark
            ? UIColor(red: 0.05, green: 0.055, blue: 0.067, alpha: 1)
            : UIColor(red: 0.957, green: 0.965, blue: 0.976, alpha: 1)
        webView.isOpaque = true

        let delegate = BrowserWebViewDelegate(
            accountID: account.id,
            onStateChange: { [weak self] accountID, state in
                Task { @MainActor in
                    self?.navigationStates[accountID] = state
                }
            },
            onFinish: { [weak self] accountID, _ in
                Task { @MainActor in
                    self?.handlePageFinished(accountID: accountID)
                }
            }
        )
        delegates[account.id] = delegate
        webViews[account.id] = webView
        delegate.attach(to: webView)

        // Re-inject pending imported session cookies before first
        // navigation; if they cannot be cleared afterwards, do not
        // navigate (replay protection from the reference design).
        let accountID = account.id
        let generation = loadGenerations[accountID] ?? 0
        Task { @MainActor in
            let cleared = await CredentialService.applyPendingCookies(for: accountID)
            if cleared, proxyUsable,
               (self.loadGenerations[accountID] ?? 0) == generation,
               self.webViews[accountID] === webView {
                webView.load(URLRequest(url: initialURL))
            }
        }
        return webView
    }

    func existingWebView(for accountID: UUID) -> WKWebView? {
        webViews[accountID]
    }

    func navigationState(for accountID: UUID) -> BrowserNavigationState {
        navigationStates[accountID] ?? BrowserNavigationState()
    }

    func removeWebView(for accountID: UUID) {
        if let webView = webViews.removeValue(forKey: accountID) {
            webView.stopLoading()
            webView.evaluateJavaScript(InjectedScripts.autoApproveStopScript, completionHandler: nil)
            webView.evaluateJavaScript(InjectedScripts.taskProbeStopScript, completionHandler: nil)
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.removeFromSuperview()
        }
        delegates.removeValue(forKey: accountID)
        navigationStates.removeValue(forKey: accountID)
        appliedProxyFingerprints.removeValue(forKey: accountID)
        loadGenerations[accountID] = (loadGenerations[accountID] ?? 0) + 1
    }

    // MARK: - Theme / auto-approve application

    private func handlePageFinished(accountID: UUID) {
        if let webView = webViews[accountID] {
            webView.evaluateJavaScript(
                InjectedScripts.themeScript(dark: themeDark),
                completionHandler: nil
            )
        }
        applyAutoApprove()
        applyTaskProbe()
        onPageFinished?(accountID)
    }

    private func applyThemeToAll() {
        for (_, webView) in webViews {
            webView.overrideUserInterfaceStyle = themeDark ? .dark : .light
            webView.evaluateJavaScript(
                InjectedScripts.themeScript(dark: themeDark),
                completionHandler: nil
            )
        }
    }

    /// L1 runs only on the currently selected (foreground) account;
    /// every other web view gets an explicit stop.
    private func applyAutoApprove() {
        for (accountID, webView) in webViews {
            if autoApproveLevel >= 1, accountID == selectedAccountID {
                webView.evaluateJavaScript(
                    InjectedScripts.autoApproveStartScript,
                    completionHandler: nil
                )
            } else {
                webView.evaluateJavaScript(
                    InjectedScripts.autoApproveStopScript,
                    completionHandler: nil
                )
            }
        }
    }

    private func applyTaskProbe() {
        for (_, webView) in webViews {
            webView.evaluateJavaScript(
                taskBoardEnabled
                    ? InjectedScripts.taskProbeStartScript
                    : InjectedScripts.taskProbeStopScript,
                completionHandler: nil
            )
        }
    }

    // MARK: - Page queries (all MainActor; web views never leave it)

    struct ConversationScan {
        var threads: [ScannedThread] = []
        var pageNotFound = false
        var currentURLString: String?
    }

    func scanConversations(accountID: UUID) async -> ConversationScan {
        guard let webView = webViews[accountID] else { return ConversationScan() }
        let current = webView.url?.absoluteString
        guard let raw = try? await webView.evaluateJavaScript(
                  InjectedScripts.conversationScanScript
              ),
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return ConversationScan(currentURLString: current)
        }
        var scan = ConversationScan(currentURLString: current)
        scan.pageNotFound = object["pageNotFound"] as? Bool ?? false
        if let items = object["threads"] as? [[String: Any]] {
            scan.threads = items.compactMap { item in
                guard let url = item["url"] as? String, !url.isEmpty else { return nil }
                return ScannedThread(
                    title: String((item["title"] as? String ?? "").prefix(120)),
                    urlString: url
                )
            }
        }
        return scan
    }

    struct CurrentPageInfo {
        var title: String = ""
        var urlString: String = ""
        var selectedText: String = ""
    }

    func currentPageInfo(accountID: UUID) async -> CurrentPageInfo {
        guard let webView = webViews[accountID] else { return CurrentPageInfo() }
        var info = CurrentPageInfo(
            title: webView.title ?? "",
            urlString: webView.url?.absoluteString ?? "",
            selectedText: ""
        )
        if let raw = try? await webView.evaluateJavaScript(
               InjectedScripts.currentPageInfoScript
           ),
           let json = raw as? String,
           let data = json.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            info.title = String((object["title"] as? String ?? info.title).prefix(200))
            info.urlString = String((object["url"] as? String ?? info.urlString).prefix(2048))
            info.selectedText = String((object["selectedText"] as? String ?? "").prefix(8000))
        }
        return info
    }

    /// Fills the account page composer without sending. Retries briefly
    /// while the page is still loading/hydrating.
    func fillComposer(accountID: UUID, text: String) async -> Bool {
        guard let webView = webViews[accountID] else { return false }
        for attempt in 0..<12 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            if let raw = try? await webView.evaluateJavaScript(
                   InjectedScripts.fillComposerScript(text: text)
               ),
               (raw as? String) == "filled" {
                return true
            }
        }
        return false
    }

    /// Feeds a file into the account page as a composer attachment via
    /// chunked base64 + DataTransfer (see InjectedScripts). Retries
    /// the assemble step briefly while the page hydrates; chunks are
    /// re-sent if a navigation wiped them. Never sends the message.
    /// Returns the script's verdict: "input"/"drop"/"paste" on a
    /// claimed success, nil when the page would not take the file.
    func feedFile(
        accountID: UUID,
        fileName: String,
        mimeType: String,
        data: Data
    ) async -> String? {
        guard let webView = webViews[accountID],
              Int64(data.count) <= SharedSpaceStore.maxFeedSize else {
            return nil
        }
        // Raw chunk size is a multiple of 3 so base64 chunks join
        // without padding in the middle.
        let chunkSize = 384 * 1024
        for round in 0..<3 {
            if round > 0 {
                try? await Task.sleep(nanoseconds: 900_000_000)
            }
            guard webViews[accountID] === webView,
                  let host = webView.url?.host,
                  URLPolicy.isMuseHost(host) else {
                continue
            }
            let began = try? await webView.evaluateJavaScript(
                InjectedScripts.feedBeginScript
            )
            guard (began as? String) == "ready" else { continue }
            var sent = true
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                let chunk = data.subdata(in: offset..<end)
                let result = try? await webView.evaluateJavaScript(
                    InjectedScripts.feedAppendScript(
                        base64Chunk: chunk.base64EncodedString()
                    )
                )
                if (result as? String) != "ok" {
                    sent = false
                    break
                }
                offset = end
            }
            guard sent else { continue }
            for attempt in 0..<6 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                }
                guard webViews[accountID] === webView else { break }
                let verdict = try? await webView.evaluateJavaScript(
                    InjectedScripts.feedAssembleScript(
                        fileName: fileName,
                        mimeType: mimeType
                    )
                )
                if let verdict = verdict as? String,
                   ["input", "drop", "paste"].contains(verdict) {
                    return verdict
                }
                // "notfound" may just mean the upload control has not
                // rendered yet; chunks stay in the page for the retry
                // unless a navigation cleared them (then re-send).
                let alive = try? await webView.evaluateJavaScript(
                    "window.__museFeedChunks ? window.__museFeedChunks.length : -1"
                )
                if (alive as? NSNumber)?.intValue ?? -1 <= 0 {
                    break
                }
            }
        }
        _ = try? await webView.evaluateJavaScript(InjectedScripts.feedCleanupScript)
        return nil
    }

    // MARK: - Workflow dispatch (MainActor only, like everything here)

    struct WorkflowPageSnapshot {
        var status: AccountTaskStatus = .unknown
        var assistantText: String = ""
        var assistantCount: Int = 0
        var lastCodeText: String = ""
        var composerLength: Int = 0
        var urlString: String = ""
    }

    enum WorkflowSendOutcome: Equatable {
        case sent
        /// Composer holds an unrelated user draft; nothing was sent.
        case composerDraft
        case notActivated
        case notMusePage
        case composerNotFound
        case sendNotConfirmed
    }

    /// Installs the task probe (idempotent) and reads one workflow
    /// snapshot. Returns nil when the account has no live web view.
    func workflowSnapshot(accountID: UUID) async -> WorkflowPageSnapshot? {
        guard let webView = webViews[accountID] else { return nil }
        _ = try? await webView.evaluateJavaScript(InjectedScripts.taskProbeStartScript)
        guard webViews[accountID] === webView,
              let raw = try? await webView.evaluateJavaScript(
                  InjectedScripts.workflowSnapshotScript
              ),
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return WorkflowPageSnapshot(urlString: webView.url?.absoluteString ?? "")
        }
        var snapshot = WorkflowPageSnapshot()
        snapshot.status = AccountTaskStatus(rawValue: object["status"] as? String ?? "")
            ?? .unknown
        snapshot.assistantText = String((object["assistantText"] as? String ?? "").prefix(80_000))
        snapshot.assistantCount = (object["assistantCount"] as? NSNumber)?.intValue ?? 0
        snapshot.lastCodeText = String((object["lastCodeText"] as? String ?? "").prefix(80_000))
        snapshot.composerLength = (object["composerLength"] as? NSNumber)?.intValue ?? 0
        snapshot.urlString = String((object["url"] as? String ?? "").prefix(2_048))
        return snapshot
    }

    /// Fills the composer with exactly `text` and clicks send, then
    /// verifies the send took effect (composer cleared, activity
    /// started, or a new message appeared). Retries the fill/click
    /// briefly while the page hydrates. Never destroys a user draft.
    func workflowSend(accountID: UUID, text: String) async -> WorkflowSendOutcome {
        guard let webView = webViews[accountID] else { return .notActivated }
        guard let host = webView.url?.host, URLPolicy.isMuseHost(host) else {
            return .notMusePage
        }
        let baseline = await workflowSnapshot(accountID: accountID)
        var filled = false
        for attempt in 0..<14 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            guard webViews[accountID] === webView else { return .notActivated }
            let raw = try? await webView.evaluateJavaScript(
                InjectedScripts.workflowFillScript(text: text)
            )
            switch raw as? String {
            case "filled":
                filled = true
            case "draft":
                return .composerDraft
            default:
                continue
            }
            break
        }
        guard filled else { return .composerNotFound }

        var clicked = false
        for attempt in 0..<16 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard webViews[accountID] === webView else { return .notActivated }
            let raw = try? await webView.evaluateJavaScript(
                InjectedScripts.workflowSendScript
            )
            if (raw as? String) == "clicked" {
                clicked = true
                break
            }
        }
        guard clicked else { return .sendNotConfirmed }

        // Verify: composer cleared, probe running, or message count grew.
        for _ in 0..<24 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard webViews[accountID] === webView else { return .notActivated }
            guard let snapshot = await workflowSnapshot(accountID: accountID) else {
                continue
            }
            if snapshot.composerLength == 0
                || snapshot.status == .running
                || snapshot.status == .waitingApproval
                || snapshot.assistantCount > (baseline?.assistantCount ?? 0) {
                return .sent
            }
        }
        return .sendNotConfirmed
    }

    func load(accountID: UUID, url: URL) {
        loadGenerations[accountID] = (loadGenerations[accountID] ?? 0) + 1
        webViews[accountID]?.load(URLRequest(url: url))
    }

    // MARK: - Identity probe

    /// Rate limiting: while no identity is known, probe at most once
    /// per 20s per account (page finishes can burst during sign-in
    /// redirects); once known, probe once per app launch so a changed
    /// sign-in inside the same profile is picked up next launch.
    private var identityLastProbeAt: [UUID: Date] = [:]
    private var identityProbedThisLaunch: Set<UUID> = []
    private var identityProbeInFlight: Set<UUID> = []

    /// Runs the identity probe in the account's page and returns the
    /// validated email/phone, or nil. MainActor throughout: the web
    /// view is only ever touched here.
    func probeIdentity(accountID: UUID, alreadyKnown: Bool) async -> String? {
        guard let webView = webViews[accountID],
              !identityProbeInFlight.contains(accountID) else {
            return nil
        }
        if alreadyKnown, identityProbedThisLaunch.contains(accountID) {
            return nil
        }
        if let last = identityLastProbeAt[accountID],
           Date().timeIntervalSince(last) < 20 {
            return nil
        }
        identityLastProbeAt[accountID] = Date()
        identityProbeInFlight.insert(accountID)
        defer { identityProbeInFlight.remove(accountID) }

        // Let the page hydrate account UI before reading it.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard webViews[accountID] === webView,
              let host = webView.url?.host,
              URLPolicy.isMuseHost(host) else {
            return nil
        }
        guard let raw = try? await webView.evaluateJavaScript(
                  InjectedScripts.identityProbeScript
              ),
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let identity = object["identity"] as? String,
              Self.isPlausibleIdentity(identity) else {
            return nil
        }
        identityProbedThisLaunch.insert(accountID)
        return identity.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Native-side sanity check so a misbehaving page can never write
    /// arbitrary text into the account record.
    private static func isPlausibleIdentity(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 5, text.count <= 128,
              text.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              text.rangeOfCharacter(from: .controlCharacters) == nil else {
            return false
        }
        if text.contains("@") {
            let parts = text.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty,
                  parts[1].contains("."),
                  !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else {
                return false
            }
            return true
        }
        let digits = text.filter { $0.isNumber }
        return digits.count >= 7 && digits.count <= 15
            && text.allSatisfy { $0.isNumber || $0 == "+" }
    }
}
