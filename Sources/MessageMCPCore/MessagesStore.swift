import Foundation
import SQLite3

public enum MessagesStoreError: Error, LocalizedError, Sendable {
    case permissionDenied(path: String)
    case databaseOpenFailed(path: String, code: Int32, message: String)
    case queryFailed(message: String)
    case invalidParameter(message: String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let path):
            return "Permission denied opening Messages database at \(path). Grant Full Disk Access to MacMessageHelper.app in System Settings -> Privacy & Security -> Full Disk Access, then restart the LaunchAgent."
        case .databaseOpenFailed(let path, let code, let message):
            return "Failed to open Messages database at \(path) (SQLite error \(code): \(message))."
        case .queryFailed(let message):
            return "Messages query failed: \(message)"
        case .invalidParameter(let message):
            return "Invalid parameter: \(message)"
        }
    }

    public var errorCode: String {
        switch self {
        case .permissionDenied: return "PERMISSION_DENIED"
        case .databaseOpenFailed: return "DATABASE_UNAVAILABLE"
        case .queryFailed: return "QUERY_FAILED"
        case .invalidParameter: return "INVALID_PARAMETER"
        }
    }
}

public enum SenderFilter: String, Codable, Sendable, Equatable {
    case all
    case known
    case unknown

    public func matches(chatIsFiltered: Int32) -> Bool {
        switch self {
        case .all:
            return true
        case .known:
            return chatIsFiltered == 0
        case .unknown:
            return chatIsFiltered == 1
        }
    }
}

public struct ChatInfo: Codable, Sendable, Equatable {
    public let chatIdentifier: String
    public let displayName: String?
    public let service: String
    public let isGroup: Bool
    public let isUnknownSender: Bool
    public let participants: [String]
    public let lastMessageAt: String
    public let messageCount: Int

    enum CodingKeys: String, CodingKey {
        case chatIdentifier = "chat_identifier"
        case displayName = "display_name"
        case service
        case isGroup = "is_group"
        case isUnknownSender = "is_unknown_sender"
        case participants
        case lastMessageAt = "last_message_at"
        case messageCount = "message_count"
    }
}

public struct MessageItem: Codable, Sendable, Equatable {
    public let id: Int64
    public let guid: String
    public let chatIdentifier: String
    public let chatDisplayName: String?
    public let isGroup: Bool
    public let isUnknownSender: Bool
    public let sender: String
    public let senderAlias: String?
    public let isFromMe: Bool
    public let service: String
    public let timestamp: String
    public let text: String

    enum CodingKeys: String, CodingKey {
        case id
        case guid
        case chatIdentifier = "chat_identifier"
        case chatDisplayName = "chat_display_name"
        case isGroup = "is_group"
        case isUnknownSender = "is_unknown_sender"
        case sender
        case senderAlias = "sender_alias"
        case isFromMe = "is_from_me"
        case service
        case timestamp
        case text
    }
}

public struct ListChatsResponse: Codable, Sendable, Equatable {
    public let windowDays: Int?
    public let since: String?
    public let count: Int
    public let chats: [ChatInfo]

    enum CodingKeys: String, CodingKey {
        case windowDays = "window_days"
        case since
        case count
        case chats
    }
}

public struct MessagesResponse: Codable, Sendable, Equatable {
    public let windowDays: Int?
    public let since: String?
    public let count: Int
    public let messages: [MessageItem]

    enum CodingKeys: String, CodingKey {
        case windowDays = "window_days"
        case since
        case count
        case messages
    }
}

/// Layer 2 + Layer 3 read-only query engine over macOS `~/Library/Messages/chat.db`.
///
/// Always opens SQLite with `SQLITE_OPEN_READONLY | SQLITE_OPEN_URI` (`?mode=ro`)
/// and `PRAGMA query_only = ON`, enforcing the configured `Policy` before any data
/// leaves the Helper process.
public final class MessagesStore: Sendable {
    public let dbPath: String
    public let policy: Policy
    public let policySource: String

