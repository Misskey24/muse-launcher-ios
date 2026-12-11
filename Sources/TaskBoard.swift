import Combine
import Foundation
import SwiftUI
import WebKit

enum AccountTaskStatus: String, Equatable {
    case waitingApproval
    case running
    case idle
    case unknown
    case notActivated
}

struct AccountTaskSnapshot: Identifiable, Equatable {
    var accountID: UUID
    var accountName: String
    var status: AccountTaskStatus
    var title: String
    var urlString: String
    var summary: String
    var updatedAt: Date

    var id: UUID { accountID }
}

struct TaskBoardHistoryItem: Identifiable, Equatable {
    var id: UUID
    var accountID: UUID
    var accountName: String
    var title: String
    var urlString: String
    var finishedAt: Date
    var wasWaitingApproval: Bool
}

/// Foreground-only task board. Polls activated accounts' web views with
/// the injected probe snapshot; nothing runs while the app is backgrounded
/// (iOS freezes web-view JavaScript there anyway). In-memory only.
@MainActor
final class TaskBoardStore: ObservableObject {
    @Published private(set) var snapshots: [UUID: AccountTaskSnapshot] = [:]
    @Published private(set) var history: [TaskBoardHistoryItem] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastRefreshedAt: Date?

    private var previousStatuses: [UUID: AccountTaskStatus] = [:]

    var badgeStatus: AccountTaskStatus? {
        let statuses = snapshots.values.map(\.status)
        if statuses.contains(.waitingApproval) { return .waitingApproval }
        if statuses.contains(.running) { return .running }
        if !history.isEmpty { return .idle }
        return nil
    }

    func refresh(accounts: [Account], activatedIDs: Set<UUID>, webViewStore: WebViewStore) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer {
            isRefreshing = false
            lastRefreshedAt = Date()
        }
        for account in accounts {
            guard activatedIDs.contains(account.id),
                  let webView = webViewStore.existingWebView(for: account.id) else {
                snapshots[account.id] = AccountTaskSnapshot(
                    accountID: account.id,
                    accountName: account.displayName,
                    status: .notActivated,
                    title: "",
                    urlString: "",
                    summary: "",
                    updatedAt: Date()
                )
                continue
            }
            let snapshot = await Self.probe(webView: webView, account: account)
            recordTransition(snapshot)
            snapshots[account.id] = snapshot
        }
        // Drop snapshots for deleted accounts.
        let liveIDs = Set(accounts.map(\.id))
        snapshots = snapshots.filter { liveIDs.contains($0.key) }
        previousStatuses = previousStatuses.filter { liveIDs.contains($0.key) }
    }

    private func recordTransition(_ snapshot: AccountTaskSnapshot) {
        let previous = previousStatuses[snapshot.accountID]
        previousStatuses[snapshot.accountID] = snapshot.status
        guard let previous,
              previous == .running || previous == .waitingApproval,
              snapshot.status == .idle else {
            return
        }
        history.insert(TaskBoardHistoryItem(
            id: UUID(),
            accountID: snapshot.accountID,
            accountName: snapshot.accountName,
            title: snapshot.title,
            urlString: snapshot.urlString,
            finishedAt: Date(),
            wasWaitingApproval: previous == .waitingApproval
        ), at: 0)
        if history.count > 50 {
            history = Array(history.prefix(50))
        }
    }

    private static func probe(webView: WKWebView, account: Account) async -> AccountTaskSnapshot {
        func unknown() -> AccountTaskSnapshot {
            AccountTaskSnapshot(
                accountID: account.id,
                accountName: account.displayName,
                status: .unknown,
                title: webView.title ?? "",
                urlString: webView.url?.absoluteString ?? "",
                summary: "",
                updatedAt: Date()
            )
        }
        // Install the probe if this page does not have it yet; the first
        // snapshot after installation may still be approximate.
        _ = try? await webView.evaluateJavaScript(InjectedScripts.taskProbeStartScript)
        guard let raw = try? await webView.evaluateJavaScript(
                  InjectedScripts.taskProbeSnapshotScript
              ),
              let json = raw as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return unknown()
        }
        let status = AccountTaskStatus(rawValue: object["status"] as? String ?? "")
            ?? .unknown
        return AccountTaskSnapshot(
            accountID: account.id,
            accountName: account.displayName,
            status: status,
            title: String((object["title"] as? String ?? "").prefix(160)),
            urlString: String((object["url"] as? String ?? "").prefix(2048)),
            summary: String((object["summary"] as? String ?? "").prefix(200)),
            updatedAt: Date()
        )
    }
}

