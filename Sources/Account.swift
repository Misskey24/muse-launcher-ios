import Foundation
import SwiftUI

/// One Muse account profile. Each account owns an isolated
/// WKWebsiteDataStore keyed by `id` (iOS 17+).
struct Account: Identifiable, Codable, Equatable {
    var id: UUID
    /// Monotonic sequence number, never reused after deletion.
    var seq: Int64
    var name: String
    /// True when the user typed the name themselves. A custom name always
    /// wins over the detected identity and is never auto-overwritten.
    var nameIsCustom: Bool
    /// Detected sign-in identity (registered email or phone number),
    /// shown instead of the default name. Local only, never exported
    /// as-is into .musecred (see `credentialExportName`).
    var identity: String?
    /// Short text avatar (<= 2 grapheme clusters). Empty means derive from name.
    var avatarText: String
    /// File name only (relative to Application Support/Avatars), never a path.
    var avatarImageFileName: String?
    var colorHex: String
    var tags: [String]
    /// Per-account proxy endpoint (password lives in the Keychain).
    /// nil means direct connection.
    var proxySettings: ProxySettings?
    var forceProxy: Bool

    /// Sanitized proxy URL (never contains a password), kept for
    /// accounts.json compatibility.
    var proxy: String {
        proxySettings?.sanitizedURLString ?? ""
    }

    init(
        id: UUID = UUID(),
        seq: Int64 = 0,
        name: String,
        nameIsCustom: Bool = false,
        identity: String? = nil,
        avatarText: String = "",
        avatarImageFileName: String? = nil,
        colorHex: String,
        tags: [String] = [],
        proxySettings: ProxySettings? = nil,
        forceProxy: Bool = false
    ) {
        self.id = id
        self.seq = seq
        self.name = name
        self.nameIsCustom = nameIsCustom
        self.identity = identity
        self.avatarText = avatarText
        self.avatarImageFileName = avatarImageFileName
        self.colorHex = colorHex
        self.tags = tags
        self.proxySettings = proxySettings
        self.forceProxy = forceProxy
    }

    private enum CodingKeys: String, CodingKey {
        case id, seq, name, nameCustom, identity, avatarText, avatarImageFileName, colorHex, tags
        case proxy, proxyScheme, proxyHost, proxyPort, proxyUsername, forceProxy
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        seq = try container.decodeIfPresent(Int64.self, forKey: .seq) ?? 0
        name = try container.decode(String.self, forKey: .name)
        // Older records have no flag: a default-looking name counts as
        // not custom, anything else as user-chosen.
        nameIsCustom = try container.decodeIfPresent(Bool.self, forKey: .nameCustom)
            ?? !Account.isDefaultName(name)
        identity = try container.decodeIfPresent(String.self, forKey: .identity)
            .flatMap { $0.isEmpty ? nil : $0 }
        avatarText = try container.decodeIfPresent(String.self, forKey: .avatarText) ?? ""
        avatarImageFileName = try container.decodeIfPresent(String.self, forKey: .avatarImageFileName)
        colorHex = try container.decodeIfPresent(String.self, forKey: .colorHex) ?? "2563EB"
        tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        if let schemeText = try container.decodeIfPresent(String.self, forKey: .proxyScheme),
           let scheme = ProxySettings.Scheme(rawValue: schemeText),
           let host = try container.decodeIfPresent(String.self, forKey: .proxyHost) {
            proxySettings = ProxySettings(
                scheme: scheme,
                host: host,
                port: try container.decodeIfPresent(Int.self, forKey: .proxyPort)
                    ?? scheme.defaultPort,
                username: try container.decodeIfPresent(String.self, forKey: .proxyUsername) ?? ""
            )
        } else if let legacy = try container.decodeIfPresent(String.self, forKey: .proxy) {
            // Legacy full URL; any embedded password is dropped here and
            // migrated to the Keychain by AccountStore's file parser.
            proxySettings = ProxySettings.parse(legacy)?.settings
        } else {
            proxySettings = nil
        }
        forceProxy = try container.decodeIfPresent(Bool.self, forKey: .forceProxy) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(seq, forKey: .seq)
        try container.encode(name, forKey: .name)
        try container.encode(nameIsCustom, forKey: .nameCustom)
        try container.encodeIfPresent(identity, forKey: .identity)
        try container.encode(avatarText, forKey: .avatarText)
        try container.encodeIfPresent(avatarImageFileName, forKey: .avatarImageFileName)
        try container.encode(colorHex, forKey: .colorHex)
        try container.encode(tags, forKey: .tags)
        try container.encode(proxy, forKey: .proxy)
        if let proxySettings {
            try container.encode(proxySettings.scheme.rawValue, forKey: .proxyScheme)
            try container.encode(proxySettings.host, forKey: .proxyHost)
            try container.encode(proxySettings.port, forKey: .proxyPort)
            try container.encode(proxySettings.username, forKey: .proxyUsername)
        }
        try container.encode(forceProxy, forKey: .forceProxy)
    }

    /// Name shown everywhere in the UI. Priority: user-chosen name >
    /// detected email/phone > default name ("账号 1" / "Account 1").
    var displayName: String {
        if nameIsCustom {
            return name
        }
        if let identity, !identity.isEmpty {
            return identity
        }
        return name
    }

