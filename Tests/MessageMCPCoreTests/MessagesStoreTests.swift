import Foundation
import SQLite3
import Testing
@testable import MessageMCPCore

@Suite("MessagesStore")
struct MessagesStoreTests {
    private let fixedNow = Date(timeIntervalSince1970: 1_798_272_000) // 2026-12-26T08:00:00Z

    @Test("Enforces 7-day window, decodes attributedBody, and filters OTPs/attachments/tapbacks/retracted")
    func defaultPolicyEnforcesWindowAndFilters() throws {
        let (tempDir, dbURL) = try makeSyntheticDB(now: fixedNow)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Default policy: filterOTP = true, filterShortCodes = false
        let store = MessagesStore(dbPath: dbURL.path, policy: .default)
        try store.checkAccess()

        // Request 365 days -> clamped to max_lookback_days (7)
        let chatsResp = try store.listChats(days: 365, limit: 50, now: fixedNow)
        #expect(chatsResp.windowDays == 7)

        // Expected visible chats:
        // - +8613800138000 (known)
        // - chat999000111 (known group)
        // - 10690002 (unknown short code with non-OTP delivery notice)
        // Excluded:
        // - 10690001 (unknown short code whose only message is OTP)
        // - +8613900000001 (only message is 20 days old)
        let chatIds = Set(chatsResp.chats.map(\.chatIdentifier))
        #expect(chatIds == ["+8613800138000", "chat999000111", "10690002"])

        let msgsResp = try store.getMessages(days: 365, limit: 50, now: fixedNow)
        #expect(msgsResp.windowDays == 7)

        let texts = msgsResp.messages.map(\.text)
        #expect(texts.contains("明天上午十点评审新架构"))
        #expect(texts.contains("收到，我先把文档发你"))
        #expect(texts.contains("群里同步一下进度"))
        #expect(texts.contains("【顺丰速运】您的包裹已派送至丰巢柜，取件码 882910"))

        #expect(!texts.contains { $0.contains("20天前") })
        #expect(!texts.contains { $0.contains("验证码") })
        #expect(!texts.contains { $0.contains("482910") })
        #expect(!texts.contains { $0.contains("已撤回") })
        #expect(!texts.contains { $0.contains("Loved") })
        #expect(msgsResp.count == 4)
    }

    @Test("Filters by known vs unknown senders and marks is_unknown_sender accurately")
    func senderFilterKnownVsUnknown() throws {
        let (tempDir, dbURL) = try makeSyntheticDB(now: fixedNow)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MessagesStore(dbPath: dbURL.path, policy: .default)

        // Unknown Senders only (chat.is_filtered == 1)
        let unknownChats = try store.listChats(senderFilter: .unknown, now: fixedNow)
        #expect(unknownChats.count == 1)
        #expect(unknownChats.chats.first?.chatIdentifier == "10690002")
        #expect(unknownChats.chats.first?.isUnknownSender == true)

        let unknownMsgs = try store.getMessages(senderFilter: .unknown, now: fixedNow)
        #expect(unknownMsgs.count == 1)
        #expect(unknownMsgs.messages.first?.isUnknownSender == true)
        #expect(unknownMsgs.messages.first?.text.contains("顺丰速运") == true)

        // Known Senders only (chat.is_filtered == 0)
        let knownChats = try store.listChats(senderFilter: .known, now: fixedNow)
        let knownChatIds = Set(knownChats.chats.map(\.chatIdentifier))
        #expect(knownChatIds == ["+8613800138000", "chat999000111"])
        #expect(knownChats.chats.allSatisfy { !$0.isUnknownSender })

        let knownSearch = try store.searchMessages(query: "顺丰", senderFilter: .known, now: fixedNow)
        #expect(knownSearch.count == 0)

        let unknownSearch = try store.searchMessages(query: "顺丰", senderFilter: .unknown, now: fixedNow)
        #expect(unknownSearch.count == 1)
    }

    @Test("Strict filterShortCodes policy blocks non-OTP short-code senders when enabled")
    func strictShortCodeFilterBlocksWhenEnabled() throws {
        let (tempDir, dbURL) = try makeSyntheticDB(now: fixedNow)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let strictPolicy = Policy(filterOTP: true, filterShortCodes: true)
        let store = MessagesStore(dbPath: dbURL.path, policy: strictPolicy)

        let unknownMsgs = try store.getMessages(senderFilter: .unknown, now: fixedNow)
        #expect(unknownMsgs.count == 0)
    }

