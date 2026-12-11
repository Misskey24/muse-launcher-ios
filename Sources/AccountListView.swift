import SwiftUI

/// Account list with search filtering, drag reorder (edit mode),
/// swipe edit/delete and login-state indicators.
struct AccountListView: View {
    @ObservedObject var store: AccountStore
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var editingAccount: Account?
    @State private var showingAdd = false
    @State private var deletingAccount: Account?
    @State private var editMode: EditMode = .inactive

    var onSelect: (Account) -> Void
    var onDelete: (Account) -> Void

    private var filteredAccounts: [Account] {
        store.accounts.filter { $0.matches(query: query) }
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if filteredAccounts.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(store.t("no_matching_accounts"))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(filteredAccounts) { account in
                            row(for: account)
                        }
                        .onMove { offsets, destination in
                            // Reordering is only meaningful on the full list.
                            guard !isSearching else { return }
                            store.moveAccounts(fromOffsets: offsets, toOffset: destination)
                        }
                        .onDelete { offsets in
                            for index in offsets {
                                deletingAccount = filteredAccounts[index]
                            }
                        }
                    }
                    .environment(\.editMode, $editMode)
                }
            }
            .navigationTitle(store.t("account_list"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: store.t("search_accounts"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 16) {
                        Button(editMode == .active ? store.t("done") : store.t("edit")) {
                            withAnimation {
                                editMode = editMode == .active ? .inactive : .active
                            }
                        }
                        Button {
                            showingAdd = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(store.t("add_account"))
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                Text(store.t("reorder_hint"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
            }
            .sheet(isPresented: $showingAdd) {
                AccountEditView(store: store, account: nil)
            }
            .sheet(item: $editingAccount) { account in
                AccountEditView(store: store, account: account)
            }
            .confirmationDialog(
                store.t("delete_account_title"),
                isPresented: Binding(
                    get: { deletingAccount != nil },
                    set: { if !$0 { deletingAccount = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(store.t("delete"), role: .destructive) {
                    if let deletingAccount {
                        onDelete(deletingAccount)
                    }
                    deletingAccount = nil
                }
                Button(store.t("cancel"), role: .cancel) {
                    deletingAccount = nil
                }
            } message: {
                Text(store.t("delete_account_message"))
            }
            .onAppear {
                store.refreshLoginStates()
            }
        }
    }

    private func row(for account: Account) -> some View {
        let isSelected = account.id == store.selectedAccountID
        return Button {
            onSelect(account)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                AccountAvatarView(store: store, account: account, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name)
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if !account.tags.isEmpty {
                        Text(account.tags.joined(separator: " · "))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                    Text(loginStateText(for: account))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.accentColor)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                deletingAccount = account
            } label: {
                Label(store.t("delete"), systemImage: "trash")
            }
            Button {
                editingAccount = account
            } label: {
                Label(store.t("edit"), systemImage: "pencil")
            }
            .tint(.blue)
        }
        .contextMenu {
            Button {
                editingAccount = account
            } label: {
                Label(store.t("edit_account"), systemImage: "pencil")
            }
            Button(role: .destructive) {
                deletingAccount = account
            } label: {
                Label(store.t("delete_account"), systemImage: "trash")
            }
        }
    }

    private func loginStateText(for account: Account) -> String {
        switch store.loginStates[account.id] ?? .unknown {
        case .loggedIn: return store.t("logged_in")
        case .loggedOut: return store.t("logged_out")
        case .unknown: return store.t("login_unknown")
        }
    }
}
