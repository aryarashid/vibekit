import CoreFoundation
import Foundation
import VibeKitCore

/// One request per line on stdio. Nothing creates a server or runs a tool during GUI startup.
struct MCPServer {
    typealias Handler = @Sendable (ServerAction) async throws -> CommandOutput
    let allowControl: Bool
    let handler: Handler

    init(allowControl: Bool = false, handler: @escaping Handler = { try await ListCommand().run($0, format: .mcp) }) {
        self.allowControl = allowControl
        self.handler = handler
    }

    func run() async {
        while let line = readLine() {
            if let reply = await handleRequest(Data(line.utf8)) { FileHandle.standardOutput.write(reply + Data([10])) }
        }
    }

    private struct RPCError: Error {
        let code: Int
        let message: String
        init(_ code: Int, _ message: String) { self.code = code; self.message = message }
    }

    /// One line of input: a request, a notification, or a JSON-RPC batch of them. Nil when nothing is owed back.
    func handleRequest(_ data: Data) async -> Data? {
        func encoded(_ value: Any) -> Data? {
            try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
        }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
            return encoded(Self.failure(id: NSNull(), RPCError(-32700, "Parse error")))
        }
        // Protocol 2025-03-26 has clients send batches. Each member is answered on its own, in order, and a batch
        // of notifications alone gets no reply at all.
        guard let batch = object as? [Any] else { return await handle(object).flatMap(encoded) }
        guard !batch.isEmpty else { return encoded(Self.failure(id: NSNull(), RPCError(-32600, "Invalid request"))) }
        var replies: [[String: Any]] = []
        for member in batch {
            if let reply = await handle(member) { replies.append(reply) }
        }
        return replies.isEmpty ? nil : encoded(replies)
    }

    private static func failure(id: Any, _ error: RPCError) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": error.code, "message": error.message]]
    }

    private func handle(_ object: Any) async -> [String: Any]? {
        var id: Any = NSNull()
        func response(_ key: String, _ value: Any) -> [String: Any] { ["jsonrpc": "2.0", "id": id, key: value] }
        do {
            guard let request = object as? [String: Any], request["jsonrpc"] as? String == "2.0",
                  let method = request["method"] as? String else { throw RPCError(-32600, "Invalid request") }
            // Notifications get no response and must never dispatch a control action.
            guard let requestID = request["id"] else { return nil }
            guard requestID is String || Self.isInteger(requestID) else { throw RPCError(-32600, "Invalid request ID") }
            id = requestID
            let params = request["params"] as? [String: Any] ?? [:]
            guard request["params"] == nil || request["params"] is [String: Any] else { throw RPCError(-32602, "Expected an object for params") }
            switch method {
            case "initialize":
                let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
                let requested = params["protocolVersion"] as? String ?? ""
                return response("result", ["protocolVersion": versions.contains(requested) ? requested : versions[0],
                                           "capabilities": ["tools": [String: Any]()],
                                           "serverInfo": ["name": "VibeKit", "title": "Vibe Kit", "version": CLIArguments.versionString],
                                           "instructions": instructions])
            case "ping": return response("result", [String: Any]())
            case "tools/list":
                return response("result", ["tools": Tool.allCases.filter { allowControl || !$0.control }.map(\.schema)])
            case "tools/call":
                guard let name = params["name"] as? String, let tool = Tool(rawValue: name) else { throw RPCError(-32602, "Unknown tool") }
                guard !tool.control || allowControl else { throw RPCError(-32602, "\(name) requires --allow-control") }
                guard params["arguments"] == nil || params["arguments"] is [String: Any] else { throw RPCError(-32602, "Expected an arguments object") }
                let action = try tool.action(params["arguments"] as? [String: Any] ?? [:])
                do {
                    let output = try await handler(action)
                    return response("result", ["content": [["type": "text", "text": output.text]]])
                } catch {
                    return response("result", ["content": [["type": "text", "text": error.localizedDescription]], "isError": true])
                }
            default: throw RPCError(-32601, "Method not found")
            }
        } catch let error as RPCError {
            return Self.failure(id: id, error)
        } catch { return Self.failure(id: id, RPCError(-32603, "Internal error")) }
    }

    /// What a client tells its model about this server when it connects. Every protocol version has `instructions`.
    var instructions: String {
        let control = allowControl
            ? "stop_server ends a server's processes. restart_server ends them and runs the server's command again."
            : "stop_server and restart_server are off: they need --allow-control in the command that starts this MCP server."
        return """
            Vibe Kit knows which dev servers, databases and services are listening on this Mac. \
            Call list_servers before starting a dev server: the one you need may already be running, and the result has \
            its URL, folder and branch. Call check_port with next_free to choose a free port instead of guessing one. \
            Call probe_server to confirm that a server answers. read_server_logs has output only for servers that \
            Vibe Kit started or restarted. A target is a port, a PID, or a project name or title from list_servers. \
            \(control)
            """
    }

    /// A request ID is echoed back untouched, so any whole number will do, including one past `Int.max`.
    private static func isInteger(_ value: Any) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        return !CFNumberIsFloatType(number) || number as? Int != nil
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    private enum Tool: String, CaseIterable {
        case list = "list_servers", port = "check_port", probe = "probe_server", logs = "read_server_logs"
        case prompts = "list_prompts", stop = "stop_server", restart = "restart_server"

        var control: Bool { self == .stop || self == .restart }
        var description: String {
            switch self {
            case .list: "List local servers with projectRoot, branch, worktree, saved workspaces and directoryMissing. Match the current checkout before reusing a URL. Optionally include other listeners and sampled CPU usage. Uses explicit 127.0.0.1 or [::1] URLs when another listener shares the port (such as AirPlay Receiver on 5000 or 7000)."
            case .port: "Check port availability and ownership, or find the next free port."
            case .probe: "Read the HTTP status, title and HTTPS indicator from a local server. Pass 127.0.0.1 or ::1 as host when a port is shared (such as AirPlay Receiver on 5000 or 7000) so localhost does not reach the other listener."
            case .logs: "Read the last lines of a server's recorded log (newest run if stopped) without terminal escapes."
            case .prompts: "Search saved prompts by title and text, in library order."
            case .stop: "Stop a server by port, PID or project/title. Refuses containers."
            case .restart: "Restart a server by port, PID or project/title and capture its output. Fails with log lines if it exits before listening; refuses containers, missing folders, missing executables and servers without a launch command."
            }
        }

        /// The name a client shows a person in place of `list_servers`.
        var title: String {
            switch self {
            case .list: "List servers"
            case .port: "Check port"
            case .probe: "Probe server"
            case .logs: "Read server logs"
            case .prompts: "List prompts"
            case .stop: "Stop server"
            case .restart: "Restart server"
            }
        }

        /// What an argument means for this tool. The model reads it next to the argument's type.
        func summary(of field: Field) -> String {
            switch (self, field) {
            case (_, .includeOther): "Also list listeners that are not dev servers, databases or services, such as apps and system processes. Default false."
            case (_, .includeCPU): "Measure CPU use, which takes about a third of a second longer. Without it, cpu is null. Default false."
            case (.port, .port): "The port to check, or the port to start looking from with next_free."
            case (_, .port): "The port the server listens on."
            case (_, .nextFree): "Return the first free port at or above port, in place of who holds port. Default false."
            case (_, .host): "localhost, a loopback address, or one of this Mac's own IPv4 addresses. Default localhost."
            case (.logs, .target): "A port, a PID, or a project name or title from list_servers. A server that has stopped is found by its name or its last port."
            case (_, .target): "A port, a PID, or a project name or title from list_servers. It must name one running server."
            case (_, .tail): "How many lines to return from the end of the log. Default 50."
            case (_, .query): "Text to find in prompt titles and bodies. Leave it out to list every prompt."
            }
        }

        enum Field: String {
            case includeOther = "include_other", includeCPU = "include_cpu", port, nextFree = "next_free", host, target
            case tail = "tail_lines", query

            var type: String {
                switch self {
                case .includeOther, .includeCPU, .nextFree: "boolean"
                case .port, .tail: "integer"
                default: "string"
                }
            }
            var required: Bool { self == .port || self == .target }
            var schema: [String: Any] {
                var schema: [String: Any] = ["type": type]
                switch self {
                case .port: schema["minimum"] = 1; schema["maximum"] = 65535
                case .tail: schema["minimum"] = 0
                case .target, .host: schema["minLength"] = 1
                default: break
                }
                return schema
            }
        }

        var fields: [Field] {
            switch self {
            case .list: [.includeOther, .includeCPU]
            case .port: [.port, .nextFree]
            case .probe: [.port, .host]
            case .logs: [.target, .tail]
            case .prompts: [.query]
            case .stop, .restart: [.target]
            }
        }
        var schema: [String: Any] {
            let properties = Dictionary(uniqueKeysWithValues: fields.map { field in
                (field.rawValue, field.schema.merging(["description": summary(of: field)]) { _, new in new })
            })
            let input: [String: Any] = ["type": "object", "properties": properties, "required": fields.filter(\.required).map(\.rawValue),
                                        "additionalProperties": false]
            // Every tool works on this Mac only. A client can run the read-only ones without asking and in parallel,
            // and knows to confirm the two that end a server's processes.
            var annotations: [String: Any] = ["title": title, "readOnlyHint": !control, "openWorldHint": false]
            if control {
                annotations["destructiveHint"] = true
                annotations["idempotentHint"] = false
            }
            // `annotations` came with protocol 2025-03-26 and `title` with 2025-06-18. A client on an older version
            // ignores the fields it does not know.
            return ["name": rawValue, "title": title, "description": description, "inputSchema": input, "annotations": annotations]
        }

        func action(_ args: [String: Any]) throws -> ServerAction {
            guard Set(args.keys).isSubset(of: fields.map(\.rawValue)) else { throw RPCError(-32602, "Unexpected argument for \(rawValue)") }
            func string(_ name: Field, default fallback: String? = nil) throws -> String {
                if args[name.rawValue] == nil, let fallback { return fallback }
                guard let value = args[name.rawValue] as? String,
                      name == .query || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw RPCError(-32602, "Expected string for \(name.rawValue)")
                }
                return value
            }
            func bool(_ name: Field) throws -> Bool {
                guard let value = args[name.rawValue] else { return false }
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                    throw RPCError(-32602, "Expected boolean for \(name.rawValue)")
                }
                return number.boolValue
            }
            func port() throws -> UInt16 {
                guard let value = MCPServer.integer(args["port"]), let port = UInt16(exactly: value), port > 0 else {
                    throw RPCError(-32602, "Expected port 1–65535")
                }
                return port
            }
            switch self {
            case .list: return try .list(all: bool(.includeOther), cpu: bool(.includeCPU))
            case .port: return try .port(port(), next: bool(.nextFree))
            case .probe:
                var host = try string(.host, default: "localhost")
                if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
                // Require a local host, never remote destinations, URL credentials, paths or an embedded port.
                guard let components = URLComponents(string: "http://\(host)"), components.host?.isEmpty == false,
                      components.port == nil, components.user == nil, components.password == nil,
                      components.path.isEmpty, components.query == nil, components.fragment == nil else { throw RPCError(-32602, "Invalid host") }
                guard Probe.isLocal(host) else { throw RPCError(-32602, "Host must be local") }
                return try .probe(port(), host: host)
            case .logs:
                guard let lines = MCPServer.integer(args["tail_lines"] ?? 50), lines >= 0 else { throw RPCError(-32602, "Expected nonnegative tail_lines") }
                return try .logs(string(.target), tail: lines)
            case .prompts: return try .prompts(string(.query, default: ""))
            case .stop: return try .stop(string(.target))
            case .restart: return try .restart(string(.target))
            }
        }
    }
}
