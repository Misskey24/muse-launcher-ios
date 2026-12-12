import SwiftUI

/// Account list with search filtering, drag reorder (edit mode),
/// swipe edit/delete and login-state indicators.
struct AccountListView: View {
    @ObservedObject var store: AccountStore
    var webViewStore: WebViewStore?
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var editingAccount: Account?
    @State private var showingAdd = false
    @State private var deletingAccount: Account?
    @State private var editMode: EditMode = .inactive
    @State private var showingCreateGroup = false
    @State private var editingGroup: WorkGroup?

    var onSelect: (Account) -> Void
    var onDelete: (Account) -> Void
    var onOpenGroup: (WorkGroup) -> Void = { _ in }

    private var filteredGroups: [WorkGroup] {
        store.workGroups.filter { group in
            group.matches(
                query: query,
                memberNames: store.members(of: group).map(\.displayName)
            )
        }
    }

    private var filteredAccounts: [Account] {
        store.accounts.filter { account in
            if account.matches(query: query) { return true }
            // Searching a group name/tag also surfaces its members.
            return filteredGroups.contains { $0.memberIDs.contains(account.id) }
        }
    }

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if filteredAccounts.isEmpty && filteredGroups.isEmpty {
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
                        if !filteredGroups.isEmpty {
                            Section(store.t("work_groups")) {
                                ForEach(filteredGroups) { group in
                                    groupRow(for: group)
                                }
                            }
                        }
                        Section(store.t("account_list")) {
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
                        Menu {
                            Button {
                                showingAdd = true
                            } label: {
                                Label(store.t("add_account"), systemImage: "person.badge.plus")
                            }
                            Button {
                                showingCreateGroup = true
                            } label: {
                                Label(store.t("group_create"), systemImage: "person.2")
                            }
                            .disabled(store.accounts.count < 2)
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel(store.t("add"))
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
                AccountEditView(store: store, webViewStore: webViewStore, account: nil)
            }
            .sheet(item: $editingAccount) { account in
                AccountEditView(store: store, webViewStore: webViewStore, account: account)
            }
            .sheet(isPresented: $showingCreateGroup) {
                WorkGroupEditView(store: store, group: nil)
            }
            .sheet(item: $editingGroup) { group in
                WorkGroupEditView(store: store, group: group)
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

    private func groupRow(for group: WorkGroup) -> some View {
        Button {
            onOpenGroup(group)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                WorkGroupAvatarView(group: group, size: 42)
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name)
                        .font(.body.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(store.members(of: group).map(\.displayName).joined(separator: " · "))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                editingGroup = group
            } label: {
                Label(store.t("group_edit"), systemImage: "pencil")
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
                    Text(account.displayName)
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if let identity = account.identity,
                       identity != account.displayName {
                        Text(identity)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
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
