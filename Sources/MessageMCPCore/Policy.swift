import Foundation

public struct Policy: Codable, Sendable, Equatable {
    /// Hard upper bound (in days) for how far back messages can be read.
    public var maxLookbackDays: Int
    /// Default lookback window (in days) when caller omits `days`.
    public var defaultLookbackDays: Int
    /// Filter out verification code / OTP messages after decoding message body.
    public var filterOTP: Bool
    /// Filter out short-code / automated service senders (e.g. 106*, 5-6 digit codes, alphanumeric SMS senders).
    public var filterShortCodes: Bool
    /// When true, only chats/handles matching `allowedChatIdentifiers` or `allowedHandles` are visible.
    public var allowlistEnabled: Bool
    /// Optional explicit list of allowed chat identifiers (phone, email, or group `chat...` identifier).
    public var allowedChatIdentifiers: [String]
    /// Optional explicit list of allowed participant handles (phone or email).
    public var allowedHandles: [String]
    /// Optional blocklist of chat identifiers that are always hidden, even when `allowlistEnabled` is false.
    public var blockedChatIdentifiers: [String]
    /// Optional friendly display names keyed by chat identifier or handle (avoids granting Contacts access).
    public var contactAliases: [String: String]
    /// Maximum number of messages/chats returned per request.
    public var maxLimit: Int
    /// Maximum character length returned per message body (truncated with ellipsis if exceeded).
    public var maxMessageChars: Int

    public static let `default` = Policy(
        maxLookbackDays: 7,
        defaultLookbackDays: 7,
        filterOTP: true,
        filterShortCodes: false,
        allowlistEnabled: false,
        allowedChatIdentifiers: [],
        allowedHandles: [],
        blockedChatIdentifiers: [],
        contactAliases: [:],
        maxLimit: 50,
        maxMessageChars: 2000
    )

    public init(
        maxLookbackDays: Int = 7,
        defaultLookbackDays: Int = 7,
        filterOTP: Bool = true,
        filterShortCodes: Bool = false,
        allowlistEnabled: Bool = false,
        allowedChatIdentifiers: [String] = [],
        allowedHandles: [String] = [],
        blockedChatIdentifiers: [String] = [],
        contactAliases: [String: String] = [:],
        maxLimit: Int = 50,
        maxMessageChars: Int = 2000
    ) {
        self.maxLookbackDays = max(1, min(maxLookbackDays, 365))
        self.defaultLookbackDays = max(1, min(defaultLookbackDays, self.maxLookbackDays))
        self.filterOTP = filterOTP
        self.filterShortCodes = filterShortCodes
        self.allowlistEnabled = allowlistEnabled
        self.allowedChatIdentifiers = allowedChatIdentifiers
        self.allowedHandles = allowedHandles
        self.blockedChatIdentifiers = blockedChatIdentifiers
        self.contactAliases = contactAliases
        self.maxLimit = max(1, min(maxLimit, 200))
        self.maxMessageChars = max(100, min(maxMessageChars, 20_000))
    }

    enum CodingKeys: String, CodingKey {
        case maxLookbackDays = "max_lookback_days"
        case defaultLookbackDays = "default_lookback_days"
        case filterOTP = "filter_otp"
        case filterShortCodes = "filter_short_codes"
        case allowlistEnabled = "allowlist_enabled"
        case allowedChatIdentifiers = "allowed_chat_identifiers"
        case allowedHandles = "allowed_handles"
        case blockedChatIdentifiers = "blocked_chat_identifiers"
        case contactAliases = "contact_aliases"
        case maxLimit = "max_limit"
        case maxMessageChars = "max_message_chars"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let maxDays = try container.decodeIfPresent(Int.self, forKey: .maxLookbackDays) ?? Self.default.maxLookbackDays
        let defaultDays = try container.decodeIfPresent(Int.self, forKey: .defaultLookbackDays) ?? min(Self.default.defaultLookbackDays, maxDays)
        let filterOTP = try container.decodeIfPresent(Bool.self, forKey: .filterOTP) ?? Self.default.filterOTP
        let filterShortCodes = try container.decodeIfPresent(Bool.self, forKey: .filterShortCodes) ?? Self.default.filterShortCodes
        let allowlistEnabled = try container.decodeIfPresent(Bool.self, forKey: .allowlistEnabled) ?? Self.default.allowlistEnabled
        let allowedChats = try container.decodeIfPresent([String].self, forKey: .allowedChatIdentifiers) ?? []
        let allowedHandles = try container.decodeIfPresent([String].self, forKey: .allowedHandles) ?? []
        let blockedChats = try container.decodeIfPresent([String].self, forKey: .blockedChatIdentifiers) ?? []
        let aliases = try container.decodeIfPresent([String: String].self, forKey: .contactAliases) ?? [:]
        let maxLimit = try container.decodeIfPresent(Int.self, forKey: .maxLimit) ?? Self.default.maxLimit
        let maxChars = try container.decodeIfPresent(Int.self, forKey: .maxMessageChars) ?? Self.default.maxMessageChars

