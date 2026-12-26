import Darwin
import Foundation
import SQLite3
import Testing
@testable import MessageMCPCore

@Suite("EndToEndIPCMCP")
struct EndToEndIPCMCPTests {
    @Test("Unix socket enforces 0600 permissions and serves full MCP JSON-RPC flow")
    func fullMCPJSONRPCFlowOverUnixSocket() throws {
        let id = String(UUID().uuidString.prefix(8))
        let tempDir = URL(fileURLWithPath: "/tmp/mmcp-\(id)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("chat.db")
        let socketPath = tempDir.appendingPathComponent("helper.sock").path
        try createMinimalDB(at: dbURL)

        let store = MessagesStore(dbPath: dbURL.path, policy: .default, policySource: "test-policy")
        let handler = HelperRequestHandler(store: store)
        let server = UnixSocketServer(socketPath: socketPath) { req in
            handler.handle(req)
        }
        try server.start()
        defer { server.stop() }

        // Verify socket file mode is strictly 0600
        var st = stat()
        #expect(lstat(socketPath, &st) == 0)
        #expect((st.st_mode & S_IFMT) == S_IFSOCK)
        #expect((st.st_mode & 0o777) == 0o600)

        let client = UnixSocketClient(socketPath: socketPath)
        let mcp = MCPServer(transport: client)

        // 1. initialize
        let initReq = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}}}"#
        let initResp = try #require(mcp.handleLine(Data(initReq.utf8)))
        let initObj = try JSONDecoder().decode(JSONRPCResponse.self, from: initResp)
        #expect(initObj.error == nil)
        #expect(initObj.result?.objectValue?["protocolVersion"]?.stringValue == "2025-03-26")

        // 2. notifications/initialized -> must return nil
        let notifReq = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        #expect(mcp.handleLine(Data(notifReq.utf8)) == nil)

        // 3. tools/list -> 4 read-only tools
        let listToolsReq = #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#
        let listToolsResp = try #require(mcp.handleLine(Data(listToolsReq.utf8)))
        let listToolsObj = try JSONDecoder().decode(JSONRPCResponse.self, from: listToolsResp)
        guard case .array(let tools) = listToolsObj.result?.objectValue?["tools"] else {
            Issue.record("Expected tools array")
            return
        }
        let names = Set(tools.compactMap { $0.objectValue?["name"]?.stringValue })
        #expect(names == ["get_policy", "list_chats", "get_messages", "search_messages"])

        // 4. tools/call get_policy
        let policyReq = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_policy","arguments":{}}}"#
        let policyResp = try #require(mcp.handleLine(Data(policyReq.utf8)))
        let policyObj = try JSONDecoder().decode(JSONRPCResponse.self, from: policyResp)
        let policyText = extractToolText(policyObj)
        #expect(policyText.contains("\"max_lookback_days\" : 7"))
        #expect(policyText.contains("\"read_only\" : true"))
        #expect(policyText.contains("\"attachments_supported\" : false"))

        // 5. tools/call search_messages
        let searchReq = #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"咖啡"}}}"#
        let searchResp = try #require(mcp.handleLine(Data(searchReq.utf8)))
        let searchObj = try JSONDecoder().decode(JSONRPCResponse.self, from: searchResp)
        let searchText = extractToolText(searchObj)
        #expect(searchText.contains("下午三点喝咖啡"))

        // 6. tools/call get_messages with sender_filter="unknown"
        let unknownReq = #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"get_messages","arguments":{"sender_filter":"unknown"}}}"#
        let unknownResp = try #require(mcp.handleLine(Data(unknownReq.utf8)))
        let unknownObj = try JSONDecoder().decode(JSONRPCResponse.self, from: unknownResp)
        let unknownText = extractToolText(unknownObj)
        #expect(unknownText.contains("您的航班已值机"))
        #expect(unknownText.contains("\"is_unknown_sender\" : true"))
        #expect(!unknownText.contains("下午三点喝咖啡"))

        // 7. Pause reading via HelperRequestHandler (simulating menu bar pause toggle)
        handler.setReadingEnabled(false)

        let pausedPolicyResp = try #require(mcp.handleLine(Data(policyReq.utf8)))
        let pausedPolicyObj = try JSONDecoder().decode(JSONRPCResponse.self, from: pausedPolicyResp)
        #expect(extractToolText(pausedPolicyObj).contains("\"reading_enabled\" : false"))

        for blockedReq in [
            #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"list_chats","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"get_messages","arguments":{}}}"#,
            #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"search_messages","arguments":{"query":"咖啡"}}}"#
        ] {
            let resp = try #require(mcp.handleLine(Data(blockedReq.utf8)))
            let obj = try JSONDecoder().decode(JSONRPCResponse.self, from: resp)
            #expect(obj.result?.objectValue?["isError"] == .bool(true))
            #expect(extractToolText(obj).contains("READING_PAUSED"))
        }

        // 8. Resume reading -> queries succeed again
        handler.setReadingEnabled(true)
        let resumedResp = try #require(mcp.handleLine(Data(searchReq.utf8)))
        let resumedObj = try JSONDecoder().decode(JSONRPCResponse.self, from: resumedResp)
        #expect(resumedObj.result?.objectValue?["isError"] == .bool(false))
        #expect(extractToolText(resumedObj).contains("下午三点喝咖啡"))
    }

    private func extractToolText(_ response: JSONRPCResponse) -> String {
        guard case .array(let content) = response.result?.objectValue?["content"],
              let first = content.first?.objectValue?["text"]?.stringValue else {
            return ""
        }
        return first
    }

    private func createMinimalDB(at url: URL) throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }

        let nowNano = MessagesStore.appleTimestampNanoseconds(from: Date().addingTimeInterval(-3600))
        let sql = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE handle (ROWID INTEGER PRIMARY KEY, id TEXT, service TEXT);
        CREATE TABLE chat (ROWID INTEGER PRIMARY KEY, guid TEXT, style INTEGER, chat_identifier TEXT, service_name TEXT, display_name TEXT, is_filtered INTEGER DEFAULT 0);
        CREATE TABLE message (ROWID INTEGER PRIMARY KEY, guid TEXT, text TEXT, attributedBody BLOB, handle_id INTEGER, service TEXT, date INTEGER, is_from_me INTEGER DEFAULT 0, is_system_message INTEGER DEFAULT 0, item_type INTEGER DEFAULT 0, associated_message_type INTEGER DEFAULT 0);
        CREATE TABLE chat_message_join (chat_id INTEGER, message_id INTEGER, message_date INTEGER);
        CREATE TABLE chat_handle_join (chat_id INTEGER, handle_id INTEGER);
        INSERT INTO handle VALUES (1, '+8613800001111', 'iMessage');
        INSERT INTO handle VALUES (2, '95539', 'SMS');
        INSERT INTO chat VALUES (1, 'iMessage;-;+8613800001111', 45, '+8613800001111', 'iMessage', '', 0);
        INSERT INTO chat VALUES (2, 'SMS;-;95539', 45, '95539', 'SMS', '', 1);
        INSERT INTO chat_handle_join VALUES (1, 1);
        INSERT INTO chat_handle_join VALUES (2, 2);
        INSERT INTO message (ROWID, guid, text, handle_id, service, date, is_from_me) VALUES (1, 'm-1', '下午三点喝咖啡？', 1, 'iMessage', \(nowNano), 0);
        INSERT INTO message (ROWID, guid, text, handle_id, service, date, is_from_me) VALUES (2, 'm-2', '【南航】您的航班已值机成功', 2, 'SMS', \(nowNano), 0);
        INSERT INTO chat_message_join VALUES (1, 1, \(nowNano));
        INSERT INTO chat_message_join VALUES (2, 2, \(nowNano));
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
}
