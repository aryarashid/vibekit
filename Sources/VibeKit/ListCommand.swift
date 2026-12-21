import AppKit
import Foundation
import VibeKitCore

struct CommandOutput {
    var text: String
    var exitCode: Int32 = 0

    static func json(_ value: Any, exitCode: Int32 = 0) throws -> Self {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
        return Self(text: String(decoding: data, as: UTF8.self) + "\n", exitCode: exitCode)
    }
}

struct ListCommand {
    enum Format { case text, json, mcp }
    var support = ServerStore.supportDirectory
    var logs = ServerStore.logsDirectory
    /// Every listener, other listeners included. The first flag says whether to measure other listeners' CPU and
    /// memory too, the second whether to sample CPU.
    var scan: @Sendable (Bool, Bool) -> [Server] = Self.scanServers
    var isFree: @Sendable (UInt16) -> Bool = Network.isPortFree
    var clipboard: @Sendable () -> String? = { NSPasteboard.general.string(forType: .string) }
    /// How long a restart waits for the new server to open a port before it reports success anyway.
    var startupWait: Duration = .seconds(10)

    /// A listener the list hides still counts for shared ports, but it is measured only when asked for: measuring a
    /// hidden listener inside a listed server's process tree first would take that child's CPU sample from the server.
    private static func scanServers(all: Bool, cpu: Bool) -> [Server] {
        let scanner = PortScanner()
        var categories = Set(ServerCategory.allCases)
        if !all { categories.remove(.other) }
        if cpu {
            _ = scanner.scan(usageFor: categories)
            Thread.sleep(forTimeInterval: 0.3)
        }
        return ContainerResolver.resolve(servers: scanner.scan(usageFor: categories, fullSweep: true))
            .sorted { ($0.category.sortOrder, $0.primaryPort, $0.rootPid) < ($1.category.sortOrder, $1.primaryPort, $1.rootPid) }
    }

    func run(_ action: ServerAction, format: Format) async throws -> CommandOutput {
        switch action {
        case .list(let all, let cpu):
            // Scan every listener even when the list hides some: AirPlay Receiver holds 5000 and 7000 on every address,
            // so `localhost` there can reach it instead of a server on 127.0.0.1, as the panel already accounts for.
            let everything = scan(all, cpu)
            let servers = all ? everything : everything.filter { $0.category != .other }
            if format == .text { return CommandOutput(text: Self.table(servers, cpu: cpu)) }
            let managed = try ManagedRegistry(directory: support).load()
            let host = Network.lanAddress()
            let shared = Server.sharedPorts(in: everything)
            let saved = (try? JSONDecoder().decode([Workspace].self, from: Data(contentsOf: support.appendingPathComponent("workspaces.json")))) ?? []
            return try .json(servers.map { server in
                var record = Self.record(server, host: host, log: managed[server.id]?.log, cpu: cpu,
                                         sharedPorts: shared, allServers: everything)
                record["workspaces"] = saved.filter { $0.members.contains { $0.matches(server) } }.map(\.name)
                record["directoryMissing"] = !server.directoryExists
                return record
            })
        case .port(let port, let next):
            if next {
                let found = try nextPort(from: port)
                return format == .text ? CommandOutput(text: "\(found)\n") : try .json(["startPort": port, "port": found])
            }
            let free = isFree(port)
            var record: [String: Any] = ["port": port, "free": free]
            var message = "Port \(port) is " + (free ? "free." : "taken.")
            if !free {
                let allServers = scan(true, false)
                if let owner = allServers.first(where: { $0.ports.contains { $0.port == port } }) {
                    let shared = Server.sharedPorts(in: allServers)
                    message += " " + Self.label(owner)
                    record["owner"] = Self.record(owner, host: Network.lanAddress(),
                                                  log: try ManagedRegistry(directory: support).load()[owner.id]?.log,
                                                  cpu: false, sharedPorts: shared, allServers: allServers)
                }
            }
            return format == .text ? CommandOutput(text: message + "\n", exitCode: free ? 0 : 1)
                : try .json(record, exitCode: free ? 0 : 1)
        case .prompts(let query, let target):
            let file = support.appendingPathComponent("prompts.json")
            let now = Date()
            let prompts = PromptLibrary.search(try PromptLibrary.load(from: file), query: query, now: now)
            func record(_ prompt: Prompt, text: String? = nil) -> [String: Any] {
                ["id": prompt.id.uuidString, "title": prompt.displayTitle, "text": text ?? prompt.text,
                 "pinned": prompt.pinned, "score": prompt.score(now: now)]
            }
            if !query.isEmpty, format != .mcp {
                guard let first = prompts.first else { throw CLIError("No matching prompt.") }
                let expanded = try expandPrompt(first.text, target: target)
                if format == .json { return try .json(record(first, text: expanded)) }
                return CommandOutput(text: expanded)
            }
            if format != .text { return try .json(prompts.map { record($0) }) }
            return CommandOutput(text: prompts.map { "\($0.displayTitle)\t\(String(format: "%.2f", $0.score(now: now)))\n" }.joined())
        case .logs(let target, let tail):
            return CommandOutput(text: try logTail(target: target, lines: tail))
        case .probe(let port, let host):
            guard Probe.isLocal(host) else { throw CLIError("Host must be local.", code: 2) }
            guard let page = await Probe.page(host: host, port: port) else { throw CLIError("No HTTP response from \(host) on port \(port).") }
            return try .json(["status": page.status, "title": page.title as Any, "isSecure": page.isSecure])
        case .stop(let target), .restart(let target):
            let server = try Self.resolve(target, servers: scan(true, false))
            if server.isContainerControlled {
                let detail = server.containerName.map { "runs inside container '\($0)'" } ?? "is a container runtime"
                throw CLIError("\(server.title) \(detail). Stop or restart containers with docker or orb instead.")
            }
            let restart = action == .restart(target)
            if restart && server.launch == nil { throw CLIError("No launch command for \(server.title).") }
            if restart, let spec = server.launch {
                let record = try await HeadlessLaunch.restart(spec, server: server, support: support, logs: logs,
                                                              startupWait: startupWait)
                if format != .text {
                    return try .json(["status": "restarted", "id": server.id, "pid": record.pid, "logPath": record.log.path])
                }
                return CommandOutput(text: "Restarted \(server.title) (PID \(record.pid)). Log: \(record.log.path)\n")
            }
            try await HeadlessLaunch.stop(server, support: support)
            if format != .text { return try .json(["status": "stopped", "id": server.id, "rootPid": server.rootPid]) }
            return CommandOutput(text: "Stopped \(Self.label(server)).\n")
        }
    }

