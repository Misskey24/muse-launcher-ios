import Combine
import CryptoKit
import Foundation
import UIKit
import WebKit

/// Owns accounts + global settings and their persistence.
///
/// Storage mirrors the reference design (FEATURES.md section 3), adapted
/// to iOS: `Application Support/accounts.json` holds an outer object whose
/// `list` value is the account array double-encoded as a JSON string, plus
/// `list_prev` (previous good list), `list_corrupt` (last damaged list),
/// `nextId`, `currentId` and the settings keys. Every write first rotates
/// the currently committed state into `accounts.json.bak`, then atomically
/// replaces the main file (tmp + fsync + rename). A damaged main file is
/// restored from backup and kept aside; if both are damaged, loading stops
/// with an explicit error instead of silently pretending to be a first run.
@MainActor
final class AccountStore: ObservableObject {
    @Published private(set) var accounts: [Account] = []
    @Published private(set) var selectedAccountID: UUID?
    @Published private(set) var themeMode: ThemeMode = .system
    @Published private(set) var languageMode: LanguageMode = .system
    /// 0 = off, 1 = current account only. Higher levels need background
    /// keep-alive, which iOS does not allow for web views.
    @Published private(set) var autoApproveLevel: Int = 0
    @Published private(set) var loginStates: [UUID: LoginState] = [:]
    @Published private(set) var workGroups: [WorkGroup] = []
    @Published private(set) var mergedThreads: [MergedThreadRecord] = []
    @Published private(set) var taskBoardEnabled: Bool = false
    /// Liquid Glass styling (iOS 26+). Default on; turning it off
    /// falls back to material surfaces everywhere.
    @Published private(set) var liquidGlassEnabled: Bool = true
    /// Bumped whenever a proxy endpoint or password changes so the UI can
    /// rebuild affected web views (password changes are not visible in
    /// the account record itself).
    @Published private(set) var proxyRevision: Int = 0
    @Published var recoveryNotice: String?
    @Published private(set) var loadFailure: String?
    @Published var saveError: String?
    @Published private(set) var updateInfo: UpdateChecker.UpdateInfo?

    private var nextSeq: Int64 = 1
    private var lastUpdateCheckAt: Int64 = 0
    private var avatarCache: [String: UIImage] = [:]

