import Combine
import Foundation
import WebKit

final class AccountStore: ObservableObject {
    @Published private(set) var accounts: [Account]
    @Published var selectedAccountID: UUID {
        didSet {
            defaults.set(selectedAccountID.uuidString, forKey: Keys.selectedAccountID)
        }
    }

    private let defaults: UserDefaults

    private enum Keys {
        static let accounts = "accounts.v1"
        static let selectedAccountID = "selectedAccountID.v1"
    }

    private static let colorPalette = [
        "2563EB", // blue
        "059669", // green
        "D97706", // amber
        "DC2626", // red
        "7C3AED", // purple
        "DB2777", // pink
        "0891B2", // cyan
        "4D7C0F"  // lime
    ]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let loadedAccounts = Self.loadAccounts(from: defaults)
        if loadedAccounts.isEmpty {
            let defaultAccount = Account(name: "账号 1", colorHex: Self.colorPalette[0])
            self.accounts = [defaultAccount]
            self.selectedAccountID = defaultAccount.id
            saveAccounts()
            defaults.set(defaultAccount.id.uuidString, forKey: Keys.selectedAccountID)
        } else {
            self.accounts = loadedAccounts
            if let savedIDString = defaults.string(forKey: Keys.selectedAccountID),
               let savedID = UUID(uuidString: savedIDString),
               loadedAccounts.contains(where: { $0.id == savedID }) {
                self.selectedAccountID = savedID
            } else {
                self.selectedAccountID = loadedAccounts[0].id
            }
        }
    }

    var selectedAccount: Account {
        accounts.first(where: { $0.id == selectedAccountID }) ?? accounts[0]
    }

    @discardableResult
    func addAccount(name: String) -> Account {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmedName.isEmpty ? "账号 \(accounts.count + 1)" : trimmedName
        let colorHex = Self.colorPalette[accounts.count % Self.colorPalette.count]
        let account = Account(name: finalName, colorHex: colorHex)
        accounts.append(account)
        saveAccounts()
        return account
    }

    func renameAccount(id: UUID, name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              let index = accounts.firstIndex(where: { $0.id == id }) else {
            return
        }
        accounts[index].name = trimmedName
        saveAccounts()
    }

    func deleteAccount(id: UUID) {
        guard accounts.count > 1,
              let index = accounts.firstIndex(where: { $0.id == id }) else {
            return
        }

        accounts.remove(at: index)
        if selectedAccountID == id {
            selectedAccountID = accounts[0].id
        }
        saveAccounts()

        // Give SwiftUI a moment to remove the account's WKWebView from the
        // hierarchy before asking WebKit to delete its persistent data store.
        Task {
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

    private func saveAccounts() {
        guard let data = try? JSONEncoder().encode(accounts) else {
            return
        }
        defaults.set(data, forKey: Keys.accounts)
    }

    private static func loadAccounts(from defaults: UserDefaults) -> [Account] {
        guard let data = defaults.data(forKey: Keys.accounts),
              let decodedAccounts = try? JSONDecoder().decode([Account].self, from: data) else {
            return []
        }
        return decodedAccounts
    }
}