    private func expandPrompt(_ text: String, target: String?) throws -> String {
        let tokens = Set(PromptVariables.tokens(in: text))
        let needsServer = !tokens.isDisjoint(with: ["url", "port", "branch", "project"])
        let allServers = needsServer || target != nil ? scan(true, false) : []
        let candidates = allServers.filter { $0.category == .dev }
        let dev = try target.map { try Self.resolve($0, servers: candidates) }
            ?? candidates.max(by: { $0.startDate < $1.startDate })
        let url = dev.flatMap { server in
            server.ports.first.flatMap { server.localURL(for: $0, among: allServers) } ?? server.localURL
        }
        let clip = tokens.contains("clipboard") ? clipboard().flatMap { $0.isEmpty ? nil : $0 } : nil
        let context = PromptContext(
            clipboard: clip,
            url: url?.absoluteString,
            port: dev.map { String($0.primaryPort) },
            branch: dev?.project?.branch,
            project: dev?.project?.name ?? dev?.title
        )
        return PromptVariables.expand(text, context: context)
    }

    static func record(_ server: Server, host: String?, log: URL?, cpu: Bool, sharedPorts: Set<UInt16> = [],
                       allServers: [Server]? = nil) -> [String: Any] {
        let localURL = server.ports.first.flatMap { binding in
            if let allServers {
                return server.localURL(for: binding, among: allServers)
            }
            return server.localURL(for: binding, explicitLoopback: sharedPorts.contains(binding.port))
        } ?? server.localURL
        return ["id": server.id, "primaryPort": server.primaryPort,
         "ports": server.ports.map { ["port": $0.port, "address": $0.address, "isIPv6": $0.isIPv6, "acceptsIPv4": $0.acceptsIPv4] as [String: Any] },
         "title": server.title, "framework": server.framework.name, "category": server.category.rawValue,
         "url": localURL?.absoluteString as Any, "networkURL": server.networkURL(host: host)?.absoluteString as Any,
         "branch": server.project?.branch as Any, "subpath": server.project?.subpath as Any,
         "worktree": server.project?.worktree as Any, "projectRoot": server.project?.root as Any,
         "directory": server.directory as Any, "pid": server.pid, "rootPid": server.rootPid, "command": server.command,
         "launcher": server.launcher as Any, "containerName": server.containerName as Any,
         "uptimeSeconds": max(0, Int(Date().timeIntervalSince(server.startDate))),
         "cpu": cpu ? server.cpu as Any : NSNull(), "memoryBytes": server.memory, "processCount": server.processCount,
         "logPath": log?.path as Any]
    }