struct TaskBoardView: View {
    @ObservedObject var store: AccountStore
    @ObservedObject var taskBoard: TaskBoardStore
    @ObservedObject var webViewStore: WebViewStore
    var activatedIDs: Set<UUID>
    var onOpen: (Account, URL?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    private var orderedSnapshots: [AccountTaskSnapshot] {
        store.accounts.compactMap { taskBoard.snapshots[$0.id] }
    }

    var body: some View {
        NavigationStack {
            List {
                Section(store.t("task_board_accounts")) {
                    if orderedSnapshots.isEmpty {
                        Text(store.t("task_board_empty"))
                            .foregroundColor(.secondary)
                    }
                    ForEach(orderedSnapshots) { snapshot in
                        row(for: snapshot)
                    }
                }
                if !taskBoard.history.isEmpty {
                    Section(store.t("task_board_recent")) {
                        ForEach(taskBoard.history) { item in
                            Button {
                                open(accountID: item.accountID, urlString: item.urlString)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title.isEmpty ? item.accountName : item.title)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    Text("\(item.accountName) · \(timeText(item.finishedAt))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Section {
                    Text(store.t("task_board_note"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle(store.t("task_board"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(store.t("done")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        refresh()
                    } label: {
                        if taskBoard.isRefreshing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .accessibilityLabel(store.t("reload"))
                }
            }
            .task {
                refresh()
                // Foreground polling only: skip ticks while backgrounded.
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if scenePhase == .active {
                        refresh()
                    }
                }
            }
        }
    }

    private func row(for snapshot: AccountTaskSnapshot) -> some View {
        Button {
            open(accountID: snapshot.accountID, urlString: snapshot.urlString)
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(statusColor(snapshot.status))
                    .frame(width: 11, height: 11)
                VStack(alignment: .leading, spacing: 2) {
                    Text(snapshot.accountName)
                        .font(.body.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(statusText(snapshot.status))
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if !snapshot.summary.isEmpty {
                        Text(snapshot.summary)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    } else if !snapshot.title.isEmpty, snapshot.status != .notActivated {
                        Text(snapshot.title)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func refresh() {
        Task { @MainActor in
            await taskBoard.refresh(
                accounts: store.accounts,
                activatedIDs: activatedIDs,
                webViewStore: webViewStore
            )
        }
    }

    private func open(accountID: UUID, urlString: String) {
        guard let account = store.accounts.first(where: { $0.id == accountID }) else {
            return
        }
        let url = URL(string: urlString).flatMap {
            URLPolicy.isMuseHost($0.host) ? $0 : nil
        }
        onOpen(account, url)
        dismiss()
    }

    private func statusColor(_ status: AccountTaskStatus) -> Color {
        switch status {
        case .waitingApproval: return .orange
        case .running: return .blue
        case .idle: return .green
        case .unknown, .notActivated: return .secondary
        }
    }

    private func statusText(_ status: AccountTaskStatus) -> String {
        switch status {
        case .waitingApproval: return store.t("task_status_waiting")
        case .running: return store.t("task_status_running")
        case .idle: return store.t("task_status_idle")
        case .unknown: return store.t("task_status_unknown")
        case .notActivated: return store.t("task_status_not_activated")
        }
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