    /// Name written into a .musecred export. The archive name is capped
    /// at 16 characters on the Windows side, so a full email must never
    /// land there: a custom name exports as-is; an auto account with a
    /// detected identity exports the email local part (or the phone
    /// number) truncated to 16; otherwise the stored default name.
    var credentialExportName: String {
        if nameIsCustom {
            return name
        }
        if let identity, !identity.isEmpty {
            let local = identity.split(separator: "@", maxSplits: 1)
                .first.map(String.init) ?? identity
            let clipped = String(local.prefix(16))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !clipped.isEmpty {
                return clipped
            }
        }
        return name
    }

    /// Whether a stored name looks like an auto-generated default
    /// ("账号 12" / "Account 12") rather than user-chosen.
    static func isDefaultName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["账号 ", "账号", "Account "] {
            if trimmed.hasPrefix(prefix) {
                let rest = trimmed.dropFirst(prefix.count)
                    .trimmingCharacters(in: .whitespaces)
                if !rest.isEmpty, rest.allSatisfy({ $0.isNumber }) {
                    return true
                }
            }
        }
        return false
    }

    /// Text shown in the avatar tile when no image avatar is set.
    var avatarDisplayText: String {
        let custom = avatarText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            return String(custom.prefix(2))
        }
        // First alphanumeric of the display name: for an email that is
        // the first letter of the local part; for a phone it skips "+".
        guard let first = displayName.first(where: { $0.isLetter || $0.isNumber }) else {
            return "m"
        }
        return String(first).uppercased()
    }

    var color: Color {
        Color(hex: colorHex)
    }

    func matches(query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty { return true }
        if name.lowercased().contains(q) { return true }
        if displayName.lowercased().contains(q) { return true }
        if let identity, identity.lowercased().contains(q) { return true }
        return tags.contains { $0.lowercased().contains(q) }
    }
}

/// Editable draft used by the add/edit form. Nothing is published to the
/// running configuration until the candidate state has been persisted.
struct AccountDraft {
    var id: UUID?
    var name: String = ""
    var avatarText: String = ""
    var colorHex: String = AccountPalette.colors[0]
    var tagsText: String = ""
    var proxyEnabled: Bool = false
    var proxyScheme: ProxySettings.Scheme = .http
    var proxyHost: String = ""
    var proxyPortText: String = ""
    var proxyUsername: String = ""
    var proxyPassword: String = ""
    var forceProxy: Bool = false
    /// Newly picked avatar image (already downscaled/re-encoded), if any.
    var newAvatarImageData: Data?
    var newAvatarImageExtension: String = "jpg"
    var removeAvatarImage: Bool = false
    var existingAvatarImageFileName: String?

    init() {}

    init(account: Account) {
        id = account.id
        // The name field only carries a user-chosen name. Empty means
        // "auto": display the detected identity, else the default name.
        // Clearing the field therefore restores automatic display.
        name = account.nameIsCustom ? account.name : ""
        avatarText = account.avatarText
        colorHex = account.colorHex
        tagsText = account.tags.joined(separator: ", ")
        if let settings = account.proxySettings {
            proxyEnabled = true
            proxyScheme = settings.scheme
            proxyHost = settings.host
            proxyPortText = String(settings.port)
            proxyUsername = settings.username
        }
        // Password is loaded from the Keychain by the edit view, never
        // from the account record itself.
        forceProxy = account.forceProxy
        existingAvatarImageFileName = account.avatarImageFileName
    }

    var parsedTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tagsText.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" }) {
            let tag = String(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { continue }
            let clipped = String(tag.prefix(8))
            let key = clipped.lowercased()
            if seen.insert(key).inserted {
                result.append(clipped)
            }
        }
        return result
    }

    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isValid: Bool {
        // Empty name is valid: the account keeps its default name and
        // shows the detected email/phone once signed in.
        trimmedName.count <= 16 && proxyIsValid
    }

    var proxyPort: Int {
        Int(proxyPortText.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? proxyScheme.defaultPort
    }

    var proxyIsValid: Bool {
        if forceProxy && !proxyEnabled { return false }
        guard proxyEnabled else { return true }
        let portText = proxyPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !portText.isEmpty, Int(portText) == nil { return false }
        return draftProxySettings?.isValid ?? false
    }

    var draftProxySettings: ProxySettings? {
        guard proxyEnabled else { return nil }
        return ProxySettings(
            scheme: proxyScheme,
            host: proxyHost.trimmingCharacters(in: .whitespacesAndNewlines),
            port: proxyPort,
            username: proxyUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

enum AccountPalette {
    static let colors = [
        "2563EB", // blue
        "059669", // green
        "D97706", // amber
        "DC2626", // red
        "7C3AED", // purple
        "DB2777", // pink
        "0891B2", // cyan
        "4D7C0F"  // lime
    ]
}

enum LoginState: Equatable {
    case loggedIn
    case loggedOut
    case unknown
}

extension Color {
    init(hex: String) {
        let cleanedHex = hex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")

        let value = cleanedHex.count == 6 ? (UInt64(cleanedHex, radix: 16) ?? 0x2563EB) : 0x2563EB
        let red = Double((value >> 16) & 0xFF) / 255.0
        let green = Double((value >> 8) & 0xFF) / 255.0
        let blue = Double(value & 0xFF) / 255.0
        self.init(red: red, green: green, blue: blue)
    }
}