    /// The CPU column is there only when `--cpu` measured it, not as a column of dashes.
    static func table(_ servers: [Server], cpu: Bool) -> String {
        guard !servers.isEmpty else { return "No servers running.\n" }
        let header = ["PORT", "NAME", "KIND", "BRANCH", "PID"] + (cpu ? ["CPU"] : []) + ["MEM"]
        let rows = [header] + servers.map { server in
            [String(server.primaryPort), server.title, server.framework.name, server.project?.branch ?? "", String(server.rootPid)]
                // A container's port is held by its runtime, so it has no CPU or memory figure of its own.
                + (cpu ? [server.containerName == nil ? String(format: "%.1f%%", server.cpu) : "—"] : [])
                + [server.containerName == nil ? "\(server.memory / 1_048_576) MB" : "—"]
        }
        let widths = header.indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            // No padding after the last column, so lines do not end in spaces.
            row.enumerated().map { $0.offset == row.count - 1 ? $0.element : $0.element.padding(toLength: widths[$0.offset], withPad: " ", startingAt: 0) }
                .joined(separator: "  ") + "\n"
        }.joined()
    }

    func nextPort(from start: UInt16) throws -> UInt16 {
        for candidate in Int(start)...min(65_535, Int(start) + 1000) where isFree(UInt16(candidate)) {
            return UInt16(candidate)
        }
        throw CLIError("No free port within the search range starting at \(start).")
    }

    private static func label(_ server: Server) -> String { "\(server.title) (port \(server.primaryPort), PID \(server.rootPid))" }

    private static func matching(_ target: String, servers: [Server]) -> [Server] {
        if let number = Int(target) {
            func byPID(_ server: Server) -> Bool {
                server.rootPid == number || server.pid == number || server.listenerPids.contains { $0 == number }
            }
            func byPort(_ server: Server) -> Bool { server.ports.contains { $0.port == number } }
            let matches = servers.filter { byPID($0) || byPort($0) }
            // A port a listed server holds names that server, not an app or system listener `--list` hides on the
            // same port, such as AirPlay Receiver beside a Flask app on 127.0.0.1:5000. A PID still names its process.
            guard matches.contains(where: { $0.category != .other && byPort($0) }) else { return matches }
            return matches.filter { $0.category != .other || byPID($0) }
        }
        guard !target.isEmpty else { return [] }
        func match(_ server: Server) -> NameMatch {
            nameMatch(target, names: [server.title, server.containerName, server.project?.name],
                      paths: [server.project?.folder, server.directory], partOnly: [server.launcher])
        }
        var matches = servers.filter { match($0) != .none }
        // A project name names its server, not a language server or MCP server an editor or agent runs in the same
        // folder, which `--list` hides. A hidden listener is still named by its own name when nothing listed matches.
        if matches.contains(where: { $0.category != .other }) { matches = matches.filter { $0.category != .other } }
        // `web` names the server called web, not also `web-admin`, which only contains it.
        let full = matches.filter { match($0) == .full }
        return full.isEmpty ? matches : full
    }

    /// How a name target matches: `full` when it is a whole name or folder (case aside), such as `web` or `/tmp/web`
    /// for a server in `/tmp/web`, `part` when it is only inside one, such as `web` in `web-admin`.
    enum NameMatch { case none, part, full }

    /// `paths` match in full by the whole path or their last folder. `partOnly` fields, such as the launcher, are not
    /// the server's own name, so they only ever match in part.
    static func nameMatch(_ target: String, names: [String?], paths: [String?], partOnly: [String?] = []) -> NameMatch {
        func same(_ value: String) -> Bool { value.localizedCaseInsensitiveCompare(target) == .orderedSame }
        let names = names.compactMap { $0 }, paths = paths.compactMap { $0 }
        if names.contains(where: same) || paths.contains(where: { same($0) || same(($0 as NSString).lastPathComponent) }) {
            return .full
        }
        return (names + paths + partOnly.compactMap { $0 }).contains { $0.localizedCaseInsensitiveContains(target) } ? .part : .none
    }

    static func resolve(_ target: String, servers: [Server]) throws -> Server {
        let matches = matching(target, servers: servers)
        guard let first = matches.first else { throw CLIError("No running server matches '\(target)'.") }
        guard matches.count == 1 else {
            throw CLIError("Ambiguous target '\(target)':\n" + matches.map(label).joined(separator: "\n"), code: 2)
        }
        return first
    }

    private func logTail(target: String, lines: Int) throws -> String {
        let managed = try ManagedRegistry(directory: support).load()
        // A hidden listener has no log of its own. Left in, one running in a stopped server's folder hid that
        // server's recorded log behind "No recorded log".
        let live = Self.matching(target, servers: scan(true, false)).filter { $0.category != .other || managed[$0.id] != nil }
        if !live.isEmpty {
            let server = try Self.resolve(target, servers: live)
            if let log = managed[server.id]?.log {
                return try Self.tail(log, lines: lines)
            }
        }
        let recents = try RecentServer.loadList(from: support.appendingPathComponent("recents.json"))
        // Logs of servers the target names in full, as `matching` prefers for running ones.
        var fullNames = Set<URL>()
        let matches = recents.filter { entry in
            guard let log = entry.log else { return false }
            // Never return an unrelated stopped server's output just because its old port was reused.
            if let server = live.first { return server.launch?.signature == entry.id }
            if let number = Int(target) { return entry.port == number }
            let match = Self.nameMatch(target, names: [entry.title], paths: [entry.projectFolder, entry.launch.directory])
            if match == .full { fullNames.insert(log) }
            return match != .none
        }
        var candidates: [URL: LogCandidate] = [:]
        for entry in matches {
            if let log = entry.log {
                candidates[log] = LogCandidate(label: "\(entry.title) (port \(entry.port))",
                                               folder: entry.projectFolder ?? entry.launch.directory, ports: [entry.port])
            }
        }
        if live.isEmpty {
            for entry in managed.values {
                let owner = entry.owner
                let matches: Bool
                if let number = Int(target) {
                    matches = number == entry.pid || owner?.ports.contains { $0 == number } == true
                } else {
                    let match = Self.nameMatch(target, names: [owner?.title], paths: [owner?.directory])
                    if match == .full { fullNames.insert(entry.log) }
                    matches = match != .none
                }
                if matches {
                    candidates[entry.log] = LogCandidate(label: "\(owner?.title ?? "Server") (PID \(entry.pid))",
                                                         folder: owner?.directory, ports: Set(owner?.ports ?? []))
                }
            }
        }
        // `logs api` reads the api server's log, not also api-gateway's, whose name only contains it.
        if !fullNames.isEmpty { candidates = candidates.filter { fullNames.contains($0.key) } }
        // Earlier runs of one server, such as a restart that was stopped and a later one that crashed, all match its port
        // and title. They are one server, so read its newest log. Different servers stay the user's choice.
        func modified(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast }
        guard let newest = candidates.max(by: { modified($0.key) < modified($1.key) }) else {
            throw CLIError("No recorded log for '\(target)'.")
        }
        guard candidates.allSatisfy({ $0.key == newest.key || $0.value.isRun(of: newest.value) }) else {
            throw CLIError("Ambiguous log target '\(target)':\n" + candidates.values.map(\.label).sorted().joined(separator: "\n"), code: 2)
        }
        return try Self.tail(newest.key, lines: lines)
    }

    /// A recorded log that `vibekit logs` might mean, with what identifies the server that wrote it.
    private struct LogCandidate {
        let label: String
        let folder: String?
        let ports: Set<UInt16>

        /// Same project folder and a port in common: another run of the same server.
        func isRun(of other: LogCandidate) -> Bool {
            guard let folder, folder == other.folder else { return false }
            return !ports.isDisjoint(with: other.ports)
        }
    }

    /// Work backwards in blocks until the requested suffix is complete, even for a very large log. It reads at most
    /// `maxBytes`, so a log with few line breaks cannot pull the whole file into memory. A line cut short starts with "…".
    static func tail(_ url: URL, lines: Int, maxBytes: Int = 1 << 20) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard lines > 0, maxBytes > 0 else { return "" }
        var offset = try handle.seekToEnd()
        var blocks: [Data] = []
        var breaks = 0
        var read = 0
        while offset > 0, breaks <= lines, read < maxBytes {
            let length = Int(min(offset, UInt64(min(16 * 1024, maxBytes - read))))
            offset -= UInt64(length)
            try handle.seek(toOffset: offset)
            let block = try handle.read(upToCount: length) ?? Data()
            breaks += block.filter { $0 == 10 }.count
            read += length
            blocks.append(block)
        }
        var data = Data()
        for block in blocks.reversed() { data.append(block) }
        guard !data.isEmpty else { return "" }
        let endsInNewline = data.last == 10
        if endsInNewline { data.removeLast() }
        let segments = data.split(separator: 10, omittingEmptySubsequences: false)
        let suffix = segments.suffix(lines).joined(separator: [10])
        // Stopped by the budget before the start of the file, and the oldest line kept is the one cut short.
        let clipped = offset > 0 && segments.count <= lines
        let raw = (clipped ? "…" : "") + String(decoding: Data(suffix), as: UTF8.self) + (endsInNewline ? "\n" : "")
        var plain = ANSI.parse(raw).map(\.text).joined()
        if !endsInNewline, plain.hasSuffix("\n") { plain.removeLast() }
        return plain
    }
}
