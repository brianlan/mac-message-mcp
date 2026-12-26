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
    public let readingEnabled: Bool
    public let helperVersion: String

    public init(
        status: String = "ok",
        readingEnabled: Bool = true,
        helperVersion: String = BuildInfo.version
    ) {
        self.status = status
        self.readingEnabled = readingEnabled
        self.helperVersion = helperVersion
    }

    enum CodingKeys: String, CodingKey {
        case status
        case readingEnabled = "reading_enabled"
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
///
/// Holds an in-process, lock-protected human pause switch (`readingEnabled`).
/// Note: Intentionally exposes NO IPC method to toggle or resume reading — only the local
/// user interacting with the macOS menu bar UI may pause or resume message access.
public final class HelperRequestHandler: @unchecked Sendable {
    private let lock = NSLock()
    private var _store: MessagesStore
    private var _readingEnabled: Bool

    public init(store: MessagesStore, readingEnabled: Bool = true) {
        self._store = store
        self._readingEnabled = readingEnabled
    }

    public var isReadingEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _readingEnabled
    }

    public var currentStore: MessagesStore {
        lock.lock()
        defer { lock.unlock() }
        return _store
    }

    public func setReadingEnabled(_ enabled: Bool) {
        lock.lock()
        _readingEnabled = enabled
        lock.unlock()
    }

    @discardableResult
    public func toggleReading() -> Bool {
        lock.lock()
        _readingEnabled.toggle()
        let next = _readingEnabled
        lock.unlock()
        return next
    }

    public func updateStore(_ newStore: MessagesStore) {
        lock.lock()
        _store = newStore
        lock.unlock()
    }

    public func currentPolicySummary() -> PolicySummary {
        lock.lock()
        let store = _store
        let enabled = _readingEnabled
        lock.unlock()
        return store.policy.summary(source: store.policySource, readingEnabled: enabled)
    }

    public func handle(_ request: IPCRequest) -> IPCResponse {
        lock.lock()
        let store = _store
        let readingEnabled = _readingEnabled
        lock.unlock()

        do {
            switch request.method {
            case "ping":
                return .success(ping: PingPayload(
                    status: readingEnabled ? "ok" : "paused",
                    readingEnabled: readingEnabled
                ))
            case "get_policy":
                return .success(policy: store.policy.summary(
                    source: store.policySource,
                    readingEnabled: readingEnabled
                ))
            case "list_chats":
                guard readingEnabled else {
                    return Self.pausedResponse()
                }
                let params = request.listChats ?? ListChatsParams()
                let result = try store.listChats(
                    days: params.days,
                    limit: params.limit,
                    senderFilter: params.senderFilter ?? .all
                )
                return .success(chats: result)
            case "get_messages":
                guard readingEnabled else {
                    return Self.pausedResponse()
                }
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
                guard readingEnabled else {
                    return Self.pausedResponse()
                }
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

    private static func pausedResponse() -> IPCResponse {
        .failure(
            code: "READING_PAUSED",
            message: "Apple Messages reading is currently paused from the MacMessageHelper menu bar. Click the menu bar icon and choose '开启读取' (Resume Reading) to allow access."
        )
    }
}
