import Darwin
import Foundation

public enum UnixSocketError: Error, LocalizedError, Sendable {
    case pathTooLong(String)
    case syscallFailed(String, Int32)
    case helperUnavailable(socketPath: String, detail: String)
    case protocolError(String)
    case unauthorizedPeer(uid: uid_t)

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let path):
            return "Unix socket path exceeds macOS limit (103 bytes): \(path)"
        case .syscallFailed(let call, let code):
            return "Socket \(call) failed (errno \(code): \(String(cString: strerror(code))))"
        case .helperUnavailable(let socketPath, let detail):
            return "MacMessageHelper is not reachable at \(socketPath) (\(detail)). Ensure the LaunchAgent is loaded (`launchctl list | grep mac-message-mcp`) and MacMessageHelper.app has Full Disk Access."
        case .protocolError(let msg):
            return "IPC protocol error: \(msg)"
        case .unauthorizedPeer(let uid):
            return "Rejected IPC connection from unauthorized UID \(uid)"
        }
    }
}

/// Hardened POSIX `AF_UNIX` server used by `MacMessageHelper`.
///
/// Enforces:
/// - Parent directory mode `0700`
/// - Socket file mode `0600` (user-only)
/// - Peer UID verification via `getpeereid` (`peerUID == geteuid()`)
/// - Bounded request payload (64 KiB) and socket I/O timeouts
public final class UnixSocketServer: @unchecked Sendable {
    public let socketPath: String
    private let handler: @Sendable (IPCRequest) -> IPCResponse
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var boundDev: dev_t = 0
    private var boundIno: ino_t = 0
    private var hasBoundStat = false
    private var running = false
    private var acceptThread: Thread?

    private static let maxRequestBytes = 65_536
    private static let ioTimeoutSeconds = 10

