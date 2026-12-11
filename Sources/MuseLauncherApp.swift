import SwiftUI

@main
struct MuseLauncherApp: App {
    @StateObject private var accountStore = AccountStore()
    @StateObject private var webViewStore = WebViewStore()

    var body: some Scene {
        WindowGroup {
            ContentView(accountStore: accountStore, webViewStore: webViewStore)
        }
    }
}
