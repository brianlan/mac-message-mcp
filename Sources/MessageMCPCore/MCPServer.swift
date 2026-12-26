import Foundation

/// Minimal, strict, Swift-6-concurrency-safe JSON value type for MCP JSON-RPC 2.0 payloads.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else if let arrVal = try? container.decode([JSONValue].self) {
            self = .array(arrVal)
        } else if let objVal = try? container.decode([String: JSONValue].self) {
            self = .object(objVal)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }

    public var stringValue: String? {
        if case .string(let v) = self { return v }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let v): return v
        case .double(let d): return Int(d)
        default: return nil
        }
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let v) = self { return v }
        return nil
    }
}

public struct JSONRPCRequest: Codable, Sendable {
    public let jsonrpc: String?
    public let id: JSONValue?
    public let method: String
    public let params: JSONValue?
}

public struct JSONRPCResponse: Codable, Sendable {
    public let jsonrpc: String
    public let id: JSONValue
    public let result: JSONValue?
    public let error: JSONRPCError?

    public static func success(id: JSONValue, result: JSONValue) -> JSONRPCResponse {
        JSONRPCResponse(jsonrpc: "2.0", id: id, result: result, error: nil)
    }

    public static func failure(id: JSONValue, code: Int, message: String) -> JSONRPCResponse {
        JSONRPCResponse(jsonrpc: "2.0", id: id, result: nil, error: JSONRPCError(code: code, message: message))
    }
}

public struct JSONRPCError: Codable, Sendable {
    public let code: Int
    public let message: String
}

/// Protocol abstraction so `MCPServer` can be tested with either a real Unix socket or an in-process mock.
public protocol HelperTransport: Sendable {
    func send(_ request: IPCRequest) throws -> IPCResponse
}

extension UnixSocketClient: HelperTransport {}

/// Unprivileged stdio MCP Server (JSON-RPC 2.0) that proxies read-only tool calls
/// to `MacMessageHelper` over Unix Domain Socket. Never accesses `chat.db` directly.
public final class MCPServer: Sendable {
    private let transport: any HelperTransport
    private let supportedProtocolVersions = ["2025-03-26", "2024-11-05"]

    public init(transport: any HelperTransport) {
        self.transport = transport
    }

    /// Processes a single JSON-RPC request line and returns an optional JSON-RPC response line
    /// (`nil` for notifications, which must not emit a response per JSON-RPC 2.0).
    public func handleLine(_ lineData: Data) -> Data? {
        let request: JSONRPCRequest
        do {
            request = try JSONDecoder().decode(JSONRPCRequest.self, from: lineData)
        } catch {
            let errResp = JSONRPCResponse.failure(
                id: .null,
                code: -32700,
                message: "Parse error: \(error.localizedDescription)"
            )
            return encodeResponse(errResp)
        }

        // JSON-RPC notifications have no `id` and must not receive a response.
        guard let id = request.id else {
            return nil
        }

        let response = handleRequest(id: id, method: request.method, params: request.params)
        return encodeResponse(response)
    }

