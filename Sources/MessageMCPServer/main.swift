import Darwin
import Foundation
import MessageMCPCore

private func logStderr(_ message: String) {
    let line = "[mac-message-mcp] \(message)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

struct ServerCLIOptions {
    var socketPath: String = ProcessInfo.processInfo.environment["MAC_MESSAGE_MCP_SOCKET"] ?? Policy.defaultSocketPath
    var pingHelper: Bool = false
    var showHelp: Bool = false
}

func parseArgs(_ args: [String]) -> ServerCLIOptions {
    var opts = ServerCLIOptions()
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--socket":
            if i + 1 < args.count {
                opts.socketPath = args[i + 1]
                i += 1
            }
        case "--ping":
            opts.pingHelper = true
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
    mac-message-mcp \(BuildInfo.version) - Unprivileged stdio MCP Server for Apple Messages

    Usage:
      mac-message-mcp [options]

    Options:
      --socket <path>   MacMessageHelper Unix domain socket path (default: ~/.local/state/mac-message-mcp/helper.sock)
      --ping            Check connectivity to MacMessageHelper and print policy summary, then exit
      -h, --help        Show this help message
    """
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

let options = parseArgs(CommandLine.arguments)
if options.showHelp {
    printUsage()
    exit(0)
}

signal(SIGPIPE, SIG_IGN)
let client = UnixSocketClient(socketPath: options.socketPath)

if options.pingHelper {
    do {
        let pingResp = try client.send(IPCRequest(method: "ping"))
        let policyResp = try client.send(IPCRequest(method: "get_policy"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if pingResp.ok, let summary = policyResp.policy {
            let data = try encoder.encode(summary)
            if let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            exit(0)
        } else {
            logStderr("Helper returned error: \(policyResp.error?.message ?? pingResp.error?.message ?? "unknown")")
            exit(1)
        }
    } catch {
        logStderr("Ping failed: \(error.localizedDescription)")
        exit(1)
    }
}

let mcpServer = MCPServer(transport: client)
let stdoutHandle = FileHandle.standardOutput

// Line-oriented stdio JSON-RPC loop. Never writes non-JSON-RPC output to stdout.
while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
        continue
    }
    guard let inputData = trimmed.data(using: .utf8) else {
        continue
    }

    if let responseData = mcpServer.handleLine(inputData) {
        var out = responseData
        out.append(0x0A)
        stdoutHandle.write(out)
    }
}
