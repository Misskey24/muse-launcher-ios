import SwiftUI
import UIKit

struct WorkGroupAvatarView: View {
    let group: WorkGroup
    var size: CGFloat = 44
    var circular: Bool = false

    var body: some View {
        ZStack {
            Color(hex: group.colorHex)
            VStack(spacing: 0) {
                Text(String(group.name.trimmingCharacters(in: .whitespaces).prefix(1)))
                    .font(.system(size: size * 0.36, weight: .semibold))
                    .foregroundColor(.white)
                Text("×\(group.memberIDs.count)")
                    .font(.system(size: size * 0.22, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
            }
        }
        .frame(width: size, height: size)
        .clipShape(
            circular
                ? AnyShape(Circle())
                : AnyShape(RoundedRectangle(
                    cornerRadius: size * 0.28, style: .continuous
                ))
        )
    }
}

struct WorkGroupEditView: View {
    @ObservedObject var store: AccountStore
    @Environment(\.dismiss) private var dismiss

    @State private var draft: WorkGroupDraft
    @State private var showingDissolveConfirm = false
    private let isNew: Bool

    init(store: AccountStore, group: WorkGroup?) {
        _store = ObservedObject(wrappedValue: store)
        if let group {
            _draft = State(initialValue: WorkGroupDraft(group: group))
            isNew = false
        } else {
            _draft = State(initialValue: WorkGroupDraft())
            isNew = true
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(store.t("name")) {
                    TextField(store.t("group_name_placeholder"), text: $draft.name)
                    if draft.trimmedName.count > 16 {
                        Text(store.t("name_too_long"))
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    TextField(store.t("tags_placeholder"), text: $draft.tagsText)
                        .autocorrectionDisabled()
                }
                Section(store.t("color")) {
                    HStack(spacing: 12) {
                        ForEach(AccountPalette.colors, id: \.self) { hex in
                            Button {
                                draft.colorHex = hex
                            } label: {
                                Circle()
                                    .fill(Color(hex: hex))
                                    .frame(width: 34, height: 34)
                                    .overlay {
                                        if draft.colorHex == hex {
                                            Circle()
                                                .stroke(Color.primary, lineWidth: 2)
                                                .frame(width: 40, height: 40)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    ForEach(store.accounts) { account in
                        memberRow(account)
                    }
                    Text(isNew ? store.t("group_members_hint_new")
                               : store.t("group_members_hint_edit"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                } header: {
                    Text(store.t("group_members"))
                }
                if !isNew {
                    Section {
                        Button(role: .destructive) {
                            showingDissolveConfirm = true
                        } label: {
                            Label(store.t("group_dissolve"), systemImage: "person.2.slash")
                        }
                    }
                }
            }
            .navigationTitle(isNew ? store.t("group_create") : store.t("group_edit"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(store.t("save")) { save() }
                        .disabled(!draft.isValid(isNew: isNew))
                }
            }
            .confirmationDialog(
                store.t("group_dissolve_title"),
                isPresented: $showingDissolveConfirm,
                titleVisibility: .visible
            ) {
                Button(store.t("group_dissolve"), role: .destructive) {
                    if let id = draft.id {
                        store.deleteGroup(id: id)
                    }
                    dismiss()
                }
                Button(store.t("cancel"), role: .cancel) {}
            } message: {
                Text(store.t("group_dissolve_message"))
            }
        }
    }

    private func memberRow(_ account: Account) -> some View {
        let owner = store.group(forAccountID: account.id)
        let belongsElsewhere = owner != nil && owner?.id != draft.id
        let isMember = draft.memberIDs.contains(account.id)
        return Button {
            guard !belongsElsewhere else { return }
            if isMember {
                draft.memberIDs.remove(account.id)
            } else {
                draft.memberIDs.insert(account.id)
            }
        } label: {
            HStack(spacing: 12) {
                AccountAvatarView(store: store, account: account, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName)
                        .foregroundColor(belongsElsewhere ? .secondary : .primary)
                    if belongsElsewhere, let owner {
                        Text("\(store.t("group_already_in")) \(owner.name)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                Spacer()
                Image(systemName: isMember ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isMember ? .accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(belongsElsewhere)
    }

    private func save() {
        if isNew {
            if store.createGroup(draft: draft) != nil {
                dismiss()
            }
        } else if store.updateGroup(draft: draft) {
            dismiss()
        }
    }
}

/// Unified conversation list for one work group. Threads are harvested
/// from activated member pages and kept in a persistent registry, so
/// removed/deleted members' conversations stay visible as invalid rows
/// with recovery actions instead of silently disappearing.
struct WorkGroupDetailView: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var webViewStore: WebViewStore
    let groupID: UUID
    var activatedIDs: Set<UUID>
    var onActivateMembers: ([Account]) -> Void
    var onSelectAccount: (Account) -> Void
    var onOpenThread: (Account, URL?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var showingEdit = false
    @State private var showingManualContinue = false
    @State private var isScanning = false
    @State private var scanMessage: String?

    private var group: WorkGroup? {
        store.workGroups.first { $0.id == groupID }
    }

    private var members: [Account] {
        guard let group else { return [] }
        return store.members(of: group)
    }

    private var validThreads: [MergedThreadRecord] {
        store.threads(for: groupID).filter {
            store.effectiveInvalidReason(for: $0) == nil
        }
    }

    private var invalidThreads: [MergedThreadRecord] {
        store.threads(for: groupID).filter {
            store.effectiveInvalidReason(for: $0) != nil
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let group {
                    content(group: group)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "person.2.slash")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(store.t("group_gone"))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle(group?.name ?? store.t("work_groups"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 16) {
                        Button {
                            showingManualContinue = true
                        } label: {
                            Image(systemName: "arrowshape.turn.up.right")
                        }
                        .accessibilityLabel(store.t("manual_continue"))
                        .disabled(members.count < 2)
                        Button {
                            showingEdit = true
                        } label: {
                            Image(systemName: "pencil")
                        }
                        .accessibilityLabel(store.t("group_edit"))
                    }
                }
            }
            .sheet(isPresented: $showingEdit) {
                if let group {
                    WorkGroupEditView(store: store, group: group)
                }
            }
            .sheet(isPresented: $showingManualContinue) {
                if let source = manualSource {
                    ManualContinuationView(
                        store: store,
                        webViewStore: webViewStore,
                        sourceAccount: source,
                        candidates: members.filter { $0.id != source.id },
                        onSwitchTarget: { onSelectAccount($0) }
                    )
                }
            }
            .task {
                await scan(activateAll: false)
            }
        }
    }

    private var manualSource: Account? {
        if let selected = store.selectedAccount,
           members.contains(where: { $0.id == selected.id }) {
            return selected
        }
        return members.first
    }

    private func content(group: WorkGroup) -> some View {
        List {
            Section(store.t("group_members")) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        ForEach(members) { account in
                            Button {
                                onSelectAccount(account)
                                dismiss()
                            } label: {
                                VStack(spacing: 4) {
                                    AccountAvatarView(store: store, account: account, size: 44)
                                        .overlay {
                                            if account.id == store.selectedAccountID {
                                                RoundedRectangle(
                                                    cornerRadius: 50 * 0.28,
                                                    style: .continuous
                                                )
                                                .stroke(Color.accentColor, lineWidth: 3)
                                                .frame(width: 50, height: 50)
                                            }
                                        }
                                    Text(account.displayName)
                                        .font(.caption2)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                        .frame(width: 58)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Section {
                Button {
                    Task { await scan(activateAll: true) }
                } label: {
                    HStack {
                        Label(store.t("group_refresh_threads"),
                              systemImage: "arrow.clockwise")
                        Spacer()
                        if isScanning {
                            ProgressView()
                        }
                    }
                }
                .disabled(isScanning)
                if let scanMessage {
                    Text(scanMessage)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Text(store.t("group_threads_note"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            Section(store.t("group_threads")) {
                if validThreads.isEmpty {
                    Text(store.t("group_threads_empty"))
                        .foregroundColor(.secondary)
                }
                ForEach(validThreads) { record in
                    threadRow(record, invalidReason: nil)
                }
            }

            if !invalidThreads.isEmpty {
                Section(store.t("group_threads_invalid")) {
                    ForEach(invalidThreads) { record in
                        threadRow(
                            record,
                            invalidReason: store.effectiveInvalidReason(for: record)
                        )
                    }
                }
            }
        }
    }

    private func threadRow(
        _ record: MergedThreadRecord,
        invalidReason: ThreadInvalidReason?
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(record.title.isEmpty ? store.t("group_thread_untitled") : record.title)
                    .foregroundColor(invalidReason == nil ? .primary : .secondary)
                    .lineLimit(2)
                // Prefer the live display name (identity may have been
                // detected after the snapshot was recorded).
                Text("\(store.accounts.first(where: { $0.id == record.accountID })?.displayName ?? record.accountName) · \(dateText(record.lastSeenAt))")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if let invalidReason {
                    Text(invalidText(invalidReason))
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }
            Spacer()
            Menu {
                threadActions(record, invalidReason: invalidReason)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundColor(.secondary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if invalidReason == nil {
                open(record)
            }
        }
    }

    @ViewBuilder
    private func threadActions(
        _ record: MergedThreadRecord,
        invalidReason: ThreadInvalidReason?
    ) -> some View {
        if invalidReason == nil {
            Button {
                open(record)
            } label: {
                Label(store.t("group_thread_open"), systemImage: "arrow.up.forward.app")
            }
        } else {
            switch invalidReason {
            case .some(.memberRemoved):
                Button {
                    _ = store.rejoinGroup(groupID: groupID, accountID: record.accountID)
                } label: {
                    Label(store.t("group_thread_rejoin"), systemImage: "person.badge.plus")
                }
                Button {
                    open(record)
                } label: {
                    Label(store.t("group_thread_open_standalone"),
                          systemImage: "arrow.up.forward.app")
                }
            case .some(.accountLoggedOut):
                Button {
                    open(record)
                } label: {
                    Label(store.t("group_thread_open_login"),
                          systemImage: "person.crop.circle.badge.checkmark")
                }
            case .some(.threadMissing):
                Button {
                    open(record)
                } label: {
                    Label(store.t("group_thread_open_anyway"),
                          systemImage: "arrow.up.forward.app")
                }
                Button {
                    store.clearThreadInvalid(id: record.id)
                } label: {
                    Label(store.t("group_thread_clear_invalid"),
                          systemImage: "checkmark.circle")
                }
            case .some(.accountDeleted), .none:
                EmptyView()
            }
            Button(role: .destructive) {
                store.removeThread(id: record.id)
            } label: {
                Label(store.t("group_thread_remove"), systemImage: "trash")
            }
        }
    }

    private func open(_ record: MergedThreadRecord) {
        guard let account = store.accounts.first(where: { $0.id == record.accountID })
        else {
            return
        }
        onOpenThread(account, record.url)
        dismiss()
    }

    private func scan(activateAll: Bool) async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        if activateAll {
            onActivateMembers(members)
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        var scannedAny = false
        // Two passes: newly activated pages need time to load/hydrate
        // before their sidebar links exist.
        for pass in 0..<2 {
            if pass > 0 {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
            }
            for account in members
            where activateAll || activatedIDs.contains(account.id) {
                guard webViewStore.existingWebView(for: account.id) != nil else {
                    continue
                }
                let result = await webViewStore.scanConversations(accountID: account.id)
                scannedAny = true
                store.recordScannedThreads(
                    groupID: groupID,
                    account: account,
                    scanned: result.threads,
                    pageNotFound: result.pageNotFound,
                    currentURLString: result.currentURLString
                )
            }
            if !activateAll {
                break
            }
        }
        scanMessage = scannedAny ? nil : store.t("group_scan_none")
    }

    private func invalidText(_ reason: ThreadInvalidReason) -> String {
        switch reason {
        case .memberRemoved: return store.t("group_invalid_member_removed")
        case .accountDeleted: return store.t("group_invalid_account_deleted")
        case .accountLoggedOut: return store.t("group_invalid_logged_out")
        case .threadMissing: return store.t("group_invalid_thread_missing")
        }
    }

    private func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// Explicit manual continuation: the user picks a target account and the
/// text to carry over; it is filled into the target composer, never sent
/// automatically, and no quota state is consulted.
struct ManualContinuationView: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var webViewStore: WebViewStore
    let sourceAccount: Account
    let candidates: [Account]
    var onSwitchTarget: (Account) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var targetID: UUID?
    @State private var text = ""
    @State private var isLoadingInfo = true
    @State private var isFilling = false
    @State private var resultMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(store.t("manual_continue_source")) {
                    HStack(spacing: 12) {
                        AccountAvatarView(store: store, account: sourceAccount, size: 36)
                        Text(sourceAccount.displayName)
                    }
                }
                Section(store.t("manual_continue_target")) {
                    Picker(store.t("manual_continue_target"), selection: $targetID) {
                        ForEach(candidates) { account in
                            Text(account.displayName).tag(Optional(account.id))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section(store.t("manual_continue_text")) {
                    if isLoadingInfo {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(store.t("working"))
                                .foregroundColor(.secondary)
                        }
                    }
                    TextEditor(text: $text)
                        .frame(minHeight: 180)
                    Text(store.t("manual_continue_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                if let resultMessage {
                    Section {
                        Text(resultMessage)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle(store.t("manual_continue"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("cancel")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 16) {
                        Button {
                            UIPasteboard.general.string = text
                            resultMessage = store.t("manual_continue_copied")
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .accessibilityLabel(store.t("manual_continue_copy"))
                        .disabled(text.isEmpty)
                        Button(store.t("manual_continue_fill")) {
                            fill()
                        }
                        .disabled(targetID == nil || text.isEmpty || isFilling)
                    }
                }
            }
            .task {
                targetID = candidates.first?.id
                let info = await webViewStore.currentPageInfo(accountID: sourceAccount.id)
                text = template(info: info)
                isLoadingInfo = false
            }
        }
    }

    private func template(info: WebViewStore.CurrentPageInfo) -> String {
        let isChinese = L10n.resolvedLanguage(store.languageMode) == .zh
        var lines: [String] = []
        if isChinese {
            lines.append("请基于下面这段上下文继续对话。")
            if !info.title.isEmpty { lines.append("标题：\(info.title)") }
            if !info.urlString.isEmpty { lines.append("原链接：\(info.urlString)") }
            lines.append("")
            lines.append("摘录：")
            lines.append(info.selectedText.isEmpty
                ? "（在原页面选中文字后打开本功能可自动带入，或在此手动粘贴）"
                : info.selectedText)
        } else {
            lines.append("Please continue the conversation based on the context below.")
            if !info.title.isEmpty { lines.append("Title: \(info.title)") }
            if !info.urlString.isEmpty { lines.append("Original link: \(info.urlString)") }
            lines.append("")
            lines.append("Excerpt:")
            lines.append(info.selectedText.isEmpty
                ? "(Select text on the original page before opening this, or paste manually here.)"
                : info.selectedText)
        }
        return lines.joined(separator: "\n")
    }

    private func fill() {
        guard let targetID,
              let target = candidates.first(where: { $0.id == targetID }) else {
            return
        }
        isFilling = true
        resultMessage = nil
        onSwitchTarget(target)
        Task { @MainActor in
            // Give the target page a moment to exist before filling.
            try? await Task.sleep(nanoseconds: 600_000_000)
            let filled = await webViewStore.fillComposer(
                accountID: target.id,
                text: text
            )
            isFilling = false
            if filled {
                resultMessage = store.t("manual_continue_filled")
            } else {
                UIPasteboard.general.string = text
                resultMessage = store.t("manual_continue_fill_failed")
            }
        }
    }
}