    private func handleRequest(id: JSONValue, method: String, params: JSONValue?) -> JSONRPCResponse {
        switch method {
        case "initialize":
            let requestedVersion = params?.objectValue?["protocolVersion"]?.stringValue
            let negotiatedVersion = (requestedVersion.flatMap { supportedProtocolVersions.contains($0) ? $0 : nil })
                ?? "2024-11-05"
            let result: JSONValue = .object([
                "protocolVersion": .string(negotiatedVersion),
                "capabilities": .object([
                    "tools": .object([
                        "listChanged": .bool(false)
                    ])
                ]),
                "serverInfo": .object([
                    "name": .string("mac-message-mcp"),
                    "version": .string(BuildInfo.version)
                ])
            ])
            return .success(id: id, result: result)

        case "ping":
            return .success(id: id, result: .object([:]))

        case "tools/list":
            return .success(id: id, result: .object([
                "tools": .array(Self.toolDefinitions())
            ]))

        case "resources/list":
            return .success(id: id, result: .object(["resources": .array([])]))

        case "prompts/list":
            return .success(id: id, result: .object(["prompts": .array([])]))

        case "tools/call":
            return handleToolCall(id: id, params: params)

        default:
            return .failure(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func handleToolCall(id: JSONValue, params: JSONValue?) -> JSONRPCResponse {
        guard let obj = params?.objectValue,
              let toolName = obj["name"]?.stringValue else {
            return .failure(id: id, code: -32602, message: "Invalid params: missing tool name")
        }

        let args = obj["arguments"]?.objectValue ?? [:]

        let parsedSenderFilter: SenderFilter?
        if let rawFilter = args["sender_filter"]?.stringValue {
            guard let filter = SenderFilter(rawValue: rawFilter.lowercased()) else {
                return .success(
                    id: id,
                    result: toolResult(
                        text: "Error: invalid 'sender_filter' value '\(rawFilter)'. Must be one of: all, known, unknown.",
                        isError: true
                    )
                )
            }
            parsedSenderFilter = filter
        } else {
            parsedSenderFilter = nil
        }

        let ipcRequest: IPCRequest
        switch toolName {
        case "get_policy":
            ipcRequest = IPCRequest(method: "get_policy")

        case "list_chats":
            ipcRequest = IPCRequest(
                method: "list_chats",
                listChats: ListChatsParams(
                    days: args["days"]?.intValue,
                    limit: args["limit"]?.intValue,
                    senderFilter: parsedSenderFilter
                )
            )

        case "get_messages":
            ipcRequest = IPCRequest(
                method: "get_messages",
                getMessages: GetMessagesParams(
                    chatIdentifier: args["chat_identifier"]?.stringValue,
                    days: args["days"]?.intValue,
                    after: args["after"]?.stringValue,
                    before: args["before"]?.stringValue,
                    limit: args["limit"]?.intValue,
                    senderFilter: parsedSenderFilter
                )
            )

        case "search_messages":
            guard let query = args["query"]?.stringValue,
                  !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .success(id: id, result: toolResult(text: "Error: 'query' parameter is required and must be non-empty.", isError: true))
            }
            ipcRequest = IPCRequest(
                method: "search_messages",
                searchMessages: SearchMessagesParams(
                    query: query,
                    chatIdentifier: args["chat_identifier"]?.stringValue,
                    days: args["days"]?.intValue,
                    limit: args["limit"]?.intValue,
                    senderFilter: parsedSenderFilter
                )
            )

        default:
            return .failure(id: id, code: -32602, message: "Unknown tool: \(toolName)")
        }

        do {
            let ipcResponse = try transport.send(ipcRequest)
            if !ipcResponse.ok {
                let errCode = ipcResponse.error?.code ?? "HELPER_ERROR"
                let errMsg = ipcResponse.error?.message ?? "Unknown helper error"
                return .success(id: id, result: toolResult(text: "[\(errCode)] \(errMsg)", isError: true))
            }

            let prettyJSON: String
            if let policy = ipcResponse.policy {
                prettyJSON = try encodePrettyJSON(policy)
            } else if let chats = ipcResponse.chats {
                prettyJSON = try encodePrettyJSON(chats)
            } else if let messages = ipcResponse.messages {
                prettyJSON = try encodePrettyJSON(messages)
            } else if let ping = ipcResponse.ping {
                prettyJSON = try encodePrettyJSON(ping)
            } else {
                prettyJSON = "{}"
            }

            return .success(id: id, result: toolResult(text: prettyJSON, isError: false))
        } catch {
            return .success(id: id, result: toolResult(text: error.localizedDescription, isError: true))
        }
    }

    private func toolResult(text: String, isError: Bool) -> JSONValue {
        .object([
            "content": .array([
                .object([
                    "type": .string("text"),
                    "text": .string(text)
                ])
            ]),
            "isError": .bool(isError)
        ])
    }

    private func encodePrettyJSON<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func encodeResponse(_ response: JSONRPCResponse) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(response)
    }

    private static let readOnlyAnnotations: JSONValue = .object([
        "readOnlyHint": .bool(true),
        "destructiveHint": .bool(false),
        "idempotentHint": .bool(true),
        "openWorldHint": .bool(false)
    ])

    private static let senderFilterSchema: JSONValue = .object([
        "type": .string("string"),
        "enum": .array([.string("all"), .string("known"), .string("unknown")]),
        "description": .string("Filter by Apple Messages sender bucket: 'all' (default), 'known' (Known Senders, is_filtered=0), or 'unknown' (Unknown Senders, is_filtered=1).")
    ])

    public static func toolDefinitions() -> [JSONValue] {
        [
            .object([
                "name": .string("get_policy"),
                "description": .string("Return the active read-only security policy enforced by MacMessageHelper (time window, OTP/short-code filters, allowlist status, limits)."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([:]),
                    "additionalProperties": .bool(false)
                ]),
                "annotations": readOnlyAnnotations
            ]),
            .object([
                "name": .string("list_chats"),
                "description": .string("List recent Apple Messages conversations that have non-filtered text messages within the configured lookback time window (read-only; OTPs and attachments excluded)."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "days": .object([
                            "type": .string("integer"),
                            "description": .string("Lookback window in days (clamped to helper max_lookback_days; omit to use helper's active window, including all-time when set to unlimited)."),
                            "minimum": .int(1)
                        ]),
                        "limit": .object([
                            "type": .string("integer"),
                            "description": .string("Maximum number of chats to return (clamped to helper max_limit)."),
                            "minimum": .int(1)
                        ]),
                        "sender_filter": senderFilterSchema
                    ]),
                    "additionalProperties": .bool(false)
                ]),
                "annotations": readOnlyAnnotations
            ]),
            .object([
                "name": .string("get_messages"),
                "description": .string("Read recent Apple Messages text within the configured time window, optionally filtered by chat_identifier, sender_filter (known/unknown), and ISO-8601 time bounds (read-only; attributedBody decoded, OTPs and attachments excluded)."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "chat_identifier": .object([
                            "type": .string("string"),
                            "description": .string("Optional chat identifier from list_chats (phone number, email, or group chat... ID).")
                        ]),
                        "days": .object([
                            "type": .string("integer"),
                            "description": .string("Lookback window in days (clamped to helper max_lookback_days; omit to use helper's active window, including all-time when set to unlimited)."),
                            "minimum": .int(1)
                        ]),
                        "after": .object([
                            "type": .string("string"),
                            "description": .string("Optional lower bound ISO-8601 timestamp (cannot exceed helper max_lookback_days).")
                        ]),
                        "before": .object([
                            "type": .string("string"),
                            "description": .string("Optional upper bound ISO-8601 timestamp for pagination.")
                        ]),
                        "limit": .object([
                            "type": .string("integer"),
                            "description": .string("Maximum number of messages to return (newest first, clamped to helper max_limit)."),
                            "minimum": .int(1)
                        ]),
                        "sender_filter": senderFilterSchema
                    ]),
                    "additionalProperties": .bool(false)
                ]),
                "annotations": readOnlyAnnotations
            ]),
            .object([
                "name": .string("search_messages"),
                "description": .string("Case-insensitive text search over decoded Apple Messages within the configured time window (read-only; searches decoded attributedBody too, OTPs and attachments excluded)."),
                "inputSchema": .object([
                    "type": .string("object"),
                    "properties": .object([
                        "query": .object([
                            "type": .string("string"),
                            "description": .string("Search substring to match against decoded message text.")
                        ]),
                        "chat_identifier": .object([
                            "type": .string("string"),
                            "description": .string("Optional chat identifier to restrict search scope.")
                        ]),
                        "days": .object([
                            "type": .string("integer"),
                            "description": .string("Lookback window in days (clamped to helper max_lookback_days; omit to use helper's active window, including all-time when set to unlimited)."),
                            "minimum": .int(1)
                        ]),
                        "limit": .object([
                            "type": .string("integer"),
                            "description": .string("Maximum number of matching messages to return (newest first, clamped to helper max_limit)."),
                            "minimum": .int(1)
                        ]),
                        "sender_filter": senderFilterSchema
                    ]),
                    "required": .array([.string("query")]),
                    "additionalProperties": .bool(false)
                ]),
                "annotations": readOnlyAnnotations
            ])
        ]
    }
}
