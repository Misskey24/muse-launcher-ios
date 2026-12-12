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

    enum IdentityProbeOutcome: Equatable {
        case detected(String)
        /// Signed in (or session state unknown) but no source matched.
        case notDetected
        case notLoggedIn
        /// No live muse.ai page to probe (not activated / still loading).
        case pageNotReady
        case busy
        case rateLimited
    }

    /// Rate limiting: while no identity is known, probe at most once
    /// per 15s per account (page finishes can burst during sign-in
    /// redirects); once known, probe once per app launch so a changed
    /// sign-in inside the same profile is picked up next launch.
    /// The fetch-endpoint, settings-page, IndexedDB, and hidden
    /// Meta-account fallback rounds additionally run at most once
    /// per launch unless forced from the edit sheet. Landing on a
    /// Meta page bypasses the 15s limit once per launch so
    /// navigation there always triggers the deep scan.
    private var identityLastProbeAt: [UUID: Date] = [:]
    private var identityProbedThisLaunch: Set<UUID> = []
    private var identityFetchDoneThisLaunch: Set<UUID> = []
    private var identitySettingsDoneThisLaunch: Set<UUID> = []
    private var identityIndexedDBDoneThisLaunch: Set<UUID> = []
    private var identityMetaPageProbedThisLaunch: Set<UUID> = []
    private var identityMetaFallbackDoneThisLaunch: Set<UUID> = []
    private var identityMetaFallbackResults: [UUID: String] = [:]
    private var identityProbeInFlight: Set<UUID> = []

    /// Detects the signed-in email/phone. On a Meta page (any
    /// *.meta.com subdomain; where the email is actually
    /// displayed, verified on device) the deep scan runs directly
    /// and the page host+path is remembered for the fallback. On muse.ai, sources in order:
    /// 1) native cookie scan (JWT payload / plain identity cookie),
    /// 2) same-origin session/account endpoints fetched in page
    ///    context (JSON responses only), 3) settings/account pages
    ///    fetched in page context and scanned like page source,
    /// 4) RSC flight payload / page-source scan (script tags +
    ///    HTML, identity key hint required), 5) IndexedDB sampling
    ///    (identity-shaped keys only), 6) page script (embedded
    ///    JSON, full web-storage scan, account-area DOM, unique
    ///    full-page DOM value), 7) hidden same-data-store web view
    ///    loading Meta Accounts Center candidates and deep-scanning
    ///    them (DOM + script/HTML source, polled), once per launch.
    /// MainActor throughout: web views and cookie stores are only
    /// ever touched here. `force` is the edit sheet's manual
    /// re-detect: it bypasses rate limits but not the in-flight guard.
    func probeIdentity(accountID: UUID, alreadyKnown: Bool,
                       force: Bool = false) async -> IdentityProbeOutcome {
        guard !identityProbeInFlight.contains(accountID) else {
            return .busy
        }
        // Landing on a Meta account page always gets one DOM scan
        // per launch, even inside the normal rate-limit window:
        // navigation there is exactly when the email is on screen.
        let currentHost = webViews[accountID]?.url?.host
        let onMetaAccountPage = URLPolicy.isMetaIdentityHost(currentHost)
        let metaPageBypass = onMetaAccountPage
            && !identityMetaPageProbedThisLaunch.contains(accountID)
        if !force {
            if alreadyKnown, identityProbedThisLaunch.contains(accountID),
               !metaPageBypass {
                return .rateLimited
            }
            if let last = identityLastProbeAt[accountID],
               Date().timeIntervalSince(last) < 15, !metaPageBypass {
                return .rateLimited
            }
        }
        identityLastProbeAt[accountID] = Date()
        identityProbeInFlight.insert(accountID)
        defer { identityProbeInFlight.remove(accountID) }

        let cookies = await CookieService.allCookies(for: accountID)
        let loginState = CookieService.loginState(from: cookies)

        // 1) Cookies (JWT payload / plain value), no page needed.
        // Gated on a live muse.ai session so a stale cookie from a
        // previous sign-in is never adopted.
        if loginState != .loggedOut,
           let identity = CookieService.identity(from: cookies) {
            identityProbedThisLaunch.insert(accountID)
            return .detected(identity)
        }

        guard let webView = webViews[accountID] else {
            return .pageNotReady
        }
        // Let the page hydrate account UI before reading it. Manual
        // re-detect skips the wait; the user is watching a spinner.
        if !force {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        guard webViews[accountID] === webView,
              let host = webView.url?.host else {
            return .pageNotReady
        }

        // Meta page (any *.meta.com subdomain, incl. auth.meta.com
        // where the account page was seen on device): the email is
        // displayed there, so the deep scan (visible DOM + HTML +
        // script source, relaxed account-page adoption) is the
        // route — regardless of muse.ai session state, and manual
        // re-detect works there too. Polled a few times because
        // hydration can lag the navigation-finish trigger.
        if URLPolicy.isMetaIdentityHost(host) {
            identityMetaPageProbedThisLaunch.insert(accountID)
            for attempt in 0..<4 {
                if attempt > 0 {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    guard webViews[accountID] === webView,
                          URLPolicy.isMetaIdentityHost(webView.url?.host)
                    else { break }
                }
                let scan = await runMetaDeepScan(webView: webView)
                if let identity = scan.identity {
                    // Remember where the email was actually seen
                    // (host + path only) so the hidden fallback can
                    // go straight there next time.
                    rememberMetaIdentityLocation(
                        accountID: accountID, url: webView.url
                    )
                    identityProbedThisLaunch.insert(accountID)
                    return .detected(identity)
                }
            }
            if alreadyKnown {
                identityProbedThisLaunch.insert(accountID)
            }
            return .notDetected
        }

        guard loginState != .loggedOut else {
            return .notLoggedIn
        }
        guard URLPolicy.isMuseHost(host) else {
            return .pageNotReady
        }

        // 2) Session/account endpoints in page context.
        if force || !identityFetchDoneThisLaunch.contains(accountID) {
            identityFetchDoneThisLaunch.insert(accountID)
            if let identity = await runIdentityScript(
                InjectedScripts.identityFetchProbeScript,
                webView: webView, accountID: accountID, asyncBody: true
            ) {
                identityProbedThisLaunch.insert(accountID)
                return .detected(identity)
            }
        }

        // 3) Settings/account pages fetched in page context: the
        // home page exposes no identity anywhere (verified on
        // device), but a settings document usually names it.
        guard webViews[accountID] === webView,
              let host = webView.url?.host,
              URLPolicy.isMuseHost(host) else {
            return .pageNotReady
        }
        if force || !identitySettingsDoneThisLaunch.contains(accountID) {
            identitySettingsDoneThisLaunch.insert(accountID)
            if let identity = await runIdentityScript(
                InjectedScripts.identitySettingsProbeScript,
                webView: webView, accountID: accountID, asyncBody: true
            ) {
                identityProbedThisLaunch.insert(accountID)
                return .detected(identity)
            }
        }

        // 4) RSC flight payload / page source: the signed-in user
        // object often rides in __next_f script chunks even when
        // storage and visible DOM never expose it.
        guard webViews[accountID] === webView,
              let host = webView.url?.host,
              URLPolicy.isMuseHost(host) else {
            return .pageNotReady
        }
        if let identity = await runIdentityScript(
            InjectedScripts.identityRSCProbeScript,
            webView: webView, accountID: accountID, asyncBody: false
        ) {
            identityProbedThisLaunch.insert(accountID)
            return .detected(identity)
        }

        // 5) IndexedDB sampling: account records may live there
        // even when storage is empty. Identity-shaped keys only,
        // conversation-shaped stores skipped, once per launch.
        guard webViews[accountID] === webView,
              let host = webView.url?.host,
              URLPolicy.isMuseHost(host) else {
            return .pageNotReady
        }
        if force || !identityIndexedDBDoneThisLaunch.contains(accountID) {
            identityIndexedDBDoneThisLaunch.insert(accountID)
            if let identity = await runIdentityScript(
                InjectedScripts.identityIndexedDBProbeScript,
                webView: webView, accountID: accountID, asyncBody: true
            ) {
                identityProbedThisLaunch.insert(accountID)
                return .detected(identity)
            }
        }

        // 6) Page script: embedded JSON, storage, DOM.
        guard webViews[accountID] === webView,
              let host = webView.url?.host,
              URLPolicy.isMuseHost(host) else {
            return .pageNotReady
        }
        if let identity = await runIdentityScript(
            InjectedScripts.identityProbeScript,
            webView: webView, accountID: accountID, asyncBody: false
        ) {
            identityProbedThisLaunch.insert(accountID)
            return .detected(identity)
        }

        // 7) Hidden Meta Accounts Center fallback: every muse.ai
        // route missed while signed in, and the email is known to
        // live on the Meta account page. Once per launch unless
        // forced; never disturbs the visible page.
        if force || !identityMetaFallbackDoneThisLaunch.contains(accountID) {
            identityMetaFallbackDoneThisLaunch.insert(accountID)
            if let identity = await hiddenMetaAccountIdentity(
                accountID: accountID, sourceWebView: webView
            ) {
                identityProbedThisLaunch.insert(accountID)
                return .detected(identity)
            }
        }
        if alreadyKnown {
            identityProbedThisLaunch.insert(accountID)
        }
        return .notDetected
    }

    /// Loads Meta Accounts Center candidates in a hidden web view
    /// sharing the account's exact data store (so it carries the
    /// same sign-in state and proxy configuration) and deep-scans
    /// each for the account email/phone: visible DOM plus script
    /// text and whole HTML, polled every 1.5s for up to 15s per
    /// candidate because hydration can lag the load event well
    /// past a brief rescan (verified on device: the plain DOM
    /// scan missed on the locale-redirected accounts-center page
    /// where the email is displayed). If a landing page shows
    /// only entry cards, one cautious account-entry click is
    /// attempted mid-poll. MainActor throughout, overall
    /// time-boxed, silent on failure; the hidden web view is
    /// always torn down. Records a structural result line for the
    /// diagnostic report (candidate label, poll count, final HTML
    /// size, source email-hit count, click attempt, final
    /// host/path only — no query, no page text).
    private func hiddenMetaAccountIdentity(
        accountID: UUID, sourceWebView: WKWebView
    ) async -> String? {
        // The remembered page where the email was actually seen
        // (recorded when the user opened it manually) goes first,
        // so one manual visit makes later fallbacks go straight
        // there. Then meta.com candidates (they carry the Meta
        // sign-in), including auth.meta.com account paths — the
        // account page was seen under that host on device, exact
        // path unknown. accountscenter.facebook.com last — on
        // device it bounced to the Facebook login page, so it only
        // helps profiles that also hold a Facebook session. Locale
        // redirects (/sg/accountscenter, /en-gb/account) are
        // followed as-is.
        var candidateStrings = [
            "https://accountscenter.meta.com/",
            "https://www.meta.com/accountscenter/",
            "https://auth.meta.com/account",
            "https://auth.meta.com/accountscenter",
            "https://www.meta.com/account/",
            "https://accountscenter.facebook.com/",
        ]
        if let remembered = rememberedMetaIdentityURL(accountID: accountID) {
            candidateStrings.removeAll {
                URL(string: $0)?.absoluteString == remembered.absoluteString
            }
            candidateStrings.insert(remembered.absoluteString, at: 0)
        }
        let candidates = candidateStrings.compactMap { URL(string: $0) }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore =
            sourceWebView.configuration.websiteDataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let hidden = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            configuration: configuration
        )
        hidden.customUserAgent = Self.safariUserAgent
        hidden.isHidden = true
        defer {
            hidden.stopLoading()
            hidden.navigationDelegate = nil
            hidden.uiDelegate = nil
            hidden.removeFromSuperview()
        }

        let deadline = Date().addingTimeInterval(50)
        var attempts: [String] = []
        for candidate in candidates {
            let label = (candidate.host ?? "?") + candidate.path
            if Date() > deadline {
                attempts.append("\(label):timeout")
                break
            }
            hidden.load(URLRequest(url: candidate))
            // Wait for the load (and any redirect chain) to settle,
            // then poll anyway: a still-loading page may already
            // hold the email in source, and polling covers the rest.
            let loadDeadline = min(
                Date().addingTimeInterval(7), deadline
            )
            while Date() < loadDeadline {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if !hidden.isLoading, hidden.url != nil {
                    break
                }
            }
            guard URLPolicy.isMetaIdentityHost(hidden.url?.host) else {
                let finalHost = hidden.url?.host ?? "?"
                let finalPath = hidden.url?.path ?? ""
                attempts.append(
                    "\(label):miss polls=0 html=0B emailHits=0 "
                        + "clicked=no final=\(finalHost)\(finalPath)"
                )
                continue
            }
            // Poll the deep scan every 1.5s for up to 15s.
            let pollDeadline = min(
                Date().addingTimeInterval(15), deadline
            )
            var polls = 0
            var htmlSize = 0
            var emailHits = 0
            var clicked = false
            var identity: String?
            while true {
                guard URLPolicy.isMetaIdentityHost(
                    hidden.url?.host
                ) else { break }
                polls += 1
                let scan = await runMetaDeepScan(webView: hidden)
                htmlSize = scan.htmlSize
                emailHits = scan.emailHits
                if let found = scan.identity {
                    identity = found
                    break
                }
                if Date() >= pollDeadline { break }
                // Landing page may be entry cards only: after a
                // few misses, open the obvious account entry once
                // and keep polling on the page it leads to.
                if !clicked, polls >= 3 {
                    clicked = await runMetaEntryClick(webView: hidden)
                    if clicked {
                        let settleDeadline = min(
                            Date().addingTimeInterval(3), pollDeadline
                        )
                        while Date() < settleDeadline, hidden.isLoading {
                            try? await Task.sleep(
                                nanoseconds: 300_000_000
                            )
                        }
                        if Date() >= pollDeadline { break }
                        continue
                    }
                }
                let remaining = pollDeadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                try? await Task.sleep(
                    nanoseconds: UInt64(min(1.5, remaining) * 1_000_000_000)
                )
            }
            let finalHost = hidden.url?.host ?? "?"
            let finalPath = hidden.url?.path ?? ""
            let detail = "polls=\(polls) html=\(htmlSize)B "
                + "emailHits=\(emailHits) "
                + "clicked=\(clicked ? "yes" : "no") "
                + "final=\(finalHost)\(finalPath)"
            if let identity {
                rememberMetaIdentityLocation(
                    accountID: accountID, url: hidden.url
                )
                attempts.append("\(label):hit \(identity) \(detail)")
                identityMetaFallbackResults[accountID] =
                    attempts.joined(separator: "; ")
                return identity
            }
            attempts.append("\(label):miss \(detail)")
        }
        identityMetaFallbackResults[accountID] =
            attempts.isEmpty ? "not-run" : attempts.joined(separator: "; ")
        return nil
    }

    /// One deep Meta scan in the hidden web view; identity is
    /// validated natively, stats feed the diagnostic line even on
    /// a miss.
    private func runMetaDeepScan(
        webView: WKWebView
    ) async -> (
        identity: String?, htmlSize: Int, emailHits: Int,
        candidateValues: [String]
    ) {
        let raw = try? await webView.evaluateJavaScript(
            InjectedScripts.identityMetaAccountDeepProbeScript
        )
        guard let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return (nil, 0, 0, [])
        }
        let htmlSize = (object["htmlSize"] as? NSNumber)?.intValue ?? 0
        let emailHits = (object["emailHits"] as? NSNumber)?.intValue ?? 0
        let identity = (object["identity"] as? String)
            .flatMap { CookieService.cleanedIdentity($0) }
        let candidateValues = (object["candidateValues"] as? [Any] ?? [])
            .compactMap { $0 as? String }
        return (identity, htmlSize, emailHits, candidateValues)
    }

    // MARK: - Remembered Meta identity page

    /// Last Meta page (host + path only, never query/fragment)
    /// where this account's email was actually seen, so the hidden
    /// fallback can go straight there. Local hint only, stored per
    /// account in UserDefaults; not part of accounts.json or any
    /// export.
    private func metaIdentityLocationKey(_ accountID: UUID) -> String {
        "identity.metaLocation.\(accountID.uuidString)"
    }

    private func rememberMetaIdentityLocation(
        accountID: UUID, url: URL?
    ) {
        guard let url, let host = url.host?.lowercased(),
              URLPolicy.isMetaIdentityHost(host) else { return }
        let path = url.path.isEmpty ? "/" : url.path
        guard path.hasPrefix("/"), path.count <= 512 else { return }
        UserDefaults.standard.set(
            ["host": host, "path": path],
            forKey: metaIdentityLocationKey(accountID)
        )
    }

    private func rememberedMetaIdentityURL(accountID: UUID) -> URL? {
        guard let stored = UserDefaults.standard.dictionary(
                  forKey: metaIdentityLocationKey(accountID)
              ),
              let host = stored["host"] as? String,
              let path = stored["path"] as? String,
              URLPolicy.isMetaIdentityHost(host),
              path.hasPrefix("/"), path.count <= 512,
              !path.contains("?"), !path.contains("#") else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        return components.url
    }

    /// One cautious account-entry click in the hidden Meta page.
    private func runMetaEntryClick(webView: WKWebView) async -> Bool {
        let raw = try? await webView.evaluateJavaScript(
            InjectedScripts.identityMetaAccountEntryClickScript
        )
        guard let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any] else {
            return false
        }
        return (object["clicked"] as? Bool) == true
    }

    /// Evaluates one identity probe script and validates the result
    /// natively before it can reach the account record.
    private func runIdentityScript(_ script: String, webView: WKWebView,
                                   accountID: UUID,
                                   asyncBody: Bool,
                                   requireLiveWebView: Bool = true) async -> String? {
        let raw: Any?
        if asyncBody {
            raw = try? await webView.callAsyncJavaScript(
                script, arguments: [:], in: nil, contentWorld: .page
            )
        } else {
            raw = try? await webView.evaluateJavaScript(script)
        }
        // The hidden Meta fallback web view is not the live one;
        // every other route must still be on the account's page.
        guard !requireLiveWebView || webViews[accountID] === webView,
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let identity = object["identity"] as? String,
              let cleaned = CookieService.cleanedIdentity(identity) else {
            return nil
        }
        return cleaned
    }

    // MARK: - Identity diagnostics

    /// Builds a plain-text structural report for when detection
    /// still fails, so the user can copy it back for calibration.
    /// Contains current host + whether it is a Meta account page,
    /// page path, login state, muse.ai cookie names, storage key
    /// names + value lengths, endpoint status codes + content
    /// types + top-level field names, settings-page
    /// status/size/hit counts, IndexedDB database/store names +
    /// sampled counts, script/HTML hit counts with nearby key
    /// hints, DOM candidate areas, the hidden Meta fallback
    /// result, and per-route outcomes.
    /// Email/phone candidates are included (the user's own);
    /// cookie values, tokens, passwords and conversation text
    /// never are. Manual trigger only, no rate limit; returns nil
    /// while a probe is already in flight for this account.
    func identityDiagnosticReport(accountID: UUID) async -> String? {
        guard !identityProbeInFlight.contains(accountID) else {
            return nil
        }
        identityProbeInFlight.insert(accountID)
        defer { identityProbeInFlight.remove(accountID) }

        let cookies = await CookieService.allCookies(for: accountID)
        let login = CookieService.loginState(from: cookies)
        let cookieIdentity = CookieService.identity(from: cookies)
        let cookieNames = Array(Set(
            cookies
                .filter { CookieService.isMuseCookieDomain($0.domain) }
                .map(\.name)
        )).sorted()

        var page: [String: Any] = [:]
        var pageNote = "no live web view"
        if let webView = webViews[accountID] {
            if let host = webView.url?.host,
               URLPolicy.isMuseHost(host)
                || URLPolicy.isMetaIdentityHost(host) {
                let raw = try? await webView.callAsyncJavaScript(
                    InjectedScripts.identityDiagnosticScript,
                    arguments: [:], in: nil, contentWorld: .page
                )
                if webViews[accountID] === webView,
                   let json = raw as? String,
                   let data = json.data(using: .utf8),
                   let object = try? JSONSerialization.jsonObject(
                       with: data
                   ) as? [String: Any] {
                    page = object
                    pageNote = "ok"
                } else {
                    pageNote = "diagnostic script returned nothing"
                }
            } else {
                pageNote = "current page is not muse.ai or a Meta page"
            }
        }

        // Current page on a Meta host: deep-scan it directly
        // (visible DOM + HTML + script source) and report the
        // candidates, since that is where the email is displayed
        // and the structural script alone may not surface it.
        var currentDeepIdentity: String?
        var currentDeepEmailHits = 0
        var currentDeepCandidates: [String] = []
        var currentDeepRan = false
        if let webView = webViews[accountID],
           URLPolicy.isMetaIdentityHost(webView.url?.host) {
            let scan = await runMetaDeepScan(webView: webView)
            currentDeepRan = true
            currentDeepIdentity = scan.identity
            currentDeepEmailHits = scan.emailHits
            currentDeepCandidates = scan.candidateValues
            if scan.identity != nil {
                rememberMetaIdentityLocation(
                    accountID: accountID, url: webView.url
                )
            }
        }

        // Hidden Meta fallback: run it for the report when signed
        // in on muse.ai, it has not run this launch, and no page
        // route above produced an identity. The result line is
        // reported either way (stored from an earlier probe).
        var metaFallbackIdentity: String?
        if login != .loggedOut,
           !identityMetaFallbackDoneThisLaunch.contains(accountID),
           let webView = webViews[accountID],
           URLPolicy.isMuseHost(webView.url?.host),
           cookieIdentity == nil,
           diagString(page, "settingsIdentity") == nil,
           diagString(page, "embeddedIdentity") == nil,
           diagString(page, "storageIdentity") == nil,
           diagString(diagDict(page, "indexedDB"), "identity") == nil,
           !diagArray(page, "endpoints").contains(where: {
               diagString($0 as? [String: Any] ?? [:], "identity") != nil
           }) {
            identityMetaFallbackDoneThisLaunch.insert(accountID)
            metaFallbackIdentity = await hiddenMetaAccountIdentity(
                accountID: accountID, sourceWebView: webView
            )
        }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"]
            as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"]
            as? String ?? "?"
        let formatter = ISO8601DateFormatter()
        var lines: [String] = []
        lines.append("Muse Launcher identity diagnostics")
        lines.append("App: \(version) (\(build))  Date: \(formatter.string(from: Date()))")
        // Host + path from the live URL (never query), so the
        // report names the exact page even when no script ran.
        let currentURL = webViews[accountID]?.url
        let host = currentURL?.host ?? diagString(page, "host") ?? "muse.ai"
        let livePath = currentURL?.path ?? ""
        let path = livePath.isEmpty
            ? (diagString(page, "path") ?? "(unknown)")
            : livePath
        lines.append("Page: \(host)\(path)  (\(pageNote))")
        let isAccountCenter = (page["isMetaAccountCenter"] as? Bool) == true
            || URLPolicy.isMetaIdentityHost(currentURL?.host)
        lines.append(
            "Current: \(host)\(path)"
                + " accountCenter=\(isAccountCenter ? "yes" : "no")"
        )
        lines.append("Login state: \(login)")
        lines.append(
            "Cookies (muse.ai, names only): "
                + (cookieNames.isEmpty ? "(none)" : cookieNames.joined(separator: ", "))
        )
        lines.append("Cookie route: \(cookieIdentity.map { "hit \($0)" } ?? "miss")")

        // Endpoints: status + top-level field names, never values.
        var apiIdentity: String?
        lines.append("Endpoints:")
        let endpoints = diagArray(page, "endpoints")
        if endpoints.isEmpty {
            lines.append("  (not run)")
        }
        for entry in endpoints {
            guard let item = entry as? [String: Any] else { continue }
            let endpointPath = diagString(item, "path") ?? "?"
            let status = diagInt(item, "status") ?? 0
            let type = diagString(item, "type") ?? "none"
            let keys = diagStringArray(item, "keys")
            let identity = diagString(item, "identity")
            if apiIdentity == nil { apiIdentity = identity }
            lines.append(
                "  \(endpointPath) -> \(status) type=\(type)"
                    + " keys=[\(keys.joined(separator: ","))]"
                    + " identity=\(identity ?? "-")"
            )
        }

        // Settings/account pages fetched in page context.
        let settingsIdentity = diagString(page, "settingsIdentity")
        var settingsCandidateCount = 0
        lines.append("Settings pages:")
        let settingsPages = diagArray(page, "settingsPages")
        if settingsPages.isEmpty {
            lines.append("  (not run)")
        }
        for entry in settingsPages {
            guard let item = entry as? [String: Any] else { continue }
            let pagePath = diagString(item, "path") ?? "?"
            let status = diagInt(item, "status") ?? 0
            let type = diagString(item, "type") ?? "none"
            let candidates = diagCandidates(item)
            settingsCandidateCount += candidates.count
            var line = "  \(pagePath) -> \(status) type=\(type)"
                + " size=\(diagInt(item, "size") ?? 0)B"
                + " emailHits=\(diagInt(item, "emailHits") ?? 0)"
                + " phoneHits=\(diagInt(item, "phoneHits") ?? 0)"
                + " hints=[\(diagStringArray(item, "hints").joined(separator: ","))]"
                + " candidates=\(formatCandidates(candidates))"
            if let finalPath = diagString(item, "finalPath"),
               finalPath != pagePath {
                line += " final=\(finalPath)"
            }
            if let skipped = diagString(item, "skipped") {
                line += " skipped=\(skipped)"
            }
            lines.append(line)
        }

        // Script tags / RSC flight payload.
        let scripts = diagDict(page, "scripts")
        let scriptCandidates = diagCandidates(scripts)
        lines.append(
            "Scripts: count=\(diagInt(scripts, "count") ?? 0)"
                + " total=\(diagInt(scripts, "total") ?? 0)B"
                + " __next_f=\((scripts["hasNextF"] as? Bool) == true ? "yes" : "no")"
                + " emailHits=\(diagInt(scripts, "emailHits") ?? 0)"
                + " phoneHits=\(diagInt(scripts, "phoneHits") ?? 0)"
                + " hints=[\(diagStringArray(scripts, "hints").joined(separator: ","))]"
        )
        lines.append("Script candidates: \(formatCandidates(scriptCandidates))")

        let html = diagDict(page, "html")
        let htmlCandidates = diagCandidates(html)
        lines.append(
            "HTML: size=\(diagInt(html, "size") ?? 0)B"
                + " emailHits=\(diagInt(html, "emailHits") ?? 0)"
                + " phoneHits=\(diagInt(html, "phoneHits") ?? 0)"
        )
        lines.append("HTML candidates: \(formatCandidates(htmlCandidates))")

        let embeddedIdentity = diagString(page, "embeddedIdentity")
        lines.append("Embedded JSON: \(embeddedIdentity.map { "hit \($0)" } ?? "miss")")

        lines.append("Storage local keys: \(formatStorageKeys(diagArray(page, "storageLocal")))")
        lines.append("Storage session keys: \(formatStorageKeys(diagArray(page, "storageSession")))")
        let storageIdentity = diagString(page, "storageIdentity")
        let storageCandidates = diagStringArray(page, "storageCandidates")
        lines.append(
            "Storage identity: \(storageIdentity.map { "hit \($0)" } ?? "miss")"
                + " candidates=[\(storageCandidates.joined(separator: ", "))]"
        )

        // IndexedDB structure + sampled identity.
        let indexedDB = diagDict(page, "indexedDB")
        let idbIdentity = diagString(indexedDB, "identity")
        lines.append(
            "IndexedDB: available=\((indexedDB["available"] as? Bool) == true ? "yes" : "no")"
                + " sampled=\(diagInt(indexedDB, "sampled") ?? 0)"
                + " identity=\(idbIdentity ?? "-")"
        )
        let idbDatabases = diagArray(indexedDB, "databases")
        if idbDatabases.isEmpty {
            lines.append("  (no databases)")
        }
        for entry in idbDatabases {
            guard let item = entry as? [String: Any] else { continue }
            let name = diagString(item, "name") ?? "?"
            let stores = diagStringArray(item, "stores")
            let skippedStores = diagStringArray(item, "skippedStores")
            var line = "  \(name) stores=[\(stores.joined(separator: ","))]"
                + " sampled=\(diagInt(item, "sampled") ?? 0)"
                + " identity=\(diagString(item, "identity") ?? "-")"
            if !skippedStores.isEmpty {
                line += " skipped=[\(skippedStores.joined(separator: ","))]"
            }
            lines.append(line)
        }

        let dom = diagDict(page, "dom")
        var domDescriptions: [String] = []
        for entry in diagArray(dom, "candidates") {
            guard let item = entry as? [String: Any],
                  let value = diagString(item, "v") else { continue }
            let area = diagString(item, "area") ?? "?"
            domDescriptions.append("\(value) @\(area)")
        }
        lines.append(
            "DOM candidates: "
                + (domDescriptions.isEmpty
                    ? "(none)" : domDescriptions.joined(separator: ", "))
        )

        if currentDeepRan {
            lines.append(
                "Current page deep scan: emailHits=\(currentDeepEmailHits)"
                    + " candidates=[\(currentDeepCandidates.joined(separator: ", "))]"
                    + " identity=\(currentDeepIdentity ?? "-")"
            )
        }

        lines.append(
            "Meta fallback (hidden web view): "
                + (identityMetaFallbackResults[accountID] ?? "not-run")
        )

        let rscHit = (scriptCandidates + htmlCandidates)
            .contains { $0.hint || $0.strong }
        let metaHit = metaFallbackIdentity != nil
            || currentDeepIdentity != nil
            || !currentDeepCandidates.isEmpty
            || (identityMetaFallbackResults[accountID]?.contains(":hit ") == true)
            || (isAccountCenter && !domDescriptions.isEmpty)
        lines.append(
            "Routes: cookie=\(cookieIdentity != nil ? "hit" : "miss")"
                + " api=\(apiIdentity != nil ? "hit" : "miss")"
                + " settings=\(settingsIdentity != nil ? "hit" : (settingsCandidateCount > 0 ? "candidate" : "miss"))"
                + " rsc=\(rscHit ? "candidate" : "miss")"
                + " idb=\(idbIdentity != nil ? "hit" : "miss")"
                + " embedded=\(embeddedIdentity != nil ? "hit" : "miss")"
                + " storage=\(storageIdentity != nil ? "hit" : "miss")"
                + " dom=\(domDescriptions.isEmpty ? "miss" : "candidate")"
                + " meta=\(metaHit ? "hit/candidate" : "miss")"
        )
        return lines.joined(separator: "\n")
    }

    private struct DiagCandidate {
        var value: String
        var hint: Bool
        var strong: Bool
    }

    private func diagCandidates(_ dict: [String: Any]) -> [DiagCandidate] {
        diagArray(dict, "candidates").compactMap { entry in
            guard let item = entry as? [String: Any],
                  let value = diagString(item, "v") else { return nil }
            return DiagCandidate(
                value: value,
                hint: (item["hint"] as? Bool) == true,
                strong: (item["strong"] as? Bool) == true
            )
        }
    }

    private func formatCandidates(_ candidates: [DiagCandidate]) -> String {
        if candidates.isEmpty { return "(none)" }
        return candidates.map { candidate in
            var flags: [String] = []
            if candidate.hint { flags.append("hint") }
            if candidate.strong { flags.append("strong-key") }
            return flags.isEmpty
                ? candidate.value
                : "\(candidate.value) (\(flags.joined(separator: ",")))"
        }.joined(separator: ", ")
    }

    private func formatStorageKeys(_ entries: [Any]) -> String {
        let parts: [String] = entries.compactMap { entry in
            guard let item = entry as? [String: Any],
                  let key = diagString(item, "k") else { return nil }
            return "\(key)(\(diagInt(item, "len") ?? 0))"
        }
        return parts.isEmpty ? "(none)" : parts.joined(separator: ", ")
    }

    private func diagString(_ dict: [String: Any], _ key: String) -> String? {
        guard let value = dict[key] as? String, !value.isEmpty else {
            return nil
        }
        return value
    }

    private func diagInt(_ dict: [String: Any], _ key: String) -> Int? {
        (dict[key] as? NSNumber)?.intValue
    }

    private func diagArray(_ dict: [String: Any], _ key: String) -> [Any] {
        dict[key] as? [Any] ?? []
    }

    private func diagDict(_ dict: [String: Any], _ key: String) -> [String: Any] {
        dict[key] as? [String: Any] ?? [:]
    }

    private func diagStringArray(_ dict: [String: Any], _ key: String) -> [String] {
        diagArray(dict, key).compactMap { $0 as? String }
    }
}