    public init(socketPath: String, handler: @escaping @Sendable (IPCRequest) -> IPCResponse) {
        self.socketPath = (socketPath as NSString).expandingTildeInPath
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() throws {
        signal(SIGPIPE, SIG_IGN)

        let url = URL(fileURLWithPath: socketPath)
        let dirURL = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(dirURL.path, 0o700)

        // Only unlink existing path if it is a stale Unix socket
        var st = stat()
        if lstat(socketPath, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFSOCK {
                _ = unlink(socketPath)
            } else {
                throw UnixSocketError.protocolError("Refusing to overwrite non-socket file at \(socketPath)")
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketError.syscallFailed("socket", errno)
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = try Self.makeSockAddr(path: socketPath)
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)

        let previousMask = umask(0o177)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, addrLen)
            }
        }
        _ = umask(previousMask)

        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw UnixSocketError.syscallFailed("bind", err)
        }

        _ = chmod(socketPath, 0o600)

        var boundStat = stat()
        let gotBoundStat = (lstat(socketPath, &boundStat) == 0)

        guard listen(fd, 32) == 0 else {
            let err = errno
            close(fd)
            _ = unlink(socketPath)
            throw UnixSocketError.syscallFailed("listen", err)
        }

        lock.lock()
        listenFD = fd
        boundDev = boundStat.st_dev
        boundIno = boundStat.st_ino
        hasBoundStat = gotBoundStat
        running = true
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        thread.name = "MacMessageHelper.AcceptLoop"
        acceptThread = thread
        thread.start()
    }

    public func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        let fd = listenFD
        listenFD = -1
        let expectedDev = boundDev
        let expectedIno = boundIno
        let checkInode = hasBoundStat
        hasBoundStat = false
        lock.unlock()

        if fd >= 0 {
            _ = shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        if wasRunning {
            var st = stat()
            if lstat(socketPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK {
                // Never unlink a newer instance's socket if another process replaced it.
                if !checkInode || (st.st_dev == expectedDev && st.st_ino == expectedIno) {
                    _ = unlink(socketPath)
                }
            }
        }
    }

    private func isRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning() {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR {
                    continue
                }
                if !isRunning() {
                    break
                }
                usleep(50_000)
                continue
            }

            let handlerCopy = self.handler
            DispatchQueue.global(qos: .userInitiated).async {
                Self.handleClient(clientFD: clientFD, handler: handlerCopy)
            }
        }
    }

    private static func handleClient(clientFD: Int32, handler: @Sendable (IPCRequest) -> IPCResponse) {
        defer { close(clientFD) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        setIOTimeout(fd: clientFD, seconds: ioTimeoutSeconds)

        // Verify peer effective UID matches Helper's effective UID
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == geteuid() else {
            let resp = IPCResponse.failure(code: "UNAUTHORIZED", message: "Peer UID verification failed")
            _ = try? writeLine(fd: clientFD, response: resp)
            return
        }

        do {
            let lineData = try readLine(fd: clientFD, maxBytes: maxRequestBytes)
            let request = try JSONDecoder().decode(IPCRequest.self, from: lineData)
            let response = handler(request)
            try writeLine(fd: clientFD, response: response)
        } catch {
            let resp = IPCResponse.failure(code: "BAD_REQUEST", message: error.localizedDescription)
            _ = try? writeLine(fd: clientFD, response: resp)
        }
    }

    static func makeSockAddr(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            throw UnixSocketError.pathTooLong(path)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (idx, byte) in pathBytes.enumerated() {
                buf[idx] = byte
            }
            buf[pathBytes.count] = 0
        }
        return addr
    }

    static func setIOTimeout(fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func readLine(fd: Int32, maxBytes: Int) throws -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                throw UnixSocketError.syscallFailed("recv", errno)
            }
            if n == 0 {
                break
            }

            if let newlineIndex = chunk[0..<n].firstIndex(of: 0x0A) {
                buffer.append(contentsOf: chunk[0..<newlineIndex])
                break
            }

            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count > maxBytes {
                throw UnixSocketError.protocolError("Message exceeds maximum size (\(maxBytes) bytes)")
            }
        }

        guard !buffer.isEmpty else {
            throw UnixSocketError.protocolError("Empty IPC payload")
        }
        return buffer
    }

    static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let n = send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw UnixSocketError.syscallFailed("send", errno)
                }
                if n == 0 {
                    throw UnixSocketError.protocolError("Socket closed while writing")
                }
                totalSent += n
            }
        }
    }

    private static func writeLine(fd: Int32, response: IPCResponse) throws {
        var data = try JSONEncoder().encode(response)
        data.append(0x0A)
        try writeAll(fd: fd, data: data)
    }
}

/// Unprivileged client used by `mac-message-mcp` to call `MacMessageHelper` over Unix Domain Socket.
public final class UnixSocketClient: Sendable {
    public let socketPath: String
    public let timeoutSeconds: Int

    private static let maxResponseBytes = 8 * 1024 * 1024 // 8 MiB

    public init(socketPath: String = Policy.defaultSocketPath, timeoutSeconds: Int = 15) {
        self.socketPath = (socketPath as NSString).expandingTildeInPath
        self.timeoutSeconds = timeoutSeconds
    }

    public func send(_ request: IPCRequest) throws -> IPCResponse {
        signal(SIGPIPE, SIG_IGN)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UnixSocketError.syscallFailed("socket", errno)
        }
        defer { close(fd) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        UnixSocketServer.setIOTimeout(fd: fd, seconds: timeoutSeconds)

        var addr = try UnixSocketServer.makeSockAddr(path: socketPath)
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, addrLen)
            }
        }

        guard connectResult == 0 else {
            let err = errno
            let detail = String(cString: strerror(err))
            throw UnixSocketError.helperUnavailable(socketPath: socketPath, detail: detail)
        }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        try UnixSocketServer.writeAll(fd: fd, data: payload)

        let responseData = try UnixSocketServer.readLine(fd: fd, maxBytes: Self.maxResponseBytes)
        return try JSONDecoder().decode(IPCResponse.self, from: responseData)
    }
}