        self.init(
            maxLookbackDays: maxDays,
            defaultLookbackDays: defaultDays,
            filterOTP: filterOTP,
            filterShortCodes: filterShortCodes,
            allowlistEnabled: allowlistEnabled,
            allowedChatIdentifiers: allowedChats,
            allowedHandles: allowedHandles,
            blockedChatIdentifiers: blockedChats,
            contactAliases: aliases,
            maxLimit: maxLimit,
            maxMessageChars: maxChars
        )
    }

    public func effectiveLookbackDays(requested: Int?) -> Int {
        guard let requested else { return defaultLookbackDays }
        return max(1, min(requested, maxLookbackDays))
    }

    public func effectiveLimit(requested: Int?) -> Int {
        guard let requested else { return min(25, maxLimit) }
        return max(1, min(requested, maxLimit))
    }

    public func earliestAllowedDate(now: Date = Date(), requestedDays: Int? = nil) -> Date {
        let days = effectiveLookbackDays(requested: requestedDays)
        return now.addingTimeInterval(-Double(days) * 86_400.0)
    }

    public func clampAfterDate(_ after: Date?, now: Date = Date(), requestedDays: Int? = nil) -> Date {
        let hardFloor = now.addingTimeInterval(-Double(maxLookbackDays) * 86_400.0)
        let windowFloor = earliestAllowedDate(now: now, requestedDays: requestedDays)
        let effectiveFloor = max(hardFloor, windowFloor)
        if let after {
            return max(after, hardFloor)
        }
        return effectiveFloor
    }

    public func isChatAllowed(chatIdentifier: String, participants: [String] = []) -> Bool {
        let normalizedChat = Self.normalizeIdentifier(chatIdentifier)
        let blockedSet = Set(blockedChatIdentifiers.map(Self.normalizeIdentifier))
        if blockedSet.contains(normalizedChat) {
            return false
        }

        guard allowlistEnabled else {
            return true
        }

        let allowedChats = Set(allowedChatIdentifiers.map(Self.normalizeIdentifier))
        if allowedChats.contains(normalizedChat) {
            return true
        }

        let allowedHandleSet = Set(allowedHandles.map(Self.normalizeIdentifier))
        if !allowedHandleSet.isEmpty {
            if allowedHandleSet.contains(normalizedChat) {
                return true
            }
            for participant in participants where allowedHandleSet.contains(Self.normalizeIdentifier(participant)) {
                return true
            }
        }
        return false
    }

    public func isExplicitlyAllowedSender(_ sender: String) -> Bool {
        let normalized = Self.normalizeIdentifier(sender)
        let allowed = Set(allowedChatIdentifiers.map(Self.normalizeIdentifier))
            .union(allowedHandles.map(Self.normalizeIdentifier))
        return allowed.contains(normalized)
    }

    public func alias(for identifier: String) -> String? {
        if let exact = contactAliases[identifier] {
            return exact
        }
        let normalized = Self.normalizeIdentifier(identifier)
        for (key, value) in contactAliases where Self.normalizeIdentifier(key) == normalized {
            return value
        }
        return nil
    }

    public func truncateText(_ text: String) -> String {
        guard text.count > maxMessageChars else { return text }
        let prefix = text.prefix(maxMessageChars)
        return "\(prefix)... [truncated]"
    }