    private let fileManager = FileManager.default
    private var supportDirectory: URL {
        // Never subscript the search-path array: fall back to the
        // temporary directory so a missing Application Support path
        // degrades to a usable (if ephemeral) store instead of trapping.
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        try? fileManager.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }
    private var mainFileURL: URL { supportDirectory.appendingPathComponent("accounts.json") }
    private var backupFileURL: URL { supportDirectory.appendingPathComponent("accounts.json.bak") }
    private var avatarsDirectory: URL {
        let dir = supportDirectory.appendingPathComponent("Avatars", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Set during load() when the initial state still needs its first
    /// write; performed after init so no @Published mutation or file
    /// commit happens while @StateObject is still being constructed.
    private var needsInitialPersist = false

    init() {
        load()
        if needsInitialPersist {
            needsInitialPersist = false
            Task { @MainActor [weak self] in
                self?.persist()
            }
        }
    }

    var selectedAccount: Account? {
        guard let selectedAccountID else { return accounts.first }
        return accounts.first(where: { $0.id == selectedAccountID }) ?? accounts.first
    }

    func t(_ key: String) -> String {
        L10n.text(key, language: languageMode)
    }

    // MARK: - Loading

    private struct LoadedState {
        var accounts: [Account]
        var selectedAccountID: UUID?
        var nextSeq: Int64
        var themeMode: ThemeMode
        var languageMode: LanguageMode
        var autoApproveLevel: Int
        var lastUpdateCheckAt: Int64
        var listPrev: String?
        var listCorrupt: String?
        var skippedEntries: Bool
        var workGroups: [WorkGroup]
        var mergedThreads: [MergedThreadRecord]
        var taskBoardEnabled: Bool
        var liquidGlassEnabled: Bool
    }

    private func load() {
        if !fileManager.fileExists(atPath: mainFileURL.path) {
            if migrateFromUserDefaults() {
                return
            }
            // Genuine first run: one default account.
            let account = Account(seq: 1, name: defaultAccountName(index: 1),
                                  colorHex: AccountPalette.colors[0])
            accounts = [account]
            selectedAccountID = account.id
            nextSeq = 2
            needsInitialPersist = true
            return
        }

        if let state = try? readState(from: mainFileURL) {
            apply(state)
            if state.skippedEntries {
                recoveryNotice = t("recovered_notice")
            }
            return
        }

        // Main file damaged: keep it aside, restore from backup.
        archiveCorruptFile(mainFileURL)
        if let state = try? readState(from: backupFileURL) {
            apply(state)
            recoveryNotice = t("recovered_notice")
            needsInitialPersist = true
            return
        }
        if fileManager.fileExists(atPath: backupFileURL.path) {
            archiveCorruptFile(backupFileURL)
        }
        // Both damaged: stop instead of wiping existing sign-in data.
        loadFailure = t("load_failed_message")
    }

    /// Archives damaged files and starts from an empty state. Only invoked
    /// from the explicit user action on the load-failure screen.
    func startFreshAfterCorruption() {
        loadFailure = nil
        accounts = []
        selectedAccountID = nil
        nextSeq = 1
        workGroups = []
        mergedThreads = []
        persist()
    }

    private func apply(_ state: LoadedState) {
        accounts = state.accounts
        selectedAccountID = state.selectedAccountID
        nextSeq = state.nextSeq
        themeMode = state.themeMode
        languageMode = state.languageMode
        autoApproveLevel = state.autoApproveLevel
        lastUpdateCheckAt = state.lastUpdateCheckAt
        pendingListPrev = state.listPrev
        pendingListCorrupt = state.listCorrupt
        workGroups = state.workGroups
        mergedThreads = state.mergedThreads
        taskBoardEnabled = state.taskBoardEnabled
        liquidGlassEnabled = state.liquidGlassEnabled
    }

    private var pendingListPrev: String?
    private var pendingListCorrupt: String?

    private func readState(from url: URL) throws -> LoadedState {
        let data = try Data(contentsOf: url)
        guard data.count <= 16 * 1024 * 1024,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let listString = root["list"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }

        var skipped = false
        var parsed = parseAccountList(listString, skipped: &skipped)
        var listCorrupt = root["list_corrupt"] as? String
        if parsed == nil {
            // Account-layer backup: previous good list.
            if let prev = root["list_prev"] as? String,
               let recovered = parseAccountList(prev, skipped: &skipped) {
                parsed = recovered
                listCorrupt = listString
            } else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        if skipped {
            listCorrupt = listString
        }
        let loadedAccounts = parsed ?? []

        let persistedNext = (root["nextId"] as? NSNumber)?.int64Value ?? 1
        let maxSeq = loadedAccounts.map(\.seq).max() ?? 0
        let nextSeq = max(maxSeq + 1, max(1, persistedNext))

        var selected: UUID?
        if let current = root["currentId"] as? String,
           let uuid = UUID(uuidString: current),
           loadedAccounts.contains(where: { $0.id == uuid }) {
            selected = uuid
        } else {
            selected = loadedAccounts.first?.id
        }

        return LoadedState(
            accounts: loadedAccounts,
            selectedAccountID: selected,
            nextSeq: nextSeq,
            themeMode: ThemeMode(rawValue: root["themeMode"] as? String ?? "") ?? .system,
            languageMode: LanguageMode(rawValue: root["language"] as? String ?? "") ?? .system,
            autoApproveLevel: min(1, max(0, (root["autoApproveLevel"] as? NSNumber)?.intValue ?? 0)),
            lastUpdateCheckAt: (root["lastUpdateCheckAt"] as? NSNumber)?.int64Value ?? 0,
            listPrev: root["list_prev"] as? String,
            listCorrupt: listCorrupt,
            skippedEntries: skipped,
            workGroups: Self.decodeWorkGroups(root["workGroups"] as? String),
            mergedThreads: Self.decodeMergedThreads(root["mergedThreads"] as? String),
            taskBoardEnabled: root["taskBoardEnabled"] as? Bool ?? false,
            liquidGlassEnabled: root["liquidGlassEnabled"] as? Bool ?? true
        )
    }

    /// Parses the double-encoded account array. Damaged entries are skipped
    /// (and flagged) instead of failing the whole list; a structurally
    /// invalid list returns nil to trigger backup recovery.
    private func parseAccountList(_ listString: String, skipped: inout Bool) -> [Account]? {
        guard let data = listString.data(using: .utf8),
              let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return nil
        }
        var result: [Account] = []
        var seenIDs = Set<UUID>()
        // Bound the work a damaged/oversized file can cause at launch.
        for entry in rawArray.prefix(500) {
            guard let object = entry as? [String: Any],
                  let idString = object["id"] as? String,
                  let id = UUID(uuidString: idString),
                  !seenIDs.contains(id),
                  let name = object["name"] as? String,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                skipped = true
                continue
            }
            seenIDs.insert(id)
            result.append(Account(
                id: id,
                seq: (object["seq"] as? NSNumber)?.int64Value ?? 0,
                name: name,
                // Records written before the flag existed: infer from
                // whether the stored name looks auto-generated.
                nameIsCustom: object["nameCustom"] as? Bool
                    ?? !Account.isDefaultName(name),
                identity: (object["identity"] as? String).flatMap {
                    $0.isEmpty ? nil : $0
                },
                avatarText: object["avatar"] as? String ?? "",
                avatarImageFileName: (object["avatarImage"] as? String).flatMap {
                    $0.isEmpty ? nil : ($0 as NSString).lastPathComponent
                },
                // Absent on older records: Account init infers
                // custom when an image exists, auto when it does not.
                avatarImageSource: (object["avatarImageSource"] as? String)
                    .flatMap(AvatarImageSource.init(rawValue:)),
                autoAvatarURLHash: (object["autoAvatarURLHash"] as? String)
                    .flatMap { $0.isEmpty ? nil : $0 },
                colorHex: object["colorHex"] as? String ?? AccountPalette.colors[0],
                tags: object["tags"] as? [String] ?? [],
                proxySettings: Self.proxySettings(from: object, accountID: id),
                forceProxy: object["forceProxy"] as? Bool ?? false
            ))
        }
        return result
    }

    /// Reads structured proxy fields, falling back to the legacy full
    /// URL. A password embedded in a legacy URL is moved to the Keychain
    /// here so it never survives in accounts.json after the next write.
    private static func proxySettings(
        from object: [String: Any],
        accountID: UUID
    ) -> ProxySettings? {
        if let schemeText = object["proxyScheme"] as? String,
           let scheme = ProxySettings.Scheme(rawValue: schemeText),
           let host = object["proxyHost"] as? String {
            let settings = ProxySettings(
                scheme: scheme,
                host: host,
                port: (object["proxyPort"] as? NSNumber)?.intValue ?? scheme.defaultPort,
                username: object["proxyUsername"] as? String ?? ""
            )
            return settings.isValid ? settings : nil
        }
        guard let legacy = object["proxy"] as? String, !legacy.isEmpty,
              let parsed = ProxySettings.parse(legacy) else {
            return nil
        }
        if !parsed.password.isEmpty {
            ProxyCredentialStore.setPassword(parsed.password, for: accountID)
        }
        return parsed.settings
    }

    /// Tolerant decoders: damaged group/thread data degrades to empty
    /// instead of blocking account loading.
    private static func decodeWorkGroups(_ raw: String?) -> [WorkGroup] {
        guard let raw, let data = raw.data(using: .utf8),
              let groups = try? JSONDecoder().decode([WorkGroup].self, from: data) else {
            return []
        }
        return Array(groups.prefix(100))
    }

    private static func decodeMergedThreads(_ raw: String?) -> [MergedThreadRecord] {
        guard let raw, let data = raw.data(using: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let threads = try? decoder.decode([MergedThreadRecord].self, from: data) else {
            return []
        }
        return Array(threads.prefix(1000))
    }

    private func migrateFromUserDefaults() -> Bool {
        struct LegacyAccount: Codable {
            var id: UUID
            var name: String
            var colorHex: String
        }
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: "accounts.v1"),
              let legacy = try? JSONDecoder().decode([LegacyAccount].self, from: data),
              !legacy.isEmpty else {
            return false
        }
        accounts = legacy.enumerated().map { index, item in
            Account(id: item.id, seq: Int64(index + 1), name: item.name, colorHex: item.colorHex)
        }
        nextSeq = Int64(legacy.count + 1)
        if let saved = defaults.string(forKey: "selectedAccountID.v1"),
           let uuid = UUID(uuidString: saved),
           accounts.contains(where: { $0.id == uuid }) {
            selectedAccountID = uuid
        } else {
            selectedAccountID = accounts.first?.id
        }
        needsInitialPersist = true
        defaults.removeObject(forKey: "accounts.v1")
        defaults.removeObject(forKey: "selectedAccountID.v1")
        return true
    }

    private func archiveCorruptFile(_ url: URL) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let destination = supportDirectory.appendingPathComponent(
            "accounts.json.corrupt.\(stamp)-\(UUID().uuidString.prefix(8))"
        )
        try? fileManager.copyItem(at: url, to: destination)
    }