    @Test("Search matches decoded attributedBody and never leaks OTP messages")
    func searchFindsAttributedBodyAndNeverLeaksOTP() throws {
        let (tempDir, dbURL) = try makeSyntheticDB(now: fixedNow)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MessagesStore(dbPath: dbURL.path, policy: .default)

        let found = try store.searchMessages(query: "评审新架构", days: 7, now: fixedNow)
        #expect(found.count == 1)
        #expect(found.messages.first?.chatIdentifier == "+8613800138000")

        let otpSearch = try store.searchMessages(query: "验证码", days: 7, now: fixedNow)
        #expect(otpSearch.count == 0)

        let digitSearch = try store.searchMessages(query: "482910", days: 7, now: fixedNow)
        #expect(digitSearch.count == 0)
    }

    @Test("Optional allowlist and contact aliases work when enabled")
    func optionalAllowlistAndAliasesWhenEnabled() throws {
        let (tempDir, dbURL) = try makeSyntheticDB(now: fixedNow)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let policy = Policy(
            maxLookbackDays: 7,
            defaultLookbackDays: 7,
            filterOTP: true,
            filterShortCodes: false,
            allowlistEnabled: true,
            allowedChatIdentifiers: ["+8613800138000"],
            contactAliases: ["+8613800138000": "Alice"]
        )
        let store = MessagesStore(dbPath: dbURL.path, policy: policy)

        let chatsResp = try store.listChats(now: fixedNow)
        #expect(chatsResp.count == 1)
        #expect(chatsResp.chats.first?.chatIdentifier == "+8613800138000")
        #expect(chatsResp.chats.first?.displayName == "Alice")

        let groupMsgs = try store.getMessages(chatIdentifier: "chat999000111", now: fixedNow)
        #expect(groupMsgs.count == 0)
    }

    @Test("Caller-supplied after timestamp cannot bypass max_lookback_days")
    func afterTimestampCannotBypassMaxLookbackDays() throws {
        let (tempDir, dbURL) = try makeSyntheticDB(now: fixedNow)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = MessagesStore(dbPath: dbURL.path, policy: .default)
        let msgs = try store.getMessages(after: "2025-01-01T00:00:00Z", now: fixedNow)
        #expect(!msgs.messages.contains { $0.text.contains("20天前") })
    }

    @Test("Supports 1d, 7d, 30d, and unlimited (0 / all time) lookback presets while still filtering OTPs")
    func lookbackPresets1d7d30dAndAll() throws {
        let (tempDir, dbURL) = try makeSyntheticDB(now: fixedNow)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1 day: excludes 2-day group message and 20-day message
        let store1d = MessagesStore(dbPath: dbURL.path, policy: Policy.default.withLookbackWindowDays(1))
        let msgs1d = try store1d.getMessages(now: fixedNow)
        #expect(msgs1d.windowDays == 1)
        #expect(!msgs1d.messages.contains { $0.text.contains("群里同步") })
        #expect(!msgs1d.messages.contains { $0.text.contains("20天前") })

        // 30 days: includes 20-day message, still blocks OTP
        let store30d = MessagesStore(dbPath: dbURL.path, policy: Policy.default.withLookbackWindowDays(30))
        let msgs30d = try store30d.getMessages(now: fixedNow)
        #expect(msgs30d.windowDays == 30)
        #expect(msgs30d.messages.contains { $0.text.contains("20天前") })
        #expect(!msgs30d.messages.contains { $0.text.contains("验证码") })

        // 0 (All time): windowDays == nil, since == nil, includes 20-day message, still blocks OTP
        let policyAll = Policy.default.withLookbackWindowDays(0)
        #expect(policyAll.isUnlimitedLookback)
        #expect(policyAll.summary(source: "test").unlimitedLookback)
        let storeAll = MessagesStore(dbPath: dbURL.path, policy: policyAll)
        let msgsAll = try storeAll.getMessages(now: fixedNow)
        #expect(msgsAll.windowDays == nil)
        #expect(msgsAll.since == nil)
        #expect(msgsAll.messages.contains { $0.text.contains("20天前") })
        #expect(!msgsAll.messages.contains { $0.text.contains("验证码") })

        // Caller can still optionally narrow days when Helper is set to All time
        let narrowed = try storeAll.getMessages(days: 1, now: fixedNow)
        #expect(narrowed.windowDays == 1)
        #expect(!narrowed.messages.contains { $0.text.contains("20天前") })

        // Policy.save round-trips unlimited policy cleanly
        let savedURL = tempDir.appendingPathComponent("policy.json")
        try Policy.save(policyAll, to: savedURL)
        let reloaded = try Policy.load(explicitPath: savedURL.path)
        #expect(reloaded.policy == policyAll)
    }

