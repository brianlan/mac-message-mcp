import AppKit
import Darwin
import Foundation
import MessageMCPCore

private func logStderr(_ message: String) {
    let line = "[MacMessageHelper] \(message)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

struct HelperCLIOptions {
    var socketPath: String = ProcessInfo.processInfo.environment["MAC_MESSAGE_MCP_SOCKET"] ?? Policy.defaultSocketPath
    var dbPath: String = ProcessInfo.processInfo.environment["MAC_MESSAGE_MCP_DB"] ?? Policy.defaultMessagesDBPath
    var policyPath: String? = ProcessInfo.processInfo.environment["MAC_MESSAGE_MCP_POLICY"]
    var checkOnly: Bool = false
    var headless: Bool = false
    var startPaused: Bool = false
    var showHelp: Bool = false
}

func parseArgs(_ args: [String]) -> HelperCLIOptions {
    var opts = HelperCLIOptions()
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--socket":
            if i + 1 < args.count {
                opts.socketPath = args[i + 1]
                i += 1
            }
        case "--db":
            if i + 1 < args.count {
                opts.dbPath = args[i + 1]
                i += 1
            }
        case "--policy":
            if i + 1 < args.count {
                opts.policyPath = args[i + 1]
                i += 1
            }
        case "--check":
            opts.checkOnly = true
        case "--headless":
            opts.headless = true
        case "--start-paused":
            opts.startPaused = true
        case "-h", "--help":
            opts.showHelp = true
        default:
            logStderr("Ignoring unknown argument: \(args[i])")
        }
        i += 1
    }
    return opts
}

private func printUsage() {
    let text = """
    MacMessageHelper \(BuildInfo.version) - Privileged Read-Only Apple Messages Helper

    Usage:
      MacMessageHelper [options]

    Options:
      --socket <path>   Unix domain socket path (default: ~/.local/state/mac-message-mcp/helper.sock)
      --db <path>       Messages SQLite database path (default: ~/Library/Messages/chat.db)
      --policy <path>   Explicit policy.json path (otherwise prefers system hardened policy, then user policy)
      --start-paused    Start with message reading paused until enabled from the menu bar
      --headless        Run without macOS menu bar icon (background daemon mode)
      --check           Verify read-only access to chat.db and exit
      -h, --help        Show this help message
    """
    print(text)
}

let options = parseArgs(CommandLine.arguments)
if options.showHelp {
    printUsage()
    exit(0)
}

do {
    let loaded = try Policy.load(explicitPath: options.policyPath)
    let store = MessagesStore(
        dbPath: options.dbPath,
        policy: loaded.policy,
        policySource: loaded.source
    )

    if options.checkOnly {
        try store.checkAccess()
        logStderr("OK: Read-only access verified for \(store.dbPath) (policy: \(loaded.source), max_lookback_days=\(loaded.policy.maxLookbackDays), filter_otp=\(loaded.policy.filterOTP))")
        exit(0)
    }

    let handler = HelperRequestHandler(store: store, readingEnabled: !options.startPaused)
    let server = UnixSocketServer(socketPath: options.socketPath) { request in
        handler.handle(request)
    }

    try server.start()
    logStderr("Listening on \(server.socketPath) (policy: \(loaded.source), reading_enabled=\(!options.startPaused), max_lookback_days=\(loaded.policy.maxLookbackDays), filter_otp=\(loaded.policy.filterOTP), filter_short_codes=\(loaded.policy.filterShortCodes), allowlist=\(loaded.policy.allowlistEnabled))")

    // Log a non-fatal startup advisory if FDA is not yet granted so LaunchAgent logs stay clear.
    do {
        try store.checkAccess()
        logStderr("Read-only access to Messages database verified.")
    } catch {
        logStderr("Startup check warning: \(error.localizedDescription)")
    }

    // Handle SIGTERM / SIGINT cleanly to unlink socket on exit.
    signal(SIGTERM, SIG_IGN)
    signal(SIGINT, SIG_IGN)

    let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)

    if options.headless {
        let shutdownHandler: @Sendable () -> Void = {
            logStderr("Shutting down...")
            server.stop()
            exit(0)
        }
        sigTerm.setEventHandler(handler: shutdownHandler)
        sigInt.setEventHandler(handler: shutdownHandler)
        sigTerm.resume()
        sigInt.resume()

        dispatchMain()
    } else {
        let shutdownHandler: @Sendable () -> Void = {
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
        sigTerm.setEventHandler(handler: shutdownHandler)
        sigInt.setEventHandler(handler: shutdownHandler)
        sigTerm.resume()
        sigInt.resume()

        MainActor.assumeIsolated {
            let app = NSApplication.shared
            let delegate = MenuBarAppDelegate(
                handler: handler,
                server: server,
                dbPath: options.dbPath,
                explicitPolicyPath: options.policyPath,
                logStderr: logStderr
            )
            app.delegate = delegate
            // Retain delegate strongly for the lifetime of NSApp.run()
            withExtendedLifetime(delegate) {
                app.run()
            }
        }
    }
} catch {
    logStderr("Fatal error: \(error.localizedDescription)")
    exit(1)
}