    public func summary(source: String, readingEnabled: Bool = true) -> PolicySummary {
        PolicySummary(
            helperVersion: BuildInfo.version,
            policySource: source,
            readingEnabled: readingEnabled,
            maxLookbackDays: maxLookbackDays,
            defaultLookbackDays: defaultLookbackDays,
            filterOTP: filterOTP,
            filterShortCodes: filterShortCodes,
            allowlistEnabled: allowlistEnabled,
            allowedChatCount: allowedChatIdentifiers.count,
            allowedHandleCount: allowedHandles.count,
            blockedChatCount: blockedChatIdentifiers.count,
            maxLimit: maxLimit,
            maxMessageChars: maxMessageChars,
            readOnly: true,
            attachmentsSupported: false
        )
    }

    public static func normalizeIdentifier(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("@") || trimmed.lowercased().hasPrefix("chat") {
            return trimmed.lowercased()
        }
        // Preserve leading '+' and digits for phone numbers
        let filtered = trimmed.filter { $0.isNumber || $0 == "+" }
        return filtered.isEmpty ? trimmed.lowercased() : filtered
    }

    public static var hardenedSystemPolicyURL: URL {
        URL(fileURLWithPath: "/Library/Application Support/MacMessageMCP/policy.json")
    }

    public static var defaultUserPolicyURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/mac-message-mcp/policy.json")
    }

    public static var defaultSocketPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/mac-message-mcp/helper.sock")
            .path
    }

    public static var defaultMessagesDBPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Messages/chat.db")
            .path
    }

    public static func load(explicitPath: String? = nil) throws -> (policy: Policy, source: String) {
        let fm = FileManager.default
        let decoder = JSONDecoder()

        if let explicitPath {
            let url = URL(fileURLWithPath: (explicitPath as NSString).expandingTildeInPath)
            let data = try Data(contentsOf: url)
            let policy = try decoder.decode(Policy.self, from: data)
            return (policy, url.path)
        }

        // Prefer root-owned hardened policy if present so an unprivileged agent cannot override it.
        if fm.fileExists(atPath: hardenedSystemPolicyURL.path) {
            let data = try Data(contentsOf: hardenedSystemPolicyURL)
            let policy = try decoder.decode(Policy.self, from: data)
            return (policy, hardenedSystemPolicyURL.path)
        }

        if fm.fileExists(atPath: defaultUserPolicyURL.path) {
            let data = try Data(contentsOf: defaultUserPolicyURL)
            let policy = try decoder.decode(Policy.self, from: data)
            return (policy, defaultUserPolicyURL.path)
        }

        return (.default, "built-in defaults")
    }
}

public struct PolicySummary: Codable, Sendable, Equatable {
    public let helperVersion: String
    public let policySource: String
    public let readingEnabled: Bool
    public let maxLookbackDays: Int
    public let defaultLookbackDays: Int
    public let filterOTP: Bool
    public let filterShortCodes: Bool
    public let allowlistEnabled: Bool
    public let allowedChatCount: Int
    public let allowedHandleCount: Int
    public let blockedChatCount: Int
    public let maxLimit: Int
    public let maxMessageChars: Int
    public let readOnly: Bool
    public let attachmentsSupported: Bool

    enum CodingKeys: String, CodingKey {
        case helperVersion = "helper_version"
        case policySource = "policy_source"
        case readingEnabled = "reading_enabled"
        case maxLookbackDays = "max_lookback_days"
        case defaultLookbackDays = "default_lookback_days"
        case filterOTP = "filter_otp"
        case filterShortCodes = "filter_short_codes"
        case allowlistEnabled = "allowlist_enabled"
        case allowedChatCount = "allowed_chat_count"
        case allowedHandleCount = "allowed_handle_count"
        case blockedChatCount = "blocked_chat_count"
        case maxLimit = "max_limit"
        case maxMessageChars = "max_message_chars"
        case readOnly = "read_only"
        case attachmentsSupported = "attachments_supported"
    }
}

public enum BuildInfo {
    public static let version = "0.1.0"
}