    // MARK: - Synthetic WAL chat.db Builder

    @available(macOS, deprecated: 10.13)
    private func makeSyntheticDB(now: Date) throws -> (URL, URL) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-message-mcp-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let url = tempDir.appendingPathComponent("chat.db")

        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        let schema = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE handle (
            ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
            id TEXT NOT NULL,
            service TEXT NOT NULL
        );
        CREATE TABLE chat (
            ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
            guid TEXT UNIQUE NOT NULL,
            style INTEGER,
            chat_identifier TEXT,
            service_name TEXT,
            display_name TEXT,
            is_filtered INTEGER DEFAULT 0
        );
        CREATE TABLE message (
            ROWID INTEGER PRIMARY KEY AUTOINCREMENT,
            guid TEXT UNIQUE NOT NULL,
            text TEXT,
            attributedBody BLOB,
            handle_id INTEGER DEFAULT 0,
            service TEXT,
            date INTEGER,
            is_from_me INTEGER DEFAULT 0,
            is_system_message INTEGER DEFAULT 0,
            item_type INTEGER DEFAULT 0,
            associated_message_type INTEGER DEFAULT 0,
            date_retracted INTEGER DEFAULT 0
        );
        CREATE TABLE chat_message_join (
            chat_id INTEGER,
            message_id INTEGER,
            message_date INTEGER DEFAULT 0
        );
        CREATE TABLE chat_handle_join (
            chat_id INTEGER,
            handle_id INTEGER
        );
        """
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)

        exec(db, "INSERT INTO handle (ROWID, id, service) VALUES (1, '+8613800138000', 'iMessage');")
        exec(db, "INSERT INTO handle (ROWID, id, service) VALUES (2, '10690001', 'SMS');")
        exec(db, "INSERT INTO handle (ROWID, id, service) VALUES (3, '+8613900000001', 'iMessage');")
        exec(db, "INSERT INTO handle (ROWID, id, service) VALUES (4, 'bob@icloud.com', 'iMessage');")
        exec(db, "INSERT INTO handle (ROWID, id, service) VALUES (5, '10690002', 'SMS');")

        exec(db, "INSERT INTO chat (ROWID, guid, style, chat_identifier, service_name, display_name, is_filtered) VALUES (1, 'iMessage;-;+8613800138000', 45, '+8613800138000', 'iMessage', '', 0);")
        exec(db, "INSERT INTO chat (ROWID, guid, style, chat_identifier, service_name, display_name, is_filtered) VALUES (2, 'SMS;-;10690001', 45, '10690001', 'SMS', '', 1);")
        exec(db, "INSERT INTO chat (ROWID, guid, style, chat_identifier, service_name, display_name, is_filtered) VALUES (3, 'iMessage;-;+8613900000001', 45, '+8613900000001', 'iMessage', '', 0);")
        exec(db, "INSERT INTO chat (ROWID, guid, style, chat_identifier, service_name, display_name, is_filtered) VALUES (4, 'iMessage;+;chat999000111', 43, 'chat999000111', 'iMessage', 'Project Sync', 0);")
        exec(db, "INSERT INTO chat (ROWID, guid, style, chat_identifier, service_name, display_name, is_filtered) VALUES (5, 'SMS;-;10690002', 45, '10690002', 'SMS', '', 1);")

        exec(db, "INSERT INTO chat_handle_join VALUES (1, 1), (2, 2), (3, 3), (4, 1), (4, 4), (5, 5);")

        func nanoDaysAgo(_ days: Double) -> Int64 {
            MessagesStore.appleTimestampNanoseconds(from: now.addingTimeInterval(-days * 86_400))
        }

        insertMessage(
            db, id: 1, chatId: 1, handleId: 1, isFromMe: 0,
            text: nil,
            attributedBody: NSArchiver.archivedData(withRootObject: NSAttributedString(string: "明天上午十点评审新架构")),
            date: nanoDaysAgo(1)
        )
        insertMessage(
            db, id: 2, chatId: 1, handleId: 1, isFromMe: 1,
            text: "收到，我先把文档发你",
            attributedBody: nil,
            date: nanoDaysAgo(0.5)
        )
        insertMessage(
            db, id: 3, chatId: 1, handleId: 1, isFromMe: 0,
            text: nil,
            attributedBody: NSArchiver.archivedData(withRootObject: NSAttributedString(string: "\u{FFFC}")),
            date: nanoDaysAgo(0.4)
        )
        insertMessage(
            db, id: 4, chatId: 2, handleId: 2, isFromMe: 0,
            text: nil,
            attributedBody: NSArchiver.archivedData(withRootObject: NSAttributedString(string: "【安全中心】您的验证码是 482910，5分钟内有效。")),
            date: nanoDaysAgo(0.2)
        )
        insertMessage(
            db, id: 5, chatId: 1, handleId: 1, isFromMe: 0,
            text: "刚收到的验证码 776655",
            attributedBody: nil,
            date: nanoDaysAgo(0.1)
        )
        insertMessage(
            db, id: 6, chatId: 3, handleId: 3, isFromMe: 0,
            text: "20天前的旧消息",
            attributedBody: nil,
            date: nanoDaysAgo(20)
        )
        insertMessage(
            db, id: 7, chatId: 4, handleId: 4, isFromMe: 0,
            text: "群里同步一下进度",
            attributedBody: nil,
            date: nanoDaysAgo(2)
        )
        insertMessage(
            db, id: 8, chatId: 1, handleId: 1, isFromMe: 0,
            text: "Loved “收到，我先把文档发你”",
            attributedBody: nil,
            date: nanoDaysAgo(0.3),
            associatedType: 2000
        )
        insertMessage(
            db, id: 9, chatId: 1, handleId: 1, isFromMe: 0,
            text: "这条已撤回的消息不该出现",
            attributedBody: nil,
            date: nanoDaysAgo(0.15),
            dateRetracted: nanoDaysAgo(0.14)
        )
        insertMessage(
            db, id: 10, chatId: 5, handleId: 5, isFromMe: 0,
            text: nil,
            attributedBody: NSArchiver.archivedData(withRootObject: NSAttributedString(string: "【顺丰速运】您的包裹已派送至丰巢柜，取件码 882910")),
            date: nanoDaysAgo(0.25)
        )

        return (tempDir, url)
    }

    private func exec(_ db: OpaquePointer?, _ sql: String) {
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func insertMessage(
        _ db: OpaquePointer?,
        id: Int64,
        chatId: Int64,
        handleId: Int64,
        isFromMe: Int32,
        text: String?,
        attributedBody: Data?,
        date: Int64,
        associatedType: Int32 = 0,
        dateRetracted: Int64 = 0
    ) {
        let sql = """
        INSERT INTO message (ROWID, guid, text, attributedBody, handle_id, service, date, is_from_me, associated_message_type, date_retracted)
        VALUES (?, ?, ?, ?, ?, 'iMessage', ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int64(stmt, 1, id)
        let guid = "msg-\(id)"
        sqlite3_bind_text(stmt, 2, guid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if let text {
            sqlite3_bind_text(stmt, 3, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        if let attributedBody {
            attributedBody.withUnsafeBytes { raw in
                _ = sqlite3_bind_blob(stmt, 4, raw.baseAddress, Int32(attributedBody.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        sqlite3_bind_int64(stmt, 5, handleId)
        sqlite3_bind_int64(stmt, 6, date)
        sqlite3_bind_int(stmt, 7, isFromMe)
        sqlite3_bind_int(stmt, 8, associatedType)
        sqlite3_bind_int64(stmt, 9, dateRetracted)

        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        exec(db, "INSERT INTO chat_message_join (chat_id, message_id, message_date) VALUES (\(chatId), \(id), \(date));")
    }
}
