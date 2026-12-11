import Combine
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
    /// Called after a page finishes loading (login-state refresh etc.).
    var onPageFinished: ((UUID) -> Void)?

    static let homeURL = URLPolicy.homeURL
    static let safariUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"

    func webView(for account: Account) -> WKWebView {
        if let existingWebView = webViews[account.id] {
            return existingWebView
        }

        let configuration = WKWebViewConfiguration()
        // iOS 17+ persistent, per-account website data store. Cookies,
        // local storage, IndexedDB and cache are isolated by account UUID.
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: account.id)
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
        Task { @MainActor in
            let cleared = await CredentialService.applyPendingCookies(for: accountID)
            if cleared {
                webView.load(URLRequest(url: Self.homeURL))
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
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.removeFromSuperview()
        }
        delegates.removeValue(forKey: accountID)
        navigationStates.removeValue(forKey: accountID)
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
}