    private static let appleNanosecondScale: Double = 1_000_000_000.0
    private static let maxScanRowsBounded: Int = 25_000
    private static let maxScanRowsUnlimited: Int = 100_000

    public init(
        dbPath: String = Policy.defaultMessagesDBPath,
        policy: Policy = .default,
        policySource: String = "built-in defaults"
    ) {
        self.dbPath = (dbPath as NSString).expandingTildeInPath
        self.policy = policy
        self.policySource = policySource
    }

    /// Verifies the Messages database can be opened in read-only mode and expected tables exist.
    public func checkAccess() throws {
        try withReadOnlyDatabase { db in
            let sql = "SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name IN ('message', 'chat', 'handle', 'chat_message_join');"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw MessagesStoreError.queryFailed(message: Self.lastSQLiteError(db))
            }
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                throw MessagesStoreError.queryFailed(message: "Unable to read sqlite_master")
            }
            let tableCount = sqlite3_column_int(stmt, 0)
            if tableCount < 4 {
                throw MessagesStoreError.queryFailed(message: "Database does not appear to be a valid Messages chat.db (found \(tableCount)/4 core tables)")
            }
        }
    }

    public func listChats(
        days: Int? = nil,
        limit: Int? = nil,
        senderFilter: SenderFilter = .all,
        now: Date = Date()
    ) throws -> ListChatsResponse {
        let effectiveDays = policy.effectiveLookbackDays(requested: days)
        let effectiveLimit = policy.effectiveLimit(requested: limit)
        let afterDate = policy.earliestAllowedDate(now: now, requestedDays: effectiveDays)
        let afterNano = afterDate.map(Self.appleTimestampNanoseconds(from:)) ?? Int64.min
        let beforeNano = Self.appleTimestampNanoseconds(from: now.addingTimeInterval(60))
        let scanLimit = afterDate == nil ? Self.maxScanRowsUnlimited : Self.maxScanRowsBounded

        return try withReadOnlyDatabase { db in
            let participantsByChat = try Self.loadChatParticipants(db: db)
            let hasRetracted = Self.tableHasColumn(db: db, table: "message", column: "date_retracted")
            let hasChatIsFiltered = Self.tableHasColumn(db: db, table: "chat", column: "is_filtered")

            let sql = """
            SELECT
                m.ROWID,
                m.text,
                m.attributedBody,
                m.date,
                m.is_from_me,
                COALESCE(m.service, c.service_name, 'iMessage') AS service,
                COALESCE(h.id, '') AS sender_id,
                c.ROWID AS chat_rowid,
                c.chat_identifier,
                COALESCE(c.display_name, '') AS chat_display_name,
                COALESCE(c.style, 45) AS chat_style,
                \(hasChatIsFiltered ? "COALESCE(c.is_filtered, 0)" : "0") AS chat_is_filtered
            FROM message m
            INNER JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            INNER JOIN chat c ON c.ROWID = cmj.chat_id
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE m.date >= ?
              AND m.date <= ?
              AND COALESCE(m.is_system_message, 0) = 0
              AND COALESCE(m.item_type, 0) = 0
              AND COALESCE(m.associated_message_type, 0) = 0
              \(hasRetracted ? "AND (m.date_retracted IS NULL OR m.date_retracted = 0)" : "")
            ORDER BY m.date DESC
            LIMIT ?;
            """

            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw MessagesStoreError.queryFailed(message: Self.lastSQLiteError(db))
            }

            sqlite3_bind_int64(stmt, 1, afterNano)
            sqlite3_bind_int64(stmt, 2, beforeNano)
            sqlite3_bind_int64(stmt, 3, Int64(scanLimit))

            struct Aggregate {
                var chatIdentifier: String
                var displayName: String?
                var service: String
                var isGroup: Bool
                var isUnknownSender: Bool
                var participants: [String]
                var lastMessageDate: Date
                var messageCount: Int
            }

            var aggregates: [Int64: Aggregate] = [:]

            while sqlite3_step(stmt) == SQLITE_ROW {
                let rawText = Self.columnText(stmt, 1)
                let bodyBlob = Self.columnBlob(stmt, 2)
                let rawDate = sqlite3_column_int64(stmt, 3)
                let isFromMe = sqlite3_column_int(stmt, 4) != 0
                let service = Self.columnText(stmt, 5) ?? "iMessage"
                let senderId = Self.columnText(stmt, 6) ?? ""
                let chatRowId = sqlite3_column_int64(stmt, 7)
                guard let chatIdentifier = Self.columnText(stmt, 8), !chatIdentifier.isEmpty else {
                    continue
                }
                let rawDisplayName = Self.columnText(stmt, 9) ?? ""
                let chatStyle = sqlite3_column_int(stmt, 10)
                let chatIsFiltered = sqlite3_column_int(stmt, 11)

                guard senderFilter.matches(chatIsFiltered: chatIsFiltered) else {
                    continue
                }

                let participants = participantsByChat[chatRowId] ?? (chatStyle == 45 ? [chatIdentifier] : [])
                let isGroup = (chatStyle == 43) || OTPFilter.isGroupChatIdentifier(chatIdentifier) || participants.count > 1

                guard policy.isChatAllowed(chatIdentifier: chatIdentifier, participants: participants) else {
                    continue
                }

                guard let decodedText = Self.extractMessageText(text: rawText, attributedBody: bodyBlob) else {
                    continue
                }

                if OTPFilter.shouldFilterMessage(
                    text: decodedText,
                    senderIdentifier: senderId.isEmpty ? nil : senderId,
                    chatIdentifier: chatIdentifier,
                    isGroupChat: isGroup,
                    isFromMe: isFromMe,
                    policy: policy
                ) {
                    continue
                }

                let msgDate = Self.date(fromAppleTimestamp: rawDate)
                let resolvedDisplayName = Self.resolveDisplayName(
                    chatIdentifier: chatIdentifier,
                    rawDisplayName: rawDisplayName,
                    policy: policy
                )

                if var existing = aggregates[chatRowId] {
                    existing.messageCount += 1
                    if msgDate > existing.lastMessageDate {
                        existing.lastMessageDate = msgDate
                    }
                    aggregates[chatRowId] = existing
                } else {
                    aggregates[chatRowId] = Aggregate(
                        chatIdentifier: chatIdentifier,
                        displayName: resolvedDisplayName,
                        service: service,
                        isGroup: isGroup,
                        isUnknownSender: chatIsFiltered == 1,
                        participants: participants,
                        lastMessageDate: msgDate,
                        messageCount: 1
                    )
                }
            }

            let sorted = aggregates.values
                .sorted { $0.lastMessageDate > $1.lastMessageDate }
                .prefix(effectiveLimit)
                .map { agg in
                    ChatInfo(
                        chatIdentifier: agg.chatIdentifier,
                        displayName: agg.displayName,
                        service: agg.service,
                        isGroup: agg.isGroup,
                        isUnknownSender: agg.isUnknownSender,
                        participants: agg.participants,
                        lastMessageAt: Self.formatISO8601(agg.lastMessageDate),
                        messageCount: agg.messageCount
                    )
                }

            return ListChatsResponse(
                windowDays: effectiveDays,
                since: afterDate.map(Self.formatISO8601),
                count: sorted.count,
                chats: sorted
            )
        }
    }

    public func getMessages(
        chatIdentifier: String? = nil,
        days: Int? = nil,
        after: String? = nil,
        before: String? = nil,
        limit: Int? = nil,
        senderFilter: SenderFilter = .all,
        now: Date = Date()
    ) throws -> MessagesResponse {
        let effectiveDays = policy.effectiveLookbackDays(requested: days)
        let effectiveLimit = policy.effectiveLimit(requested: limit)

        let parsedAfter: Date?
        if let after, !after.isEmpty {
            guard let dt = Self.parseISO8601(after) else {
                throw MessagesStoreError.invalidParameter(message: "Invalid ISO-8601 'after' timestamp: \(after)")
            }
            parsedAfter = dt
        } else {
            parsedAfter = nil
        }

        let parsedBefore: Date
        if let before, !before.isEmpty {
            guard let dt = Self.parseISO8601(before) else {
                throw MessagesStoreError.invalidParameter(message: "Invalid ISO-8601 'before' timestamp: \(before)")
            }
            parsedBefore = dt
        } else {
            parsedBefore = now.addingTimeInterval(60)
        }

        let effectiveAfter = policy.clampAfterDate(parsedAfter, now: now, requestedDays: effectiveDays)
        let targetNormalizedChat = chatIdentifier
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : Policy.normalizeIdentifier($0) }

        let items = try queryMessages(
            targetNormalizedChat: targetNormalizedChat,
            afterDate: effectiveAfter,
            beforeDate: parsedBefore,
            searchQuery: nil,
            senderFilter: senderFilter,
            limit: effectiveLimit
        )

        return MessagesResponse(
            windowDays: effectiveDays,
            since: effectiveAfter.map(Self.formatISO8601),
            count: items.count,
            messages: items
        )
    }

    public func searchMessages(
        query: String,
        chatIdentifier: String? = nil,
        days: Int? = nil,
        limit: Int? = nil,
        senderFilter: SenderFilter = .all,
        now: Date = Date()
    ) throws -> MessagesResponse {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            throw MessagesStoreError.invalidParameter(message: "'query' must not be empty")
        }

        let effectiveDays = policy.effectiveLookbackDays(requested: days)
        let effectiveLimit = policy.effectiveLimit(requested: limit)
        let effectiveAfter = policy.earliestAllowedDate(now: now, requestedDays: effectiveDays)
        let targetNormalizedChat = chatIdentifier
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : Policy.normalizeIdentifier($0) }

        let items = try queryMessages(
            targetNormalizedChat: targetNormalizedChat,
            afterDate: effectiveAfter,
            beforeDate: now.addingTimeInterval(60),
            searchQuery: trimmedQuery,
            senderFilter: senderFilter,
            limit: effectiveLimit
        )

        return MessagesResponse(
            windowDays: effectiveDays,
            since: effectiveAfter.map(Self.formatISO8601),
            count: items.count,
            messages: items
        )
    }

    private func queryMessages(
        targetNormalizedChat: String?,
        afterDate: Date?,
        beforeDate: Date,
        searchQuery: String?,
        senderFilter: SenderFilter,
        limit: Int
    ) throws -> [MessageItem] {
        let afterNano = afterDate.map(Self.appleTimestampNanoseconds(from:)) ?? Int64.min
        let beforeNano = Self.appleTimestampNanoseconds(from: beforeDate)
        let scanLimit = afterDate == nil ? Self.maxScanRowsUnlimited : Self.maxScanRowsBounded

        return try withReadOnlyDatabase { db in
            let participantsByChat = try Self.loadChatParticipants(db: db)
            let hasRetracted = Self.tableHasColumn(db: db, table: "message", column: "date_retracted")
            let hasChatIsFiltered = Self.tableHasColumn(db: db, table: "chat", column: "is_filtered")

            let sql = """
            SELECT
                m.ROWID,
                COALESCE(m.guid, '') AS guid,
                m.text,
                m.attributedBody,
                m.date,
                m.is_from_me,
                COALESCE(m.service, c.service_name, 'iMessage') AS service,
                COALESCE(h.id, '') AS sender_id,
                c.ROWID AS chat_rowid,
                c.chat_identifier,
                COALESCE(c.display_name, '') AS chat_display_name,
                COALESCE(c.style, 45) AS chat_style,
                \(hasChatIsFiltered ? "COALESCE(c.is_filtered, 0)" : "0") AS chat_is_filtered
            FROM message m
            INNER JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
            INNER JOIN chat c ON c.ROWID = cmj.chat_id
            LEFT JOIN handle h ON h.ROWID = m.handle_id
            WHERE m.date >= ?
              AND m.date <= ?
              AND COALESCE(m.is_system_message, 0) = 0
              AND COALESCE(m.item_type, 0) = 0
              AND COALESCE(m.associated_message_type, 0) = 0
              \(hasRetracted ? "AND (m.date_retracted IS NULL OR m.date_retracted = 0)" : "")
            ORDER BY m.date DESC, m.ROWID DESC
            LIMIT ?;
            """

            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw MessagesStoreError.queryFailed(message: Self.lastSQLiteError(db))
            }

            sqlite3_bind_int64(stmt, 1, afterNano)
            sqlite3_bind_int64(stmt, 2, beforeNano)
            sqlite3_bind_int64(stmt, 3, Int64(scanLimit))

            var results: [MessageItem] = []
            results.reserveCapacity(min(limit, 64))

            while sqlite3_step(stmt) == SQLITE_ROW {
                if results.count >= limit {
                    break
                }

                let rowId = sqlite3_column_int64(stmt, 0)
                let guid = Self.columnText(stmt, 1) ?? ""
                let rawText = Self.columnText(stmt, 2)
                let bodyBlob = Self.columnBlob(stmt, 3)
                let rawDate = sqlite3_column_int64(stmt, 4)
                let isFromMe = sqlite3_column_int(stmt, 5) != 0
                let service = Self.columnText(stmt, 6) ?? "iMessage"
                let senderId = Self.columnText(stmt, 7) ?? ""
                let chatRowId = sqlite3_column_int64(stmt, 8)
                guard let chatIdentifier = Self.columnText(stmt, 9), !chatIdentifier.isEmpty else {
                    continue
                }
                let rawDisplayName = Self.columnText(stmt, 10) ?? ""
                let chatStyle = sqlite3_column_int(stmt, 11)
                let chatIsFiltered = sqlite3_column_int(stmt, 12)

                guard senderFilter.matches(chatIsFiltered: chatIsFiltered) else {
                    continue
                }

                if let targetNormalizedChat {
                    if Policy.normalizeIdentifier(chatIdentifier) != targetNormalizedChat {
                        continue
                    }
                }

                let participants = participantsByChat[chatRowId] ?? (chatStyle == 45 ? [chatIdentifier] : [])
                let isGroup = (chatStyle == 43) || OTPFilter.isGroupChatIdentifier(chatIdentifier) || participants.count > 1

                guard policy.isChatAllowed(chatIdentifier: chatIdentifier, participants: participants) else {
                    continue
                }

                guard let decodedText = Self.extractMessageText(text: rawText, attributedBody: bodyBlob) else {
                    continue
                }

                if OTPFilter.shouldFilterMessage(
                    text: decodedText,
                    senderIdentifier: senderId.isEmpty ? nil : senderId,
                    chatIdentifier: chatIdentifier,
                    isGroupChat: isGroup,
                    isFromMe: isFromMe,
                    policy: policy
                ) {
                    continue
                }

                if let searchQuery {
                    guard decodedText.localizedCaseInsensitiveContains(searchQuery) else {
                        continue
                    }
                }

                let senderLabel: String
                if isFromMe {
                    senderLabel = "me"
                } else if !senderId.isEmpty {
                    senderLabel = senderId
                } else {
                    senderLabel = chatIdentifier
                }

                let senderAlias = isFromMe ? nil : policy.alias(for: senderLabel)
                let chatDisplayName = Self.resolveDisplayName(
                    chatIdentifier: chatIdentifier,
                    rawDisplayName: rawDisplayName,
                    policy: policy
                )

                let msgDate = Self.date(fromAppleTimestamp: rawDate)
                results.append(
                    MessageItem(
                        id: rowId,
                        guid: guid,
                        chatIdentifier: chatIdentifier,
                        chatDisplayName: chatDisplayName,
                        isGroup: isGroup,
                        isUnknownSender: chatIsFiltered == 1,
                        sender: senderLabel,
                        senderAlias: senderAlias,
                        isFromMe: isFromMe,
                        service: service,
                        timestamp: Self.formatISO8601(msgDate),
                        text: policy.truncateText(decodedText)
                    )
                )
            }

            return results
        }
    }

    // MARK: - SQLite Read-Only Lifecycle

    private func withReadOnlyDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        let uri = URL(fileURLWithPath: dbPath).absoluteString + "?mode=ro"
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let openResult = sqlite3_open_v2(uri, &db, flags, nil)

        if openResult != SQLITE_OK {
            let errMsg = db.map { Self.lastSQLiteError($0) } ?? String(cString: sqlite3_errstr(openResult))
            if let db { sqlite3_close(db) }
            if openResult == SQLITE_AUTH || openResult == SQLITE_PERM || (openResult == SQLITE_CANTOPEN && !FileManager.default.isReadableFile(atPath: dbPath)) {
                throw MessagesStoreError.permissionDenied(path: dbPath)
            }
            throw MessagesStoreError.databaseOpenFailed(path: dbPath, code: openResult, message: errMsg)
        }

        guard let db else {
            throw MessagesStoreError.databaseOpenFailed(path: dbPath, code: SQLITE_ERROR, message: "Null database handle")
        }
        defer { sqlite3_close(db) }

        // Defense-in-depth: strictly forbid any writes even at the SQLite VM layer.
        _ = sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)
        _ = sqlite3_exec(db, "PRAGMA busy_timeout = 2000;", nil, nil, nil)

        return try body(db)
    }

    private static func loadChatParticipants(db: OpaquePointer) throws -> [Int64: [String]] {
        let sql = """
        SELECT chj.chat_id, h.id
        FROM chat_handle_join chj
        INNER JOIN handle h ON h.ROWID = chj.handle_id
        ORDER BY chj.chat_id, h.id;
        """
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw MessagesStoreError.queryFailed(message: lastSQLiteError(db))
        }

        var map: [Int64: [String]] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            let chatId = sqlite3_column_int64(stmt, 0)
            if let handleId = columnText(stmt, 1), !handleId.isEmpty {
                map[chatId, default: []].append(handleId)
            }
        }
        return map
    }

    private static func tableHasColumn(db: OpaquePointer, table: String, column: String) -> Bool {
        let sql = "PRAGMA table_info(\(table));"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = columnText(stmt, 1), name == column {
                return true
            }
        }
        return false
    }

    private static func extractMessageText(text: String?, attributedBody: Data?) -> String? {
        if let text, let cleaned = AttributedBodyDecoder.sanitize(text) {
            return cleaned
        }
        if let attributedBody, let decoded = AttributedBodyDecoder.decode(attributedBody) {
            return decoded
        }
        return nil
    }

    private static func resolveDisplayName(
        chatIdentifier: String,
        rawDisplayName: String,
        policy: Policy
    ) -> String? {
        if let alias = policy.alias(for: chatIdentifier) {
            return alias
        }
        let trimmed = rawDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - SQLite Column & Timestamp Helpers

    private static func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cStr)
    }

    private static func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: bytes, count: count)
    }

    private static func lastSQLiteError(_ db: OpaquePointer) -> String {
        if let cStr = sqlite3_errmsg(db) {
            return String(cString: cStr)
        }
        return "Unknown SQLite error"
    }

    public static func appleTimestampNanoseconds(from date: Date) -> Int64 {
        Int64(date.timeIntervalSinceReferenceDate * appleNanosecondScale)
    }

    public static func date(fromAppleTimestamp raw: Int64) -> Date {
        if raw > 1_000_000_000_000 {
            return Date(timeIntervalSinceReferenceDate: Double(raw) / appleNanosecondScale)
        }
        return Date(timeIntervalSinceReferenceDate: Double(raw))
    }

    public static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone.current
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    public static func parseISO8601(_ value: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let dt = withFrac.date(from: value) {
            return dt
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let dt = standard.date(from: value) {
            return dt
        }
        let dateOnly = ISO8601DateFormatter()
        dateOnly.formatOptions = [.withFullDate]
        return dateOnly.date(from: value)
    }
}