    // MARK: - Persisting

    private func serializeState(
        accounts candidateAccounts: [Account],
        selectedID: UUID?,
        nextSeq candidateNextSeq: Int64,
        groups candidateGroups: [WorkGroup]? = nil,
        threads candidateThreads: [MergedThreadRecord]? = nil,
        taskBoard candidateTaskBoard: Bool? = nil
    ) -> Data? {
        let inner: [[String: Any]] = candidateAccounts.map { account in
            var entry: [String: Any] = [
                "id": account.id.uuidString,
                "seq": NSNumber(value: account.seq),
                "name": account.name,
                "nameCustom": account.nameIsCustom,
                "identity": account.identity ?? "",
                "avatar": account.avatarText,
                "avatarImage": account.avatarImageFileName ?? "",
                "avatarImageSource": account.avatarImageSource.rawValue,
                "autoAvatarURLHash": account.autoAvatarURLHash ?? "",
                "colorHex": account.colorHex,
                // Sanitized URL only; the password is in the Keychain.
                "proxy": account.proxy,
                "forceProxy": account.forceProxy,
                "tags": account.tags
            ]
            if let settings = account.proxySettings {
                entry["proxyScheme"] = settings.scheme.rawValue
                entry["proxyHost"] = settings.host
                entry["proxyPort"] = NSNumber(value: settings.port)
                entry["proxyUsername"] = settings.username
            }
            return entry
        }
        guard let innerData = try? JSONSerialization.data(withJSONObject: inner),
              let listString = String(data: innerData, encoding: .utf8) else {
            return nil
        }
        var root: [String: Any] = [
            "list": listString,
            "nextId": NSNumber(value: candidateNextSeq),
            "currentId": selectedID?.uuidString ?? "",
            "themeMode": themeMode.rawValue,
            "language": languageMode.rawValue,
            "autoApproveLevel": NSNumber(value: autoApproveLevel),
            "autoApprove": autoApproveLevel > 0,
            "taskBoardEnabled": candidateTaskBoard ?? taskBoardEnabled,
            "liquidGlassEnabled": liquidGlassEnabled,
            "lastUpdateCheckAt": NSNumber(value: lastUpdateCheckAt)
        ]
        if let groupsData = try? JSONEncoder().encode(candidateGroups ?? workGroups),
           let groupsString = String(data: groupsData, encoding: .utf8) {
            root["workGroups"] = groupsString
        }
        let threadEncoder = JSONEncoder()
        threadEncoder.dateEncodingStrategy = .iso8601
        if let threadsData = try? threadEncoder.encode(candidateThreads ?? mergedThreads),
           let threadsString = String(data: threadsData, encoding: .utf8) {
            root["mergedThreads"] = threadsString
        }
        if let pendingListPrev {
            root["list_prev"] = pendingListPrev
        }
        if let pendingListCorrupt {
            root["list_corrupt"] = pendingListCorrupt
        }
        return try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    /// Atomic write: tmp file + fsync + rename over the destination.
    private func atomicWrite(_ data: Data, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp-\(UUID().uuidString.prefix(8))")
        do {
            try data.write(to: tmp, options: [])
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.synchronize()
            try handle.close()
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: tmp)
            } else {
                try fileManager.moveItem(at: tmp, to: url)
            }
        } catch {
            try? fileManager.removeItem(at: tmp)
            throw error
        }
    }

    /// Persists a candidate state. The currently committed state is rotated
    /// into the .bak file first, so a failed candidate never becomes the
    /// backup. Returns false (and publishes an error) without changing the
    /// in-memory state when writing fails.
    @discardableResult
    private func commit(
        accounts candidateAccounts: [Account],
        selectedID: UUID?,
        nextSeq candidateNextSeq: Int64,
        groups candidateGroups: [WorkGroup]? = nil,
        threads candidateThreads: [MergedThreadRecord]? = nil,
        taskBoard candidateTaskBoard: Bool? = nil
    ) -> Bool {
        // Strict write validation.
        var seen = Set<UUID>()
        for account in candidateAccounts {
            guard seen.insert(account.id).inserted,
                  !account.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                saveError = t("save_failed")
                return false
            }
        }
        // The previous good list becomes list_prev in this same write.
        if let currentList = currentListString() {
            pendingListPrev = currentList
        }
        guard let data = serializeState(
            accounts: candidateAccounts,
            selectedID: selectedID,
            nextSeq: candidateNextSeq,
            groups: candidateGroups,
            threads: candidateThreads,
            taskBoard: candidateTaskBoard
        ) else {
            saveError = t("save_failed")
            return false
        }
        do {
            if let committed = serializeState(
                accounts: accounts,
                selectedID: selectedAccountID,
                nextSeq: nextSeq
            ), fileManager.fileExists(atPath: mainFileURL.path) {
                try atomicWrite(committed, to: backupFileURL)
            }
            try atomicWrite(data, to: mainFileURL)
        } catch {
            saveError = t("save_failed")
            return false
        }
        accounts = candidateAccounts
        selectedAccountID = selectedID
        nextSeq = candidateNextSeq
        if let candidateGroups {
            workGroups = candidateGroups
        }
        if let candidateThreads {
            mergedThreads = candidateThreads
        }
        if let candidateTaskBoard {
            taskBoardEnabled = candidateTaskBoard
        }
        return true
    }

    private func currentListString() -> String? {
        guard let data = try? Data(contentsOf: mainFileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return root["list"] as? String
    }

    @discardableResult
    private func persist() -> Bool {
        commit(accounts: accounts, selectedID: selectedAccountID, nextSeq: nextSeq)
    }

    // MARK: - Account mutations

    func selectAccount(id: UUID) {
        guard accounts.contains(where: { $0.id == id }), selectedAccountID != id else { return }
        commit(accounts: accounts, selectedID: id, nextSeq: nextSeq)
    }

    @discardableResult
    func addAccount(draft: AccountDraft) -> Account? {
        // Empty name field = automatic: default name for storage, the
        // detected email/phone takes over the display after sign-in.
        let customName = draft.trimmedName
        var account = Account(
            seq: nextSeq,
            name: customName.isEmpty
                ? defaultAccountName(index: Int(nextSeq))
                : customName,
            nameIsCustom: !customName.isEmpty,
            avatarText: String(draft.avatarText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2)),
            colorHex: draft.colorHex,
            tags: draft.parsedTags,
            proxySettings: draft.draftProxySettings,
            forceProxy: draft.forceProxy
        )
        if let imageData = draft.newAvatarImageData {
            account.avatarImageFileName = saveAvatarImage(
                data: imageData,
                accountID: account.id,
                extension: draft.newAvatarImageExtension
            )
            // A hand-picked image is custom even if saving the file
            // failed: automatic fetching must not second-guess it.
            account.avatarImageSource = .custom
            account.autoAvatarURLHash = nil
        }
        var candidate = accounts
        candidate.append(account)
        guard commit(accounts: candidate, selectedID: account.id, nextSeq: nextSeq + 1) else {
            if let fileName = account.avatarImageFileName {
                deleteAvatarImage(fileName: fileName)
            }
            return nil
        }
        if !ProxyCredentialStore.setPassword(
            draft.proxyEnabled ? draft.proxyPassword : "",
            for: account.id
        ) {
            saveError = t("proxy_password_save_failed")
        }
        proxyRevision += 1
        return account
    }

    @discardableResult
    func updateAccount(draft: AccountDraft) -> Bool {
        guard let id = draft.id,
              let index = accounts.firstIndex(where: { $0.id == id }) else {
            return false
        }
        var candidate = accounts
        var account = candidate[index]
        // Empty name field restores automatic display (detected
        // identity, else default name); a typed name is user-chosen
        // and is never overwritten by identity detection.
        if draft.trimmedName.isEmpty {
            account.name = defaultAccountName(index: Int(account.seq))
            account.nameIsCustom = false
        } else {
            account.name = draft.trimmedName
            account.nameIsCustom = true
        }
        account.avatarText = String(
            draft.avatarText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2)
        )
        account.colorHex = draft.colorHex
        account.tags = draft.parsedTags
        let oldProxySettings = account.proxySettings
        let oldProxyPassword = ProxyCredentialStore.password(for: id)
        account.proxySettings = draft.draftProxySettings
        account.forceProxy = draft.forceProxy

        var newFileName: String?
        if let imageData = draft.newAvatarImageData {
            newFileName = saveAvatarImage(
                data: imageData,
                accountID: id,
                extension: draft.newAvatarImageExtension
            )
            account.avatarImageFileName = newFileName
            account.avatarImageSource = .custom
            account.autoAvatarURLHash = nil
        } else if draft.restoreAutoAvatar {
            // Back to automatic: drop the custom image and forget
            // the last fetched URL so the next probe refetches even
            // if the Muse avatar URL is unchanged.
            account.avatarImageFileName = nil
            account.avatarImageSource = .auto
            account.autoAvatarURLHash = nil
        } else if draft.removeAvatarImage {
            // Explicit removal keeps the letter tile: mark custom
            // with no image so automatic fetching stays off until
            // the user restores the automatic avatar.
            account.avatarImageFileName = nil
            account.avatarImageSource = .custom
            account.autoAvatarURLHash = nil
        }
        candidate[index] = account

        guard commit(accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq) else {
            if let newFileName {
                deleteAvatarImage(fileName: newFileName)
            }
            return false
        }
        // Clean up the replaced/removed image only after a successful save.
        if let old = draft.existingAvatarImageFileName, old != account.avatarImageFileName {
            deleteAvatarImage(fileName: old)
        }
        let newPassword = draft.proxyEnabled ? draft.proxyPassword : ""
        if !ProxyCredentialStore.setPassword(newPassword, for: id) {
            saveError = t("proxy_password_save_failed")
        }
        if oldProxySettings != account.proxySettings || oldProxyPassword != newPassword {
            proxyRevision += 1
        }
        return true
    }

    func deleteAccount(id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        let removed = accounts[index]
        var candidate = accounts
        candidate.remove(at: index)
        let newSelection = selectedAccountID == id ? candidate.first?.id : selectedAccountID
        // Keep the group (its threads become visibly invalid) unless it
        // has no members left at all.
        let candidateGroups = workGroups.compactMap { group -> WorkGroup? in
            var updated = group
            updated.memberIDs.removeAll { $0 == id }
            return updated.memberIDs.isEmpty ? nil : updated
        }
        let candidateThreads = mergedThreads.map { record -> MergedThreadRecord in
            guard record.accountID == id else { return record }
            var updated = record
            updated.invalidReason = .accountDeleted
            return updated
        }
        guard commit(
            accounts: candidate,
            selectedID: newSelection,
            nextSeq: nextSeq,
            groups: candidateGroups,
            threads: candidateThreads
        ) else {
            return
        }
        loginStates.removeValue(forKey: id)
        CredentialService.clearPendingCookies(for: id)
        ProxyCredentialStore.clearPassword(for: id)
        if let fileName = removed.avatarImageFileName {
            deleteAvatarImage(fileName: fileName)
        }
        // Give SwiftUI a moment to drop the web view before deleting the
        // persistent data store; retry while WebKit still holds it.
        // Explicit @MainActor: WKWebsiteDataStore.remove(forIdentifier:)
        // must not run on a background executor.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            for attempt in 0..<5 {
                do {
                    try await WKWebsiteDataStore.remove(forIdentifier: id)
                    break
                } catch {
                    if attempt < 4 {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
            }
        }
    }

    func moveAccounts(fromOffsets: IndexSet, toOffset: Int) {
        var candidate = accounts
        candidate.move(fromOffsets: fromOffsets, toOffset: toOffset)
        commit(accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq)
    }

    /// Appends imported accounts with fresh IDs; never overwrites existing
    /// accounts and keeps the current selection (unless the list was empty).
    func importAccounts(_ imported: [CredentialService.ImportedAccount]) -> [Account] {
        var candidate = accounts
        var created: [Account] = []
        var seq = nextSeq
        var writtenFiles: [String] = []
        var importedPasswords: [(UUID, String)] = []
        var sawInvalidProxy = false

        for item in imported.prefix(200) {
            let archive = item.archive
            let parsedProxy = ProxySettings.parse(archive.proxy)
            if parsedProxy == nil, !archive.proxy.isEmpty {
                sawInvalidProxy = true
            }
            var account = Account(
                seq: seq,
                name: archive.name,
                // A default-looking archive name stays automatic so the
                // detected identity can take over the display; anything
                // else counts as user-chosen on the source device.
                nameIsCustom: !Account.isDefaultName(archive.name),
                avatarText: String(archive.avatar.prefix(2)),
                colorHex: AccountPalette.colors[candidate.count % AccountPalette.colors.count],
                tags: archive.tags,
                proxySettings: parsedProxy?.settings,
                forceProxy: archive.forceProxy
            )
            if let parsedProxy, parsedProxy.settings != nil {
                importedPasswords.append((account.id, parsedProxy.password))
            }
            seq += 1
            if let imageData = item.avatarImageData, imageData.count <= 5 * 1024 * 1024 {
                let ext = archive.avatarExtension
                    .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    .lowercased()
                if let fileName = saveAvatarImage(
                    data: imageData,
                    accountID: account.id,
                    extension: ext.isEmpty ? "jpg" : ext
                ) {
                    account.avatarImageFileName = fileName
                    // Imported images are user-chosen on the source
                    // device; automatic fetching must not replace
                    // them (restore-auto in the edit sheet opts back).
                    account.avatarImageSource = .custom
                    writtenFiles.append(fileName)
                }
            }
            candidate.append(account)
            created.append(account)
        }

        let selection = selectedAccountID ?? created.first?.id
        guard commit(accounts: candidate, selectedID: selection, nextSeq: seq) else {
            writtenFiles.forEach { deleteAvatarImage(fileName: $0) }
            return []
        }
        var passwordFailed = false
        for (accountID, password) in importedPasswords {
            if !ProxyCredentialStore.setPassword(password, for: accountID) {
                passwordFailed = true
            }
        }
        if passwordFailed {
            saveError = t("proxy_password_save_failed")
        } else if sawInvalidProxy {
            saveError = t("proxy_invalid_imported")
        }
        if !importedPasswords.isEmpty {
            proxyRevision += 1
        }
        return created
    }

    // MARK: - Work groups

    var ungroupedAccounts: [Account] {
        let grouped = Set(workGroups.flatMap(\.memberIDs))
        return accounts.filter { !grouped.contains($0.id) }
    }

    func group(forAccountID accountID: UUID) -> WorkGroup? {
        workGroups.first { $0.memberIDs.contains(accountID) }
    }

    func members(of group: WorkGroup) -> [Account] {
        group.memberIDs.compactMap { id in accounts.first { $0.id == id } }
    }

    @discardableResult
    func createGroup(draft: WorkGroupDraft) -> WorkGroup? {
        guard draft.isValid(isNew: true) else { return nil }
        let alreadyGrouped = Set(workGroups.flatMap(\.memberIDs))
        let memberIDs = accounts.map(\.id).filter {
            draft.memberIDs.contains($0) && !alreadyGrouped.contains($0)
        }
        guard memberIDs.count >= 2 else {
            saveError = t("group_member_conflict")
            return nil
        }
        let group = WorkGroup(
            name: draft.trimmedName,
            memberIDs: memberIDs,
            colorHex: draft.colorHex,
            tags: draft.parsedTags
        )
        guard commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            groups: workGroups + [group]
        ) else {
            return nil
        }
        return group
    }

    @discardableResult
    func updateGroup(draft: WorkGroupDraft) -> Bool {
        guard let groupID = draft.id,
              let index = workGroups.firstIndex(where: { $0.id == groupID }),
              draft.isValid(isNew: false) else {
            return false
        }
        let otherGrouped = Set(
            workGroups.filter { $0.id != groupID }.flatMap(\.memberIDs)
        )
        let memberIDs = accounts.map(\.id).filter {
            draft.memberIDs.contains($0) && !otherGrouped.contains($0)
        }
        guard !memberIDs.isEmpty else {
            saveError = t("group_member_conflict")
            return false
        }
        let oldMembers = Set(workGroups[index].memberIDs)
        let newMembers = Set(memberIDs)
        var candidateGroups = workGroups
        candidateGroups[index].name = draft.trimmedName
        candidateGroups[index].memberIDs = memberIDs
        candidateGroups[index].colorHex = draft.colorHex
        candidateGroups[index].tags = draft.parsedTags
        let candidateThreads = mergedThreads.map { record -> MergedThreadRecord in
            guard record.groupID == groupID else { return record }
            var updated = record
            if oldMembers.contains(record.accountID),
               !newMembers.contains(record.accountID),
               accounts.contains(where: { $0.id == record.accountID }) {
                updated.invalidReason = .memberRemoved
            } else if newMembers.contains(record.accountID),
                      updated.invalidReason == .memberRemoved {
                updated.invalidReason = nil
            }
            return updated
        }
        return commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            groups: candidateGroups,
            threads: candidateThreads
        )
    }

    func deleteGroup(id: UUID) {
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            groups: workGroups.filter { $0.id != id },
            threads: mergedThreads.filter { $0.groupID != id }
        )
    }

    /// Re-adds a removed member (one-click recovery for invalid threads).
    @discardableResult
    func rejoinGroup(groupID: UUID, accountID: UUID) -> Bool {
        guard let group = workGroups.first(where: { $0.id == groupID }),
              accounts.contains(where: { $0.id == accountID }),
              self.group(forAccountID: accountID) == nil else {
            return false
        }
        var draft = WorkGroupDraft(group: group)
        draft.memberIDs.insert(accountID)
        return updateGroup(draft: draft)
    }

    // MARK: - Merged thread registry

    func threads(for groupID: UUID) -> [MergedThreadRecord] {
        mergedThreads
            .filter { $0.groupID == groupID }
            .sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    /// Stored invalid reason wins; signed-out is derived live so it
    /// clears itself after the user signs in again.
    func effectiveInvalidReason(for record: MergedThreadRecord) -> ThreadInvalidReason? {
        if let stored = record.invalidReason {
            return stored
        }
        guard accounts.contains(where: { $0.id == record.accountID }) else {
            return .accountDeleted
        }
        guard let group = workGroups.first(where: { $0.id == record.groupID }),
              group.memberIDs.contains(record.accountID) else {
            return .memberRemoved
        }
        if loginStates[record.accountID] == .loggedOut {
            return .accountLoggedOut
        }
        return nil
    }

    func recordScannedThreads(
        groupID: UUID,
        account: Account,
        scanned: [ScannedThread],
        pageNotFound: Bool,
        currentURLString: String?
    ) {
        guard workGroups.contains(where: { $0.id == groupID }) else { return }
        var candidate = mergedThreads
        let now = Date()
        for item in scanned.prefix(25) {
            let normalized = MergedThreadRecord.normalizedURLString(item.urlString)
            guard let url = URL(string: normalized), URLPolicy.isMuseHost(url.host) else {
                continue
            }
            let recordID = MergedThreadRecord.makeID(
                accountID: account.id,
                urlString: normalized
            )
            if let index = candidate.firstIndex(where: { $0.id == recordID }) {
                candidate[index].groupID = groupID
                candidate[index].accountName = account.displayName
                if !item.title.isEmpty {
                    candidate[index].title = item.title
                }
                candidate[index].urlString = normalized
                candidate[index].lastSeenAt = now
                if candidate[index].invalidReason == .memberRemoved
                    || candidate[index].invalidReason == .threadMissing {
                    candidate[index].invalidReason = nil
                }
            } else {
                candidate.append(MergedThreadRecord(
                    id: recordID,
                    groupID: groupID,
                    accountID: account.id,
                    accountName: account.displayName,
                    title: item.title,
                    urlString: normalized,
                    lastSeenAt: now,
                    invalidReason: nil
                ))
            }
        }
        if pageNotFound, let currentURLString {
            let normalized = MergedThreadRecord.normalizedURLString(currentURLString)
            let recordID = MergedThreadRecord.makeID(
                accountID: account.id,
                urlString: normalized
            )
            if let index = candidate.firstIndex(where: { $0.id == recordID }) {
                candidate[index].invalidReason = .threadMissing
            }
        }
        // Cap per group at the 80 most recently seen, per spec.
        let groupRecords = candidate
            .filter { $0.groupID == groupID }
            .sorted { $0.lastSeenAt > $1.lastSeenAt }
        if groupRecords.count > 80 {
            let keep = Set(groupRecords.prefix(80).map(\.id))
            candidate = candidate.filter {
                $0.groupID != groupID || keep.contains($0.id)
            }
        }
        guard candidate != mergedThreads else { return }
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            threads: candidate
        )
    }

    func removeThread(id: String) {
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            threads: mergedThreads.filter { $0.id != id }
        )
    }

    func clearThreadInvalid(id: String) {
        let candidate = mergedThreads.map { record -> MergedThreadRecord in
            guard record.id == id else { return record }
            var updated = record
            updated.invalidReason = nil
            return updated
        }
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            threads: candidate
        )
    }

    // MARK: - Settings

    func setThemeMode(_ mode: ThemeMode) {
        themeMode = mode
        persist()
    }

    func setLanguageMode(_ mode: LanguageMode) {
        languageMode = mode
        persist()
    }

    func setAutoApproveLevel(_ level: Int) {
        autoApproveLevel = min(1, max(0, level))
        persist()
    }

    func setLiquidGlassEnabled(_ enabled: Bool) {
        liquidGlassEnabled = enabled
        persist()
    }

    func setTaskBoardEnabled(_ enabled: Bool) {
        commit(
            accounts: accounts,
            selectedID: selectedAccountID,
            nextSeq: nextSeq,
            taskBoard: enabled
        )
    }

    func noteUpdateCheck(info: UpdateChecker.UpdateInfo?) {
        lastUpdateCheckAt = Int64(Date().timeIntervalSince1970 * 1000)
        updateInfo = info
        persist()
    }

    var updateCheckDue: Bool {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        return now - lastUpdateCheckAt >= 24 * 60 * 60 * 1000
    }

    // MARK: - Login state

    func refreshLoginStates() {
        for account in accounts {
            refreshLoginState(id: account.id)
        }
    }

    func refreshLoginState(id: UUID) {
        Task { @MainActor in
            let state = await CookieService.loginState(for: id)
            loginStates[id] = state
        }
    }

    /// Stores a freshly detected sign-in identity (email/phone).
    /// Persists through the normal commit path (backup rotation
    /// included) and only when the value actually changed, so probe
    /// results never churn the file. A user-chosen name is untouched;
    /// identity only drives the display of automatic accounts.
    func applyDetectedIdentity(id: UUID, identity: String) {
        let cleaned = identity.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 128,
              let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].identity != cleaned else {
            return
        }
        var candidate = accounts
        candidate[index].identity = cleaned
        commit(accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq)
    }

    // MARK: - Avatar images

    /// Stores a freshly fetched automatic (Muse assistant) avatar.
    /// Re-checks the source at apply time so a custom avatar chosen
    /// while the fetch was in flight always wins; an unchanged URL
    /// hash with the image already on disk is a no-op. Persists
    /// through the normal commit path and deletes the replaced
    /// file only after a successful save.
    func applyAutoAvatar(
        id: UUID, imageData: Data, imageExtension: String, sourceURLHash: String
    ) {
        guard imageData.count <= 5 * 1024 * 1024,
              UIImage(data: imageData) != nil,
              let index = accounts.firstIndex(where: { $0.id == id }),
              accounts[index].avatarImageSource == .auto else {
            return
        }
        if accounts[index].autoAvatarURLHash == sourceURLHash,
           let existing = accounts[index].avatarImageFileName,
           avatarImageData(fileName: existing) != nil {
            return
        }
        guard let fileName = saveAvatarImage(
            data: imageData, accountID: id, extension: imageExtension
        ) else {
            return
        }
        let oldFileName = accounts[index].avatarImageFileName
        var candidate = accounts
        candidate[index].avatarImageFileName = fileName
        candidate[index].avatarImageSource = .auto
        candidate[index].autoAvatarURLHash = sourceURLHash
        guard commit(
            accounts: candidate, selectedID: selectedAccountID, nextSeq: nextSeq
        ) else {
            if fileName != oldFileName {
                deleteAvatarImage(fileName: fileName)
            }
            return
        }
        if let oldFileName, oldFileName != fileName {
            deleteAvatarImage(fileName: oldFileName)
        }
    }

    /// Content-addressed avatar file: `<accountID>-<SHA256 hex>.<ext>`.
    private func saveAvatarImage(data: Data, accountID: UUID, extension ext: String) -> String? {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02X", $0) }.joined()
        let safeExtension = ext.lowercased().filter { $0.isLetter || $0.isNumber }
        let fileName = "\(accountID.uuidString)-\(hex).\(safeExtension.isEmpty ? "jpg" : safeExtension)"
        let url = avatarsDirectory.appendingPathComponent(fileName)
        do {
            if !fileManager.fileExists(atPath: url.path) {
                try data.write(to: url, options: [.atomic])
            }
            return fileName
        } catch {
            return nil
        }
    }

    private func deleteAvatarImage(fileName: String) {
        avatarCache.removeValue(forKey: fileName)
        try? fileManager.removeItem(
            at: avatarsDirectory.appendingPathComponent((fileName as NSString).lastPathComponent)
        )
    }

    func avatarImageData(fileName: String) -> Data? {
        try? Data(contentsOf: avatarsDirectory.appendingPathComponent(
            (fileName as NSString).lastPathComponent
        ))
    }

    func avatarImage(for account: Account) -> UIImage? {
        guard let fileName = account.avatarImageFileName else { return nil }
        if let cached = avatarCache[fileName] {
            return cached
        }
        guard let data = avatarImageData(fileName: fileName),
              let image = UIImage(data: data) else {
            return nil
        }
        avatarCache[fileName] = image
        return image
    }

    private func defaultAccountName(index: Int) -> String {
        L10n.resolvedLanguage(.system) == .zh ? "账号 \(index)" : "Account \(index)"
    }
}
