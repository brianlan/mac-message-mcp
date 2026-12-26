import Foundation

public struct IPCRequest: Codable, Sendable {
    public let method: String
    public let listChats: ListChatsParams?
    public let getMessages: GetMessagesParams?
    public let searchMessages: SearchMessagesParams?

    public init(
        method: String,
        listChats: ListChatsParams? = nil,
        getMessages: GetMessagesParams? = nil,
        searchMessages: SearchMessagesParams? = nil
    ) {
        self.method = method
        self.listChats = listChats
        self.getMessages = getMessages
        self.searchMessages = searchMessages
    }

    enum CodingKeys: String, CodingKey {
        case method
        case listChats = "list_chats"
        case getMessages = "get_messages"
        case searchMessages = "search_messages"
    }
}

public struct ListChatsParams: Codable, Sendable {
    public let days: Int?
    public let limit: Int?
    public let senderFilter: SenderFilter?

    public init(days: Int? = nil, limit: Int? = nil, senderFilter: SenderFilter? = nil) {
        self.days = days
        self.limit = limit
        self.senderFilter = senderFilter
    }

    enum CodingKeys: String, CodingKey {
        case days
        case limit
        case senderFilter = "sender_filter"
    }
}

public struct GetMessagesParams: Codable, Sendable {
    public let chatIdentifier: String?
    public let days: Int?
    public let after: String?
    public let before: String?
    public let limit: Int?
    public let senderFilter: SenderFilter?

    public init(
        chatIdentifier: String? = nil,
        days: Int? = nil,
        after: String? = nil,
        before: String? = nil,
        limit: Int? = nil,
        senderFilter: SenderFilter? = nil
    ) {
        self.chatIdentifier = chatIdentifier
        self.days = days
        self.after = after
        self.before = before
        self.limit = limit
        self.senderFilter = senderFilter
    }

    enum CodingKeys: String, CodingKey {
        case chatIdentifier = "chat_identifier"
        case days
        case after
        case before
        case limit
        case senderFilter = "sender_filter"
    }
}

public struct SearchMessagesParams: Codable, Sendable {
    public let query: String
    public let chatIdentifier: String?
    public let days: Int?
    public let limit: Int?
    public let senderFilter: SenderFilter?

    public init(
        query: String,
        chatIdentifier: String? = nil,
        days: Int? = nil,
        limit: Int? = nil,
        senderFilter: SenderFilter? = nil
    ) {
        self.query = query
        self.chatIdentifier = chatIdentifier
        self.days = days
        self.limit = limit
        self.senderFilter = senderFilter
    }

    enum CodingKeys: String, CodingKey {
        case query
        case chatIdentifier = "chat_identifier"
        case days
        case limit
        case senderFilter = "sender_filter"
    }
}

public struct IPCErrorPayload: Codable, Sendable, Equatable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct PingPayload: Codable, Sendable, Equatable {
    public let status: String
    public let helperVersion: String

    public init(status: String = "ok", helperVersion: String = BuildInfo.version) {
        self.status = status
        self.helperVersion = helperVersion
    }

    enum CodingKeys: String, CodingKey {
        case status
        case helperVersion = "helper_version"
    }
}

public struct IPCResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let ping: PingPayload?
    public let policy: PolicySummary?
    public let chats: ListChatsResponse?
    public let messages: MessagesResponse?
    public let error: IPCErrorPayload?

    public static func success(ping: PingPayload) -> IPCResponse {
        IPCResponse(ok: true, ping: ping, policy: nil, chats: nil, messages: nil, error: nil)
    }

    public static func success(policy: PolicySummary) -> IPCResponse {
        IPCResponse(ok: true, ping: nil, policy: policy, chats: nil, messages: nil, error: nil)
    }

    public static func success(chats: ListChatsResponse) -> IPCResponse {
        IPCResponse(ok: true, ping: nil, policy: nil, chats: chats, messages: nil, error: nil)
    }

    public static func success(messages: MessagesResponse) -> IPCResponse {
        IPCResponse(ok: true, ping: nil, policy: nil, chats: nil, messages: messages, error: nil)
    }

    public static func failure(code: String, message: String) -> IPCResponse {
        IPCResponse(ok: false, ping: nil, policy: nil, chats: nil, messages: nil, error: IPCErrorPayload(code: code, message: message))
    }
}

/// Dispatches IPC requests against a `MessagesStore` (used exclusively inside `MacMessageHelper`).
public final class HelperRequestHandler: Sendable {
    public let store: MessagesStore

    public init(store: MessagesStore) {
        self.store = store
    }

    public func handle(_ request: IPCRequest) -> IPCResponse {
        do {
            switch request.method {
            case "ping":
                return .success(ping: PingPayload())
            case "get_policy":
                return .success(policy: store.policy.summary(source: store.policySource))
            case "list_chats":
                let params = request.listChats ?? ListChatsParams()
                let result = try store.listChats(
                    days: params.days,
                    limit: params.limit,
                    senderFilter: params.senderFilter ?? .all
                )
                return .success(chats: result)
            case "get_messages":
                let params = request.getMessages ?? GetMessagesParams()
                let result = try store.getMessages(
                    chatIdentifier: params.chatIdentifier,
                    days: params.days,
                    after: params.after,
                    before: params.before,
                    limit: params.limit,
                    senderFilter: params.senderFilter ?? .all
                )
                return .success(messages: result)
            case "search_messages":
                guard let params = request.searchMessages else {
                    return .failure(code: "INVALID_PARAMETER", message: "Missing search_messages parameters")
                }
                let result = try store.searchMessages(
                    query: params.query,
                    chatIdentifier: params.chatIdentifier,
                    days: params.days,
                    limit: params.limit,
                    senderFilter: params.senderFilter ?? .all
                )
                return .success(messages: result)
            default:
                return .failure(code: "UNKNOWN_METHOD", message: "Unsupported helper method: \(request.method)")
            }
        } catch let err as MessagesStoreError {
            return .failure(code: err.errorCode, message: err.localizedDescription)
        } catch {
            return .failure(code: "INTERNAL_ERROR", message: error.localizedDescription)
        }
    }
}
