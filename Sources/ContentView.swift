import SwiftUI

struct ContentView: View {
    @ObservedObject var accountStore: AccountStore
    @ObservedObject var webViewStore: WebViewStore

    @State private var activatedAccountIDs: Set<UUID>
    @State private var showingAddAccount = false
    @State private var newAccountName = ""
    @State private var showingRenameAccount = false
    @State private var renamingAccountID: UUID?
    @State private var renameText = ""
    @State private var showingDeleteConfirmation = false
    @State private var deletingAccount: Account?

    @Environment(\.openURL) private var openURL

    init(accountStore: AccountStore, webViewStore: WebViewStore) {
        _accountStore = ObservedObject(wrappedValue: accountStore)
        _webViewStore = ObservedObject(wrappedValue: webViewStore)
        _activatedAccountIDs = State(initialValue: [accountStore.selectedAccountID])
    }

    private var selectedAccount: Account {
        accountStore.selectedAccount
    }

    private var selectedNavigationState: BrowserNavigationState {
        webViewStore.navigationState(for: selectedAccount.id)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            webViewArea
            Divider()
            accountBar
        }
        .onChange(of: accountStore.selectedAccountID) { _, newAccountID in
            activatedAccountIDs.insert(newAccountID)
        }
        .alert("新增账号", isPresented: $showingAddAccount) {
            TextField("账号名称", text: $newAccountName)
            Button("取消", role: .cancel) {
                newAccountName = ""
            }
            Button("添加") {
                addAccount()
            }
        } message: {
            Text("新账号会使用独立的登录状态和网页数据。")
        }
        .alert("重命名账号", isPresented: $showingRenameAccount) {
            TextField("账号名称", text: $renameText)
            Button("取消", role: .cancel) {
                renamingAccountID = nil
                renameText = ""
            }
            Button("保存") {
                renameAccount()
            }
        }
        .confirmationDialog(
            "删除这个账号？",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let deletingAccount {
                    deleteAccount(deletingAccount)
                }
                deletingAccount = nil
            }
            Button("取消", role: .cancel) {
                deletingAccount = nil
            }
        } message: {
            Text("该账号的登录状态、Cookie 和网页数据都会被删除。")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 20) {
            Button(action: goBack) {
                Image(systemName: "chevron.left")
            }
            .disabled(!selectedNavigationState.canGoBack)
            .accessibilityLabel("后退")

            Button(action: goForward) {
                Image(systemName: "chevron.right")
            }
            .disabled(!selectedNavigationState.canGoForward)
            .accessibilityLabel("前进")

            Button(action: reload) {
                Image(systemName: "arrow.clockwise")
            }
            .accessibilityLabel("刷新")

            Spacer()

            Text(selectedAccount.name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)

            Spacer()

            Button(action: openInSafari) {
                Image(systemName: "safari")
            }
            .accessibilityLabel("在 Safari 打开")
        }
        .font(.body)
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            if selectedNavigationState.isLoading && selectedNavigationState.progress < 1 {
                ProgressView(value: selectedNavigationState.progress)
                    .progressViewStyle(.linear)
            }
        }
    }

    private var webViewArea: some View {
        ZStack {
            ForEach(accountStore.accounts.filter { activatedAccountIDs.contains($0.id) }) { account in
                BrowserWebView(webView: webViewStore.webView(for: account))
                    .opacity(account.id == accountStore.selectedAccountID ? 1 : 0)
                    .allowsHitTesting(account.id == accountStore.selectedAccountID)
                    .accessibilityHidden(account.id != accountStore.selectedAccountID)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var accountBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(accountStore.accounts) { account in
                    accountButton(for: account)
                }

                Button {
                    newAccountName = ""
                    showingAddAccount = true
                } label: {
                    VStack(spacing: 4) {
                        ZStack {
                            Circle()
                                .strokeBorder(Color.secondary.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                                .frame(width: 44, height: 44)
                            Image(systemName: "plus")
                                .font(.headline)
                                .foregroundColor(.secondary)
                        }
                        Text("添加")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .frame(width: 58)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("新增账号")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .frame(height: 76)
        .background(.ultraThinMaterial)
    }

    private func accountButton(for account: Account) -> some View {
        let isSelected = account.id == accountStore.selectedAccountID

        return Button {
            selectAccount(account)
        } label: {
            VStack(spacing: 4) {
                ZStack {
                    Circle()
                        .fill(account.color)
                        .frame(width: 44, height: 44)
                    Text(account.initial)
                        .font(.headline)
                        .foregroundColor(.white)
                }
                .overlay {
                    if isSelected {
                        Circle()
                            .stroke(Color.accentColor, lineWidth: 3)
                            .frame(width: 50, height: 50)
                    }
                }

                Text(account.name)
                    .font(.caption2)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundColor(isSelected ? .primary : .secondary)
                    .lineLimit(1)
                    .frame(width: 58)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(account.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button {
                beginRenaming(account)
            } label: {
                Label("重命名", systemImage: "pencil")
            }

            Button(role: .destructive) {
                deletingAccount = account
                showingDeleteConfirmation = true
            } label: {
                Label("删除账号", systemImage: "trash")
            }
            .disabled(accountStore.accounts.count <= 1)
        }
    }

    private func selectAccount(_ account: Account) {
        activatedAccountIDs.insert(account.id)
        accountStore.selectedAccountID = account.id
    }

    private func addAccount() {
        let account = accountStore.addAccount(name: newAccountName)
        newAccountName = ""
        selectAccount(account)
    }

    private func beginRenaming(_ account: Account) {
        renamingAccountID = account.id
        renameText = account.name
        showingRenameAccount = true
    }

    private func renameAccount() {
        if let renamingAccountID {
            accountStore.renameAccount(id: renamingAccountID, name: renameText)
        }
        renamingAccountID = nil
        renameText = ""
    }

    private func deleteAccount(_ account: Account) {
        guard accountStore.accounts.count > 1 else {
            return
        }

        if accountStore.selectedAccountID == account.id,
           let replacement = accountStore.accounts.first(where: { $0.id != account.id }) {
            activatedAccountIDs.insert(replacement.id)
            accountStore.selectedAccountID = replacement.id
        }

        activatedAccountIDs.remove(account.id)
        webViewStore.removeWebView(for: account.id)
        accountStore.deleteAccount(id: account.id)
    }

    private func goBack() {
        webViewStore.existingWebView(for: selectedAccount.id)?.goBack()
    }

    private func goForward() {
        webViewStore.existingWebView(for: selectedAccount.id)?.goForward()
    }

    private func reload() {
        webViewStore.existingWebView(for: selectedAccount.id)?.reload()
    }

    private func openInSafari() {
        let url = webViewStore.existingWebView(for: selectedAccount.id)?.url ?? WebViewStore.homeURL
        openURL(url)
    }
}
