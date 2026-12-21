import Foundation
import XCTest
@testable import VibeKit
import VibeKitCore

final class CLIMCPTests: XCTestCase {
    typealias Object = [String: Any]

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vk-cli-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func server(_ name: String = "Project", pid: Int32 = 40, port: UInt16 = 5000) -> Server {
        Server(id: "\(pid)-0", pid: pid + 1, rootPid: pid, listenerPids: [pid + 1, pid + 2],
               startDate: Date(timeIntervalSince1970: 0), ports: [
                PortBinding(port: port, address: "0.0.0.0", isIPv6: false),
                PortBinding(port: port + 1, address: "::1", isIPv6: true)
               ], framework: .vite, project: Project(name: name, root: "/tmp/\(name)", subpath: nil, branch: "main", worktree: nil),
               processName: "node", executable: "/bin/node", command: "vite", directory: "/tmp/\(name)", launch: nil)
    }

    func testArguments() throws {
        XCTAssertEqual(try CLIArguments.parse([]), .app)
        XCTAssertEqual(try CLIArguments.parse(["--list", "--all"]), .action(.list(all: true, cpu: false), json: false))
        XCTAssertEqual(try CLIArguments.parse(["--list", "--json", "--cpu"]), .action(.list(all: false, cpu: true), json: true))
        XCTAssertEqual(try CLIArguments.parse(["--port", "80"]), .action(.port(80, next: false), json: false))
        XCTAssertEqual(try CLIArguments.parse(["port", "--next", "65535", "--json"]), .action(.port(65535, next: true), json: true))
        XCTAssertEqual(try CLIArguments.parse(["--toggle", "prompts", "--query", "a b"]), .toggle(tab: "prompts", query: "a b"))
        XCTAssertEqual(try CLIArguments.parse(["--toggle", "--query", "vite"]), .toggle(tab: nil, query: "vite"))
        XCTAssertEqual(try CLIArguments.parse(["--mcp", "--allow-control"]), .mcp(allowControl: true))
        XCTAssertEqual(try CLIArguments.parse(["--bench", "2", "--open"]), .bench(seconds: 2, open: true))
        XCTAssertEqual(try CLIArguments.parse(["--snapshot", "out.png", "--demo", "--query", "vite"]), .snapshot("out.png"))
        XCTAssertEqual(try CLIArguments.parse(["logs", "target"]), .action(.logs("target", tail: 50), json: false))
        XCTAssertEqual(try CLIArguments.parse(["prompt", "two", "words", "--json"]), .action(.prompts("two words"), json: true))
        for args in [["port", "0"], ["port", "65536"], ["port", "--next"], ["stop", ""], ["restart"],
                     ["--toggle", "--query"], ["logs", "name", "--tail", "-1"], ["--mcp", "--allow-controll"]] {
            XCTAssertThrowsError(try CLIArguments.parse(args)) { XCTAssertEqual(($0 as? CLIError)?.code, 2) }
        }
    }

    func testResolutionAndPortPIDCollision() throws {
        let first = server(), second = server("Project Two", pid: 5000, port: 8000)
        let both = [first, second]
        for target in ["41", "42", "40"] { XCTAssertEqual(try ListCommand.resolve(target, servers: both), first) }
        XCTAssertEqual(try ListCommand.resolve("two", servers: both), second)
        // `project` names the first in full, so a part that both names contain is the ambiguous name.
        XCTAssertEqual(try ListCommand.resolve("project", servers: both), first)
        for target in ["proj", "5000", "5001"] {
            XCTAssertThrowsError(try ListCommand.resolve(target, servers: both)) {
                XCTAssertEqual(($0 as? CLIError)?.code, 2)
                XCTAssertTrue($0.localizedDescription.contains("PID 40"))
                XCTAssertTrue($0.localizedDescription.contains("PID 5000"))
            }
        }
        XCTAssertThrowsError(try ListCommand.resolve("missing", servers: both))
    }

    func testJSONFieldsAndManagedLogTail() async throws {
        let dir = try temporaryDirectory(), fixture = server(), file = dir.appendingPathComponent("output.log")
        let text = String(repeating: "old line\n", count: 9000) + "old\rfinal\r\n\u{1b}[32mgreen\u{1b}[0m\n\n"
        try Data(text.utf8).write(to: file)
        try ManagedRegistry(directory: dir).update {
            $0[fixture.id] = ManagedProcess(pid: fixture.rootPid, started: fixture.startDate, log: file)
        }
        let service = ListCommand(support: dir, scan: { _, _ in [fixture] })
        let result = try await service.run(.list(all: true, cpu: false), format: .json)
        let array = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [Object])
        let row = try XCTUnwrap(array.first)
        XCTAssertEqual(Set(row.keys), Set("id primaryPort ports title framework category url networkURL branch subpath worktree projectRoot directory pid rootPid command launcher containerName uptimeSeconds cpu memoryBytes processCount logPath workspaces directoryMissing".split(separator: " ").map(String.init)))
        XCTAssertEqual(row["workspaces"] as? [String], [])
        XCTAssertEqual(row["directoryMissing"] as? Bool, !fixture.directoryExists)
        XCTAssertTrue(row["cpu"] is NSNull)
        XCTAssertTrue(row["worktree"] is NSNull)
        XCTAssertTrue(row["launcher"] is NSNull)
        XCTAssertTrue(row["containerName"] is NSNull)
        XCTAssertEqual(row["logPath"] as? String, file.path)
        XCTAssertEqual((row["ports"] as? [Object])?.last?["isIPv6"] as? Bool, true)
        let output = try await service.run(.logs("5001", tail: 3), format: .text)
        XCTAssertEqual(output.text, "final\ngreen\n\n")
        XCTAssertEqual(try ListCommand.tail(file, lines: 0), "")
        try Data("before\n🦊 tail".utf8).write(to: file)
        XCTAssertEqual(try ListCommand.tail(file, lines: 1), "🦊 tail")
        let entry = RecentServer(title: "Past project", frameworkName: "Vite", frameworkColor: nil, port: 7000, branch: nil,
                                 launch: LaunchSpec(executable: "vite", arguments: ["vite"], directory: "/tmp/past", viaShell: false,
                                                    environment: nil), stoppedAt: Date(), log: file)
        try JSONEncoder().encode([entry]).write(to: dir.appendingPathComponent("recents.json"))
        let recent = try await service.run(.logs("past", tail: 1), format: .text)
        XCTAssertEqual(recent.text, "🦊 tail")
    }

    /// recents.json written by another version (an unknown stop reason) or left empty must not block `vibekit logs`.
    /// Entries that still decode are used, and a stopped headless server's log is still found in the registry.
    func testLogsSurviveARecentsFileThatDoesNotFullyDecode() async throws {
        let dir = try temporaryDirectory(), file = dir.appendingPathComponent("past.log")
        try Data("first\nlast\n".utf8).write(to: file)
        let good = RecentServer(title: "Past project", frameworkName: "Vite", frameworkColor: nil, port: 7000, branch: nil,
                                launch: LaunchSpec(executable: "vite", arguments: ["vite"], directory: "/tmp/past", viaShell: false,
                                                   environment: nil), stoppedAt: Date(), log: file)
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode([good, good])) as? [Object])
        entries[1]["reason"] = ["timedOut": [:] as Object]
        entries[1]["title"] = "Newer project"
        try JSONSerialization.data(withJSONObject: entries).write(to: dir.appendingPathComponent("recents.json"))
        let offline = ListCommand(support: dir, logs: dir, scan: { _, _ in [] })
        let mixed = try await offline.run(.logs("past", tail: 1), format: .text)
        XCTAssertEqual(mixed.text, "last\n")

        try Data().write(to: dir.appendingPathComponent("recents.json"))
        let headless = dir.appendingPathComponent("headless.log")
        try Data("headless\n".utf8).write(to: headless)
        try ManagedRegistry(directory: dir).update {
            $0["9-0"] = ManagedProcess(pid: 9, started: Date(), log: headless,
                                       owner: .init(title: "Worker", ports: [7100], directory: "/tmp/worker"))
        }
        let empty = try await offline.run(.logs("7100", tail: 1), format: .text)
        XCTAssertEqual(empty.text, "headless\n")
    }

    /// A log with no newline, such as a minified bundle dumped to stdout, stops at a byte budget instead of
    /// reading the whole file for one line.
    func testALogTailStopsAtItsByteBudget() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vk-tail-\(UUID()).log")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(("start" + String(repeating: "x", count: 4096) + "end").utf8).write(to: file)
        let clipped = try ListCommand.tail(file, lines: 1, maxBytes: 100)
        XCTAssertTrue(clipped.hasPrefix("…"))
        XCTAssertTrue(clipped.hasSuffix("xend"))
        XCTAssertLessThanOrEqual(clipped.utf8.count, 104)
        // Within the budget nothing is marked.
        XCTAssertEqual(try ListCommand.tail(file, lines: 1, maxBytes: 1 << 20).count, 4104)
    }

    func testPortRangeAndOwner() async throws {
        let dir = try temporaryDirectory(), fixture = server()
        let service = ListCommand(support: dir, scan: { _, _ in [fixture] }, isFree: { $0 == 65535 })
        XCTAssertEqual(try service.nextPort(from: 65534), 65535)
        XCTAssertEqual(try service.nextPort(from: 65535), 65535)
        XCTAssertThrowsError(try service.nextPort(from: 64534))
        XCTAssertEqual(try service.nextPort(from: 64535), 65535)
        let taken = try await service.run(.port(5001, next: false), format: .json)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(taken.text.utf8)) as? Object)
        XCTAssertEqual(taken.exitCode, 1)
        XCTAssertEqual(object["free"] as? Bool, false)
        XCTAssertEqual((object["owner"] as? Object)?["id"] as? String, fixture.id)
    }

    private func rpc(_ server: MCPServer, _ method: String, params: Object = [:]) async throws -> Object {
        let request = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": "test", "method": method, "params": params])
        let reply = await server.handleRequest(request)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply)) as? Object)
        XCTAssertEqual(obj["id"] as? String, "test")
        return obj
    }

    private func content(_ result: Object) throws -> String {
        try XCTUnwrap(((result["result"] as? Object)?["content"] as? [Object])?.first?["text"] as? String)
    }

    func testMCPHandshakeToolsAndPermissions() async throws {
        let readOnly = MCPServer { _ in XCTFail("Unexpected tool invocation"); return CommandOutput(text: "") }
        let rw = MCPServer(allowControl: true) { action in
            XCTAssertEqual(action, .restart("demo"))
            return CommandOutput(text: "started")
        }
        let initReply = try await rpc(readOnly, "initialize", params: ["protocolVersion": "2025-03-26"])
        XCTAssertEqual((initReply["result"] as? Object)?["protocolVersion"] as? String, "2025-03-26")
        let initialized = await readOnly.handleRequest(Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8))
        XCTAssertNil(initialized)
        let ping = try await rpc(readOnly, "ping")
        XCTAssertTrue(ping["result"] is Object)
        let names: Set<String> = ["list_servers", "check_port", "probe_server", "read_server_logs", "list_prompts"]
        for server in [readOnly, rw] {
            let result = try await rpc(server, "tools/list")
            let tools = try XCTUnwrap((result["result"] as? Object)?["tools"] as? [Object])
            XCTAssertEqual(Set(tools.compactMap { $0["name"] as? String }), server.allowControl ? names.union(["stop_server", "restart_server"]) : names)
            let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { tool -> (String, String)? in
                guard let name = tool["name"] as? String, let desc = tool["description"] as? String else { return nil }
                return (name, desc)
            })
            XCTAssertTrue(byName["list_servers"]?.contains("127.0.0.1") == true)
            XCTAssertTrue(byName["probe_server"]?.contains("127.0.0.1") == true)
        }
        for name in ["stop_server", "restart_server"] {
            let result = try await rpc(readOnly, "tools/call", params: ["name": name, "arguments": ["target": "demo"]])
            XCTAssertTrue(((result["error"] as? Object)?["message"] as? String)?.contains("--allow-control") == true)
        }
        let restart = try await rpc(rw, "tools/call", params: ["name": "restart_server", "arguments": ["target": "demo"]])
        XCTAssertEqual(try content(restart), "started")
    }

    /// An agent decides what to call, and a client decides what needs a person's approval, from what the tools say
    /// about themselves: a title, whether they only read, and what each argument means.
    func testMCPToolsSayWhatTheyDoAndWhatTheirArgumentsMean() async throws {
        let readOnly = MCPServer { _ in XCTFail("Unexpected tool invocation"); return CommandOutput(text: "") }
        let rw = MCPServer(allowControl: true) { _ in XCTFail("Unexpected tool invocation"); return CommandOutput(text: "") }

        let listed = try await rpc(rw, "tools/list")
        let tools = try XCTUnwrap((listed["result"] as? Object)?["tools"] as? [Object])
        XCTAssertEqual(tools.count, 7)
        for tool in tools {
            let name = try XCTUnwrap(tool["name"] as? String)
            let control = name == "stop_server" || name == "restart_server"
            let title = try XCTUnwrap(tool["title"] as? String, name)
            XCTAssertFalse(title.isEmpty || title.contains("_"), name)
            let annotations = try XCTUnwrap(tool["annotations"] as? Object, name)
            XCTAssertEqual(annotations["title"] as? String, title, name)
            XCTAssertEqual(annotations["readOnlyHint"] as? Bool, !control, name)
            XCTAssertEqual(annotations["openWorldHint"] as? Bool, false, name)
            // Only the tools that end a server's processes are marked, so a client confirms those and no others.
            XCTAssertEqual(annotations["destructiveHint"] as? Bool, control ? true : nil, name)
            XCTAssertEqual(annotations["idempotentHint"] as? Bool, control ? false : nil, name)
            let properties = try XCTUnwrap((tool["inputSchema"] as? Object)?["properties"] as? [String: Object], name)
            XCTAssertFalse(properties.isEmpty, name)
            for (argument, schema) in properties {
                XCTAssertGreaterThan((schema["description"] as? String ?? "").count, 20, "\(name).\(argument)")
                XCTAssertNotNil(schema["type"], "\(name).\(argument)")
            }
        }
        let byName = Dictionary(uniqueKeysWithValues: tools.compactMap { tool in (tool["name"] as? String).map { ($0, tool) } })
        func describes(_ tool: String, _ argument: String) -> String? {
            (((byName[tool]?["inputSchema"] as? Object)?["properties"] as? [String: Object])?[argument])?["description"] as? String
        }
        // One argument name means different things to different tools.
        XCTAssertNotEqual(describes("check_port", "port"), describes("probe_server", "port"))
        XCTAssertNotEqual(describes("read_server_logs", "target"), describes("stop_server", "target"))
        XCTAssertEqual(describes("stop_server", "target"), describes("restart_server", "target"))
        // The limits a client validates against are still there beside the description.
        let port = try XCTUnwrap(((byName["check_port"]?["inputSchema"] as? Object)?["properties"] as? [String: Object])?["port"])
        XCTAssertEqual(port["minimum"] as? Int, 1)
        XCTAssertEqual(port["maximum"] as? Int, 65535)

        for server in [readOnly, rw] {
            let reply = try await rpc(server, "initialize", params: ["protocolVersion": "2025-11-25"])
            let result = try XCTUnwrap(reply["result"] as? Object)
            XCTAssertEqual((result["serverInfo"] as? Object)?["name"] as? String, "VibeKit")
            XCTAssertEqual((result["serverInfo"] as? Object)?["title"] as? String, "Vibe Kit")
            let instructions = try XCTUnwrap(result["instructions"] as? String)
            for tool in ["list_servers", "check_port", "probe_server", "read_server_logs"] {
                XCTAssertTrue(instructions.contains(tool), tool)
            }
            // A read-only connection says how to get the control tools, and one that has them does not.
            XCTAssertEqual(instructions.contains("--allow-control"), !server.allowControl)
            XCTAssertFalse(instructions.contains("\n"), "one paragraph")
        }
    }

    func testMCPPortAndPromptTools() async throws {
        let dir = try temporaryDirectory()
        let prompts = [Prompt(title: "Write review", text: "the exact\nbody", pinned: true), Prompt(title: "Greeting", text: "hello")]
        try PromptLibrary.save(prompts, to: dir.appendingPathComponent("prompts.json"))
        let service = ListCommand(support: dir, isFree: { $0 >= 59003 })
        let mcp = MCPServer { try await service.run($0, format: .mcp) }
        let result = try await rpc(mcp, "tools/call", params: ["name": "check_port", "arguments": ["port": 59000, "next_free": true]])
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(content(result).utf8)) as? [String: Int], ["startPort": 59000, "port": 59003])
        let match = try await rpc(mcp, "tools/call", params: ["name": "list_prompts", "arguments": ["query": "review"]])
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content(match).utf8)) as? [Object])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["text"] as? String, prompts[0].text)
        let raw = try await service.run(.prompts("review"), format: .text)
        XCTAssertEqual(raw.text, prompts[0].text)
    }

    /// Protocol 2025-03-26, which `initialize` accepts, has clients send JSON-RPC batches.
    func testMCPAnswersBatches() async throws {
        let server = MCPServer { _ in CommandOutput(text: "ran") }
        func send(_ json: String) async throws -> Any? {
            guard let reply = await server.handleRequest(Data(json.utf8)) else { return nil }
            return try JSONSerialization.jsonObject(with: reply)
        }
        let batch = try await send("""
            [{"jsonrpc":"2.0","id":2,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"},\
            {"jsonrpc":"2.0","id":"three","method":"no/method"},7,\
            {"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"list_servers"}}]
            """)
        let replies = try XCTUnwrap(batch as? [Object])
        // One reply per request, in order. The notification gets none, and the bare 7 is an invalid request.
        XCTAssertEqual(replies.count, 4)
        XCTAssertEqual(replies[0]["id"] as? Int, 2)
        XCTAssertTrue(replies[0]["result"] is Object)
        XCTAssertEqual(replies[1]["id"] as? String, "three")
        XCTAssertEqual((replies[1]["error"] as? Object)?["code"] as? Int, -32601)
        XCTAssertTrue(replies[2]["id"] is NSNull)
        XCTAssertEqual((replies[2]["error"] as? Object)?["code"] as? Int, -32600)
        XCTAssertEqual(try content(replies[3]), "ran")

        let silent = try await send(#"[{"jsonrpc":"2.0","method":"notifications/initialized"},{"jsonrpc":"2.0","method":"notifications/cancelled"}]"#)
        XCTAssertNil(silent, "A batch of notifications alone gets no reply")
        let emptyBatch = try await send("[]")
        let empty = try XCTUnwrap(emptyBatch as? Object)
        XCTAssertEqual((empty["error"] as? Object)?["code"] as? Int, -32600)
    }

    /// The ID is only echoed back, so one past Int.max is as good as any other whole number.
    func testMCPEchoesAnyWholeNumberID() async throws {
        let server = MCPServer { _ in CommandOutput(text: "") }
        for id in ["9223372036854775808", "18446744073709551615", "-9223372036854775808", "0"] {
            let sent = await server.handleRequest(Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"ping"}"#.utf8))
            let reply = try XCTUnwrap(sent)
            let text = String(decoding: reply, as: UTF8.self)
            XCTAssertTrue(text.contains(#""id":\#(id)"#) && text.contains(#""result""#), text)
        }
        for id in ["true", "1.5", "null", "[1]"] {
            let sent = await server.handleRequest(Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"ping"}"#.utf8))
            let reply = try XCTUnwrap(sent)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? Object)
            XCTAssertEqual((object["error"] as? Object)?["code"] as? Int, -32600, id)
        }
    }

    func testBenchRejectsADurationItCannotRead() {
        XCTAssertEqual(try CLIArguments.parse(["--bench"]), .bench(seconds: 40, open: false))
        XCTAssertEqual(try CLIArguments.parse(["--bench", "--open"]), .bench(seconds: 40, open: true))
        for args in [["--bench", "oops"], ["--bench", "-h"], ["--bench", "0"], ["--bench", "99999999999999999999"], ["--bench", "2", "3"]] {
            XCTAssertThrowsError(try CLIArguments.parse(args), "\(args)") { XCTAssertEqual(($0 as? CLIError)?.code, 2) }
        }
    }

    /// `--list` used to print a CPU column of dashes unless `--cpu` measured it, and "0 MB" for containers.
    func testTheListTableShowsOnlyWhatWasMeasured() {
        var vite = server("shop", pid: 40, port: 5173)
        vite.cpu = 12.34
        vite.memory = 200 * 1_048_576
        let container = Server(id: "container-1", pid: 9, rootPid: 9, listenerPids: [9], startDate: Date(timeIntervalSince1970: 0),
                               ports: [PortBinding(port: 5432, address: "0.0.0.0", isIPv6: false)], framework: .postgres, project: nil,
                               processName: "db-1", executable: "/Applications/OrbStack.app/Contents/MacOS/OrbStack",
                               command: "postgres:17", directory: nil, launch: nil, launcher: "OrbStack", containerName: "db-1")
        XCTAssertEqual(ListCommand.table([vite, container], cpu: false), """
            PORT  NAME        KIND        BRANCH  PID  MEM
            5173  shop        Vite        main    40   200 MB
            5432  PostgreSQL  PostgreSQL          9    —

            """)
        XCTAssertEqual(ListCommand.table([vite, container], cpu: true), """
            PORT  NAME        KIND        BRANCH  PID  CPU    MEM
            5173  shop        Vite        main    40   12.3%  200 MB
            5432  PostgreSQL  PostgreSQL          9    —      —

            """)
        XCTAssertEqual(ListCommand.table([], cpu: false), "No servers running.\n")
    }

    func testReadoutsRoundToWhatTheyShow() {
        XCTAssertEqual(Format.cpu(9.94), "9.9%")
        XCTAssertEqual(Format.cpu(9.96), "10%", "Not 10.0%, which is wider than the 10% above it")
        XCTAssertEqual(Format.cpu(10.4), "10%")
        XCTAssertEqual(Format.cpu(0.04), "0%")
        XCTAssertEqual(Format.memory(1023 * 1_048_576), "1023 MB")
        XCTAssertEqual(Format.memory(1023 * 1_048_576 + 700_000), "1.0 GB", "Not 1024 MB")
        XCTAssertEqual(Format.memory(1536 * 1_048_576), "1.5 GB")
    }

    func testMCPRejectsMalformedRequestsAndTypes() async throws {
        let server = MCPServer { _ in XCTFail("Invalid call ran a tool"); return CommandOutput(text: "") }
        let invalid = await server.handleRequest(Data("{".utf8))
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(invalid)) as? Object)
        XCTAssertEqual((reply["error"] as? Object)?["code"] as? Int, -32700)
        let missing = try await rpc(server, "no/method")
        XCTAssertEqual((missing["error"] as? Object)?["code"] as? Int, -32601)
        for args: Object in [["port": true], ["port": 0], ["port": "80"], ["port": 80.5], ["port": 80, "next_free": 1], ["port": 80, "extra": true]] {
            let result = try await rpc(server, "tools/call", params: ["name": "check_port", "arguments": args])
            XCTAssertEqual((result["error"] as? Object)?["code"] as? Int, -32602)
        }
        let unknown = MCPServer { _ in throw CLIError("No recorded log") }
        let result = try await rpc(unknown, "tools/call", params: ["name": "read_server_logs", "arguments": ["target": "demo"]])
        XCTAssertEqual((result["result"] as? Object)?["isError"] as? Bool, true)
    }

    func testInstallerOwnsOnlyItsOwnLink() throws {
        let dir = try temporaryDirectory(), binary = dir.appendingPathComponent("VibeKit")
        try Data("binary".utf8).write(to: binary)
        let bin = dir.appendingPathComponent("bin"), link = bin.appendingPathComponent("vibekit")
        let installer = CLIInstaller(executable: binary, directory: bin)
        XCTAssertEqual(installer.status(), .notInstalled)
        XCTAssertEqual(try installer.install(), .installed(link))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), binary.path)
        XCTAssertEqual(try installer.install(), .installed(link))
        XCTAssertEqual(try installer.uninstall(), .notInstalled)
        try Data("preserve".utf8).write(to: link)
        XCTAssertEqual(try installer.install(), .conflict(link))
        XCTAssertEqual(try installer.uninstall(), .conflict(link))
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "preserve")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "../missing")
        XCTAssertEqual(try installer.install(), .conflict(link))
        XCTAssertEqual(try installer.uninstall(), .conflict(link))
    }

    /// The app was moved (out of Downloads, off the disk image, out of a translocated copy) after the link was made.
    /// The link now points at nothing, and Install must point it at this copy instead of calling it another tool's.
    func testInstallerRepairsItsLinkAfterTheAppMoves() throws {
        let dir = try temporaryDirectory()
        let macOS = dir.appendingPathComponent("Applications/Vibe Kit.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let binary = macOS.appendingPathComponent("VibeKit")
        try Data("binary".utf8).write(to: binary)
        let bin = dir.appendingPathComponent("bin", isDirectory: true), link = bin.appendingPathComponent("vibekit")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let moved = dir.appendingPathComponent("Downloads/Vibe Kit.app/Contents/MacOS/VibeKit")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: moved.path)

        let installer = CLIInstaller(executable: binary, directory: bin)
        XCTAssertEqual(try installer.install(), .installed(link))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), binary.resolvingSymlinksInPath().path)
        XCTAssertEqual(installer.status(), .installed(link))
    }

    func testInstallerTellsAStaleLinkFromAnotherToolsLink() throws {
        let dir = try temporaryDirectory()
        let macOS = dir.appendingPathComponent("Applications/Vibe Kit.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let binary = macOS.appendingPathComponent("VibeKit")
        try Data("binary".utf8).write(to: binary)
        let bin = dir.appendingPathComponent("bin", isDirectory: true), link = bin.appendingPathComponent("vibekit")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let installer = CLIInstaller(executable: binary, directory: bin)
        func point(at target: String) throws {
            try? FileManager.default.removeItem(at: link)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        }

        // A relative link to a copy that is gone is stale too. Remove takes it away; nothing else is touched.
        try point(at: "../Volumes/Vibe Kit/Vibe Kit.app/Contents/MacOS/VibeKit")
        XCTAssertEqual(installer.status(), .stale(link))
        XCTAssertEqual(try installer.uninstall(), .notInstalled)
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))

        // At launch, only a copy running from where it is installed repairs the link.
        try point(at: dir.appendingPathComponent("Old/Vibe Kit.app/Contents/MacOS/VibeKit").path)
        XCTAssertNil(installer.repairIfStale(bundlePath: "/Volumes/Vibe Kit/Vibe Kit.app"))
        XCTAssertNil(installer.repairIfStale(bundlePath: "/private/var/folders/x/AppTranslocation/1/d/Vibe Kit.app"))
        XCTAssertEqual(installer.status(), .stale(link))
        XCTAssertEqual(installer.repairIfStale(bundlePath: "/Applications/Vibe Kit.app"), .installed(link))
        XCTAssertNil(installer.repairIfStale(bundlePath: "/Applications/Vibe Kit.app"))

        // Still another tool's: a dangling link to some other program, and a link to another copy that exists.
        for target in ["../missing", dir.appendingPathComponent("Old/Other.app/Contents/MacOS/Other").path,
                       dir.appendingPathComponent("Old/VibeKit").path] {
            try point(at: target)
            XCTAssertEqual(installer.status(), .conflict(link), target)
            XCTAssertEqual(try installer.install(), .conflict(link), target)
            XCTAssertNil(installer.repairIfStale(bundlePath: "/Applications/Vibe Kit.app"), target)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target)
        }
        let other = dir.appendingPathComponent("Dev/Vibe Kit.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("dev build".utf8).write(to: other.appendingPathComponent("VibeKit"))
        try point(at: other.appendingPathComponent("VibeKit").path)
        XCTAssertEqual(installer.status(), .conflict(link))
        XCTAssertEqual(try installer.install(), .conflict(link))
    }

    func testInstallerGuardsUninstalledReleaseBundles() {
        XCTAssertTrue(CLIInstaller.canInstall(bundlePath: "/Applications/Vibe Kit.app", isDebugBuild: false))
        XCTAssertTrue(CLIInstaller.canInstall(bundlePath: "/Users/me/Applications/Vibe Kit.app", isDebugBuild: false))
        XCTAssertFalse(CLIInstaller.canInstall(bundlePath: "/Volumes/Vibe Kit/Vibe Kit.app", isDebugBuild: false))
        XCTAssertFalse(CLIInstaller.canInstall(bundlePath: "/private/var/folders/x/T/AppTranslocation/1/d/Vibe Kit.app", isDebugBuild: false))
        XCTAssertFalse(CLIInstaller.canInstall(bundlePath: "/Users/me/vibekit/.build/release", isDebugBuild: false))
        XCTAssertTrue(CLIInstaller.canInstall(bundlePath: "/Users/me/vibekit/.build/debug", isDebugBuild: true))
    }

    func testInstallerDetectsDirectoryInShellPathAndBuildsSetupCommand() throws {
        let dir = try temporaryDirectory()
        let bin = dir.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let home = dir.path

        XCTAssertTrue(CLIInstaller.isDirectoryInPath(bin, environment: ["PATH=/usr/bin:\(bin.path):/bin"], home: home))
        XCTAssertTrue(CLIInstaller.isDirectoryInPath(bin, environment: ["PATH=/usr/bin:\(bin.path)/"], home: home))
        XCTAssertTrue(CLIInstaller.isDirectoryInPath(bin, environment: ["PATH=~/.local/bin:/usr/bin"], home: home))
        XCTAssertFalse(CLIInstaller.isDirectoryInPath(bin, environment: ["PATH=/usr/bin:/bin:/opt/homebrew/bin"], home: home))
        XCTAssertFalse(CLIInstaller.isDirectoryInPath(URL(fileURLWithPath: "/bin"), environment: ["PATH=bin:/usr/bin"], home: home))
        XCTAssertFalse(CLIInstaller.isDirectoryInPath(bin, environment: ["HOME=\(home)"], home: home))

        XCTAssertEqual(
            CLIInstaller.pathSetupCommand(for: bin, shell: "/bin/zsh", home: home),
            #"echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc"#
        )
        XCTAssertEqual(
            CLIInstaller.pathSetupCommand(for: bin, shell: "/bin/bash", home: home),
            #"echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.bash_profile"#
        )
        XCTAssertEqual(
            CLIInstaller.pathSetupCommand(for: bin, shell: "/opt/homebrew/bin/fish", home: home),
            #"fish_add_path "$HOME/.local/bin""#
        )
        XCTAssertEqual(
            CLIInstaller.pathSetupCommand(for: URL(fileURLWithPath: "/usr/local/bin"), shell: "/bin/zsh", home: home),
            #"echo 'export PATH="/usr/local/bin:$PATH"' >> ~/.zshrc"#
        )
        let tricky = dir.appendingPathComponent("a'b\"c$d", isDirectory: true)
        XCTAssertEqual(
            CLIInstaller.pathSetupCommand(for: tricky, shell: "/bin/zsh", home: home),
            #"echo 'export PATH="$HOME/a'\''b\"c\$d:$PATH"' >> ~/.zshrc"#
        )
    }

    func testSymlinkVersionResolvesEnclosingAppBundle() throws {
        let dir = try temporaryDirectory()
        let app = dir.appendingPathComponent("Vibe Kit.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let binary = macOS.appendingPathComponent("VibeKit")
        try Data("bin".utf8).write(to: binary)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>dev.vibekit.VibeKit</string>
            <key>CFBundleShortVersionString</key><string>9.8.7</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let bin = dir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("vibekit")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: binary.path)

        XCTAssertEqual(CLIArguments.enclosingAppBundleURL(executableURL: link)?.standardizedFileURL,
                       app.standardizedFileURL.resolvingSymlinksInPath())
        XCTAssertEqual(CLIArguments.versionString(executableURL: link), "9.8.7")
    }

    func testContainerStopIsRefusedAndPromptExpandsVariables() async throws {
        let dir = try temporaryDirectory()
        let container = Server(id: "container-abc123", pid: 900, rootPid: 900, listenerPids: [900],
                               startDate: Date(timeIntervalSince1970: 0),
                               ports: [PortBinding(port: 5432, address: "0.0.0.0", isIPv6: false)],
                               framework: .postgres, project: nil, processName: "shop-db-1",
                               executable: "/Applications/OrbStack.app/Contents/MacOS/OrbStack",
                               command: "postgres:16-alpine", directory: nil, launch: nil,
                               launcher: "OrbStack", containerName: "shop-db-1")
        let dev = server("Shop", pid: 100, port: 3000)
        try PromptLibrary.save([
            Prompt(title: "Debug server", text: "Check {{url}} on {{branch}} ({{project}}:{{port}}) clip={{clipboard}} {{unknown}}")
        ], to: dir.appendingPathComponent("prompts.json"))

        let service = ListCommand(support: dir, scan: { _, _ in [container, dev] }, clipboard: { "trace-42" })
        do {
            _ = try await service.run(.stop("5432"), format: .text)
            XCTFail("Expected stopping a container row to fail")
        } catch let error as CLIError {
            XCTAssertTrue(error.localizedDescription.contains("shop-db-1"))
        }

        let expanded = try await service.run(.prompts("debug"), format: .text)
        XCTAssertEqual(expanded.text, "Check http://localhost:3000 on main (Shop:3000) clip=trace-42 {{unknown}}")

        // MCP list_prompts returns raw templates without touching clipboard.
        let mcp = MCPServer { try await service.run($0, format: .mcp) }
        let listed = try await rpc(mcp, "tools/call", params: ["name": "list_prompts", "arguments": ["query": "debug"]])
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(content(listed).utf8)) as? [Object])
        XCTAssertEqual(rows.first?["text"] as? String, "Check {{url}} on {{branch}} ({{project}}:{{port}}) clip={{clipboard}} {{unknown}}")

        // Raw Docker/OrbStack runtime rows (before container resolution or on socket timeout) are also protected.
        let rawRuntime = Server(id: "orb-900", pid: 900, rootPid: 900, listenerPids: [900],
                                startDate: Date(timeIntervalSince1970: 0),
                                ports: [PortBinding(port: 5432, address: "0.0.0.0", isIPv6: false)],
                                framework: .orbstack, project: nil, processName: "OrbStack Helper",
                                executable: "/Applications/OrbStack.app/Contents/MacOS/OrbStack Helper",
                                command: "OrbStack Helper", directory: nil, launch: nil)
        let rawService = ListCommand(support: dir, scan: { _, _ in [rawRuntime] })
        do {
            _ = try await rawService.run(.stop("5432"), format: .text)
            XCTFail("Expected stopping a container runtime row to fail")
        } catch let error as CLIError {
            XCTAssertTrue(error.localizedDescription.contains("container runtime"))
        }

        // MCP probe_server refuses remote hosts before connecting.
        for remote in ["example.com", "127.evil.com", "169.254.169.254"] {
            let reply = try await rpc(mcp, "tools/call", params: ["name": "probe_server", "arguments": ["port": 80, "host": remote]])
            XCTAssertEqual((reply["error"] as? Object)?["code"] as? Int, -32602, remote)
        }

        // Shared IPv4/IPv6 port emits explicit loopback URLs in JSON list and prompt expansion.
        let v4 = Server(id: "100-0", pid: 100, rootPid: 100, listenerPids: [100],
                        startDate: Date(timeIntervalSince1970: 10),
                        ports: [PortBinding(port: 3000, address: "127.0.0.1", isIPv6: false)],
                        framework: .vite, project: Project(name: "V4", root: "/tmp/v4", subpath: nil, branch: "main", worktree: nil),
                        processName: "node", executable: "/bin/node", command: "vite", directory: "/tmp/v4", launch: nil)
        let v6 = Server(id: "200-0", pid: 200, rootPid: 200, listenerPids: [200],
                        startDate: Date(timeIntervalSince1970: 20),
                        ports: [PortBinding(port: 3000, address: "::1", isIPv6: true)],
                        framework: .vite, project: Project(name: "V6", root: "/tmp/v6", subpath: nil, branch: "feat", worktree: nil),
                        processName: "node", executable: "/bin/node", command: "vite", directory: "/tmp/v6", launch: nil)
        let sharedService = ListCommand(support: dir, scan: { _, _ in [v4, v6] }, clipboard: { "clip" })
        let listedJSON = try await sharedService.run(.list(all: false, cpu: false), format: .json)
        let listRows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listedJSON.text.utf8)) as? [Object])
        XCTAssertEqual(listRows.compactMap { $0["url"] as? String }, ["http://127.0.0.1:3000", "http://[::1]:3000"])
        let sharedExpanded = try await sharedService.run(.prompts("debug"), format: .text)
        XCTAssertEqual(sharedExpanded.text, "Check http://[::1]:3000 on feat (V6:3000) clip=clip {{unknown}}")
    }
}

extension CLIMCPTests {
    func testHeadlessRestartKeepsStdinOpenAndPublishesItsLog() async throws {
        let dir = try temporaryDirectory()
        // A recognized server script remains restartable even under the system temporary directory.
        let script = dir.appendingPathComponent("http.server")
        let body = """
        import socket, sys
        s = socket.socket()
        s.bind(('127.0.0.1', int(sys.argv[1])))
        s.listen(1)
        print('ready', flush=True)
        # A server that exits when stdin closes must survive the CLI returning.
        sys.stdin.read()
        """
        try Data(body.utf8).write(to: script)
        let port = try ListCommand().nextPort(from: UInt16.random(in: 40000...59000))
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, String(port)]
        process.currentDirectoryURL = dir
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        let service = ListCommand(support: dir, logs: dir)
        func findServer(pid: Int32) async throws -> Server {
            for _ in 0..<80 {
                if let found = service.scan(true, false).first(where: { $0.rootPid == pid && $0.primaryPort == port }) { return found }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw CLIError("Fixture did not listen.")
        }
        let original = try await findServer(pid: process.processIdentifier)
        let spec = try XCTUnwrap(original.launch)
        // Only the known fixture identity may be controlled, even if other users of this machine bind similar ports.
        let isolated = ListCommand(support: dir, logs: dir, scan: { _, _ in [original] })
        let changed = try await isolated.run(.restart(String(original.rootPid)), format: .json)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(changed.text.utf8)) as? Object)
        let pid = try XCTUnwrap(result["pid"] as? Int32)
        let records = try ManagedRegistry(directory: dir).load()
        let record = try XCTUnwrap(records.values.first { $0.pid == pid })
        defer { ProcessControl.forceKill(root: pid, started: record.started) }
        let replacement = try await findServer(pid: pid)
        XCTAssertEqual(replacement.launch?.directory, spec.directory)
        XCTAssertEqual(records[replacement.id]?.log, record.log)
        let running = ListCommand(support: dir, logs: dir, scan: { _, _ in [replacement] })
        let log = try await running.run(.logs(String(pid), tail: 1), format: .text)
        XCTAssertEqual(log.text, "ready\n")
        _ = try await running.run(.stop(String(pid)), format: .json)
        XCTAssertFalse(ProcessControl.isAlive(pid))
        let offline = ListCommand(support: dir, logs: dir, scan: { _, _ in [] })
        for target in [String(pid), String(port), original.title] {
            let saved = try await offline.run(.logs(target, tail: 1), format: .text)
            XCTAssertEqual(saved.text, "ready\n")
        }
    }
}

extension CLIMCPTests {
    /// `vibekit restart` on a server whose folder was deleted must refuse before it stops the server.
    func testHeadlessRestartLeavesAServerRunningWhenItsFolderIsGone() async throws {
        let dir = try temporaryDirectory()
        let site = dir.appendingPathComponent("site")
        try FileManager.default.createDirectory(at: site, withIntermediateDirectories: true)
        let port = try ListCommand().nextPort(from: UInt16.random(in: 40000...59000))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1"]
        process.currentDirectoryURL = site
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        let service = ListCommand(support: dir.appendingPathComponent("support"), logs: dir.appendingPathComponent("logs"))
        var found: Server?
        for _ in 0..<80 where found == nil {
            found = service.scan(true, false).first { $0.rootPid == process.processIdentifier && $0.primaryPort == port && $0.launch != nil }
            if found == nil { try await Task.sleep(for: .milliseconds(50)) }
        }
        let original = try XCTUnwrap(found, "Fixture did not listen.")

        try FileManager.default.removeItem(at: site)
        let isolated = ListCommand(support: dir.appendingPathComponent("support"), logs: dir.appendingPathComponent("logs"),
                                   scan: { _, _ in [original] })
        do {
            _ = try await isolated.run(.restart(String(original.rootPid)), format: .json)
            XCTFail("Restart should refuse a server whose folder is gone")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("no longer exists"), error.localizedDescription)
        }
        XCTAssertTrue(ProcessControl.isAlive(original.rootPid), "The running server is left alone")
        XCTAssertFalse(Network.isPortFree(port), "It still holds its port")
    }

    /// `vibekit restart` and MCP `restart_server` must preserve `argv[0]` (so Python virtualenvs such as uv, pyenv
    /// and conda keep their `pyvenv.cfg` and site-packages) and detach the replacement server into its own session,
    /// matching GUI restarts.
    func testHeadlessRestartPreservesVirtualenvArgv0AndDetachesSession() async throws {
        let dir = try temporaryDirectory()
        // Resolve the real macOS Python binary behind `/usr/bin/python3` and its `major.minor` version so a direct
        // symlink inside `.venv/bin/python3` behaves like uv/pyenv/conda (discovering `.venv` solely from `argv[0]`).
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        probe.arguments = ["-c", """
            import os, sys
            framework = os.path.join(sys.base_prefix, "Resources/Python.app/Contents/MacOS/Python")
            print(framework if os.path.exists(framework) else os.path.realpath(sys.executable))
            print(f"{sys.version_info.major}.{sys.version_info.minor}")
            """]
        let probeOut = Pipe()
        probe.standardOutput = probeOut
        probe.standardError = FileHandle.nullDevice
        try probe.run()
        let probeLines = String(decoding: probeOut.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .split(separator: "\n").map(String.init)
        probe.waitUntilExit()
        try XCTSkipIf(probe.terminationStatus != 0 || probeLines.count < 2, "python3 unavailable")
        let realPython = probeLines[0]
        let pyVersion = probeLines[1]

        let venv = dir.appendingPathComponent(".venv", isDirectory: true)
        let venvBin = venv.appendingPathComponent("bin", isDirectory: true)
        let sitePackages = venv.appendingPathComponent("lib/python\(pyVersion)/site-packages", isDirectory: true)
        try FileManager.default.createDirectory(at: venvBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sitePackages, withIntermediateDirectories: true)
        try Data("home = /usr/bin\ninclude-system-site-packages = false\n".utf8)
            .write(to: venv.appendingPathComponent("pyvenv.cfg"))
        try Data("MARKER = 'venv-ok'\n".utf8)
            .write(to: sitePackages.appendingPathComponent("vk_venv_only.py"))
        let venvPython = venvBin.appendingPathComponent("python3")
        try FileManager.default.createSymbolicLink(atPath: venvPython.path, withDestinationPath: realPython)

        let script = dir.appendingPathComponent("http.server")
        let body = """
        import os, socket, sys
        import vk_venv_only
        s = socket.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(('127.0.0.1', int(sys.argv[1])))
        s.listen(1)
        print(f"{vk_venv_only.MARKER} prefix={sys.prefix} sid={os.getsid(0)} pgid={os.getpgrp()}", flush=True)
        sys.stdin.read()
        """
        try Data(body.utf8).write(to: script)

        let port = try ListCommand().nextPort(from: UInt16.random(in: 40000...59000))
        let process = Process(), input = Pipe()
        process.executableURL = venvPython
        process.arguments = [script.path, String(port)]
        process.currentDirectoryURL = dir
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        let service = ListCommand(support: dir.appendingPathComponent("support"), logs: dir.appendingPathComponent("logs"))
        func findServer(pid: Int32) async throws -> Server {
            for _ in 0..<80 {
                if let found = service.scan(true, false).first(where: { $0.rootPid == pid && $0.primaryPort == port }) { return found }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw CLIError("Fixture did not listen.")
        }
        let original = try await findServer(pid: process.processIdentifier)
        XCTAssertEqual(original.launch?.arguments.first, venvPython.path)

        let isolated = ListCommand(support: dir.appendingPathComponent("support"), logs: dir.appendingPathComponent("logs"),
                                   scan: { _, _ in [original] })
        let changed = try await isolated.run(.restart(String(original.rootPid)), format: .json)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(changed.text.utf8)) as? Object)
        let pid = try XCTUnwrap(result["pid"] as? Int32)
        let records = try ManagedRegistry(directory: dir.appendingPathComponent("support")).load()
        let record = try XCTUnwrap(records.values.first { $0.pid == pid })
        defer { ProcessControl.forceKill(root: pid, started: record.started) }

        let replacement = try await findServer(pid: pid)
        XCTAssertEqual(replacement.launcher, "Vibe Kit")
        let running = ListCommand(support: dir.appendingPathComponent("support"), logs: dir.appendingPathComponent("logs"),
                                  scan: { _, _ in [replacement] })
        let log = try await running.run(.logs(String(pid), tail: 5), format: .text)
        XCTAssertTrue(log.text.contains("venv-ok"), "Replacement should import packages from .venv, got: \(log.text)")
        XCTAssertTrue(log.text.contains("prefix=\(venv.standardizedFileURL.resolvingSymlinksInPath().path)")
                      || log.text.contains("prefix=\(venv.path)"),
                      "Replacement should keep the virtualenv sys.prefix, got: \(log.text)")
        XCTAssertEqual(getsid(pid), pid, "Replacement should run in its own session so terminal or MCP teardown cannot kill it")
        XCTAssertEqual(getpgid(pid), pid, "Replacement should lead its own process group")

        _ = try await running.run(.stop(String(pid)), format: .json)
        XCTAssertFalse(ProcessControl.isAlive(pid))
    }
}

extension CLIMCPTests {
    /// Starts a recognized `http.server` fixture that reads `mode` on each start: "crash" exits with code 3 before it
    /// binds, "slow" waits before it binds, "fork" binds in a forked child (its PID in `child.pid`) while the parent
    /// exits 0, anything else binds at once. Returns the running server as a scan sees it.
    private func startModalFixture(in dir: URL, mode: URL) async throws -> (Process, Server, UInt16, ListCommand) {
        let script = dir.appendingPathComponent("http.server")
        let body = """
        import os, socket, sys, time
        mode = open(sys.argv[2]).read().strip() if os.path.exists(sys.argv[2]) else ""
        if mode == "crash":
            print("boom: config error", file=sys.stderr, flush=True)
            sys.exit(3)
        if mode == "slow":
            time.sleep(60)
        if mode in ("fork", "fork-wait"):
            launcher = os.getpid()
            child = os.fork()
            if not child and mode == "fork":
                # Like `memcached -d`: the launcher is gone before its child serves.
                while os.getppid() == launcher:
                    time.sleep(0.01)
            if child:
                open(os.path.join(os.path.dirname(sys.argv[2]), "child.pid"), "w").write(str(child))
                if mode == "fork-wait":
                    # Like `mongod --fork`: the launcher exits only once its child is serving.
                    for _ in range(100):
                        try:
                            socket.create_connection(('127.0.0.1', int(sys.argv[1])), 0.1).close()
                            break
                        except OSError:
                            time.sleep(0.05)
                    time.sleep(1)
                os._exit(0)
        s = socket.socket()
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(('127.0.0.1', int(sys.argv[1])))
        s.listen(1)
        print('ready', flush=True)
        sys.stdin.read()
        """
        try Data(body.utf8).write(to: script)
        let port = try ListCommand().nextPort(from: UInt16.random(in: 40000...59000))
        let process = Process(), input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, String(port), mode.path]
        process.currentDirectoryURL = dir
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let service = ListCommand(support: dir.appendingPathComponent("support"), logs: dir.appendingPathComponent("logs"))
        let original = try await findServer(service, pid: process.processIdentifier, port: port)
        return (process, original, port, service)
    }

    private func findServer(_ service: ListCommand, pid: Int32, port: UInt16) async throws -> Server {
        for _ in 0..<120 {
            if let found = service.scan(true, false).first(where: { $0.rootPid == pid && $0.primaryPort == port && $0.launch != nil }) {
                return found
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CLIError("Fixture did not listen.")
    }

    /// A restart whose new server exits before it opens a port must fail, say why, and keep its log readable, like
    /// the panel's "exited with code" toast. It used to print "Restarted" and exit 0 while nothing was running.
    func testHeadlessRestartReportsAServerThatCrashesOnStartup() async throws {
        let dir = try temporaryDirectory()
        let mode = dir.appendingPathComponent("mode")
        let (process, original, port, service) = try await startModalFixture(in: dir, mode: mode)
        defer { if process.isRunning { process.terminate() } }

        try Data("crash".utf8).write(to: mode)
        var isolated = service
        isolated.scan = { _, _ in [original] }
        do {
            let output = try await isolated.run(.restart(String(original.rootPid)), format: .json)
            XCTFail("Restart should fail when the new server exits at once, got: \(output.text)")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("exited with code 3"), message)
            XCTAssertTrue(message.contains("boom: config error"), message)
            XCTAssertTrue(message.contains(dir.appendingPathComponent("logs").path), message)
            XCTAssertEqual((error as? CLIError)?.code, 1)
        }
        // The crash log stays findable by port after the server is gone.
        var offline = service
        offline.scan = { _, _ in [] }
        let saved = try await offline.run(.logs(String(port), tail: 1), format: .text)
        XCTAssertEqual(saved.text, "boom: config error\n")
    }

    /// A healthy restart returns as soon as the new server listens, not after the whole wait, and one that is slow to
    /// bind still reports success once the wait runs out rather than failing a server that is only starting.
    func testHeadlessRestartWaitsForAPortButNotForever() async throws {
        let dir = try temporaryDirectory()
        let mode = dir.appendingPathComponent("mode")
        let (process, original, port, service) = try await startModalFixture(in: dir, mode: mode)
        defer { if process.isRunning { process.terminate() } }

        var patient = service
        patient.scan = { _, _ in [original] }
        patient.startupWait = .seconds(30)
        let clock = ContinuousClock()
        var started = clock.now
        let first = try await patient.run(.restart(String(original.rootPid)), format: .json)
        XCTAssertLessThan(clock.now - started, .seconds(10), "A restart that listens must not wait out startupWait")
        XCTAssertFalse(Network.isPortFree(port), "It returned once the new server listened")
        let firstPID = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(first.text.utf8)) as? Object)?["pid"] as? Int32)
        let firstRecord = try XCTUnwrap(try ManagedRegistry(directory: service.support).load().values.first { $0.pid == firstPID })
        defer { ProcessControl.forceKill(root: firstPID, started: firstRecord.started) }
        let replacement = try await findServer(service, pid: firstPID, port: port)

        try Data("slow".utf8).write(to: mode)
        var hasty = service
        hasty.scan = { _, _ in [replacement] }
        hasty.startupWait = .milliseconds(300)
        started = clock.now
        let second = try await hasty.run(.restart(String(replacement.rootPid)), format: .json)
        XCTAssertLessThan(clock.now - started, .seconds(15), "It stops waiting after startupWait, long before the server binds")
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(second.text.utf8)) as? Object)
        XCTAssertEqual(result["status"] as? String, "restarted")
        let pid = try XCTUnwrap(result["pid"] as? Int32)
        let record = try XCTUnwrap(try ManagedRegistry(directory: service.support).load().values.first { $0.pid == pid })
        defer { ProcessControl.forceKill(root: pid, started: record.started) }
        XCTAssertTrue(ProcessControl.isAlive(pid), "The slow server is still starting")
    }

    /// A launcher that forks its server and exits 0 (`mongod --fork`, `memcached -d`) leaves the listener outside the
    /// restarted process's tree. Once the port is held again the restart worked, so it must not be reported as failed.
    func testHeadlessRestartAcceptsALauncherThatForksItsServer() async throws {
        let dir = try temporaryDirectory()
        let mode = dir.appendingPathComponent("mode")
        let (process, original, port, service) = try await startModalFixture(in: dir, mode: mode)
        defer { if process.isRunning { process.terminate() } }

        try Data("fork".utf8).write(to: mode)
        var isolated = service
        isolated.scan = { _, _ in [original] }
        let pidFile = dir.appendingPathComponent("child.pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), let child = Int32(text),
               let start = LibProc.startDate(child) {
                ProcessControl.forceKill(root: child, started: start)
            }
        }
        let output = try await isolated.run(.restart(String(original.rootPid)), format: .json)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.text.utf8)) as? Object)
        XCTAssertEqual(result["status"] as? String, "restarted")
        XCTAssertFalse(Network.isPortFree(port), "The forked server holds the port")
    }

    /// After a restart, the server that holds the port is the forked child, not the launcher that exited. Its output
    /// is in the restart's log, so `vibekit logs <port>`, its PID and MCP `read_server_logs` must read that log, and
    /// once the launcher has exited the JSON must name the PID that is running. Both orders are covered: a launcher that exits at once
    /// (`memcached -d`) and one that waits for its child to serve before it exits (`mongod --fork`).
    func testLogsReadAForkedServerAfterHeadlessRestart() async throws {
        for forkMode in ["fork", "fork-wait"] {
            let dir = try temporaryDirectory()
            let mode = dir.appendingPathComponent("mode")
            let (process, original, port, service) = try await startModalFixture(in: dir, mode: mode)
            defer { if process.isRunning { process.terminate() } }
            try Data(forkMode.utf8).write(to: mode)
            let pidFile = dir.appendingPathComponent("child.pid")
            defer {
                if let text = try? String(contentsOf: pidFile, encoding: .utf8), let child = Int32(text),
                   let start = LibProc.startDate(child) {
                    ProcessControl.forceKill(root: child, started: start)
                }
            }
            // The restart resolves its target from the original, then later scans see what really runs.
            let scans = Counter()
            var live = service
            live.scan = { all, cpu in scans.next() == 0 ? [original] : service.scan(all, cpu) }
            let output = try await live.run(.restart(String(original.rootPid)), format: .json)
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.text.utf8)) as? Object)
            XCTAssertEqual(result["status"] as? String, "restarted", forkMode)

            let child = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8)), forkMode)
            let server = try await findServer(service, pid: child, port: port)
            if forkMode == "fork" {
                XCTAssertEqual(result["pid"] as? Int, Int(child), "The PID that runs, not the launcher that exited")
            }
            for target in [String(port), String(child)] {
                let logs = try await live.run(.logs(target, tail: 1), format: .text)
                XCTAssertEqual(logs.text, "ready\n", "\(forkMode) logs \(target)")
            }
            let reader = live
            let mcp = MCPServer(allowControl: false) { try await reader.run($0, format: .mcp) }
            let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"read_server_logs","arguments":{"target":"\#(port)","tail_lines":1}}}"#
            let answer = await mcp.handleRequest(Data(request.utf8))
            let reply = try XCTUnwrap(answer)
            let call = try XCTUnwrap((JSONSerialization.jsonObject(with: reply) as? Object)?["result"] as? Object)
            XCTAssertNil(call["isError"], forkMode)
            XCTAssertEqual((call["content"] as? [Object])?.first?["text"] as? String, "ready\n", forkMode)
            // The panel finds a server's log by the same id.
            XCTAssertNotNil(try ManagedRegistry(directory: dir.appendingPathComponent("support")).load()[server.id], forkMode)
        }
    }
}

extension CLIMCPTests {
    /// Port and start time are not proof that a listener is the restarted server: another program can take one of
    /// its ports in the same moment. Only a listener that inherited this launch's token gets the restart's log.
    func testOnlyListenersCarryingTheLaunchTokenAreAdopted() throws {
        let started = Date()
        let token = "VIBEKIT_LAUNCH=\(UUID().uuidString)"
        func listener(environment: [String: String]) throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", "import socket,sys; s=socket.socket(); s.bind(('127.0.0.1',0)); s.listen(1); sys.stdin.read()"]
            process.environment = environment
            process.standardInput = Pipe()
            try process.run()
            addTeardownBlock { process.terminate() }
            return process
        }
        let ours = try listener(environment: ["PATH": "/usr/bin:/bin", "VIBEKIT_LAUNCH": String(token.dropFirst("VIBEKIT_LAUNCH=".count))])
        let unrelated = try listener(environment: ["PATH": "/usr/bin:/bin", "VIBEKIT_LAUNCH": UUID().uuidString])
        let bare = try listener(environment: ["PATH": "/usr/bin:/bin"])
        var found: [pid_t] = []
        for _ in 0..<100 {
            let listening = [ours, unrelated, bare].allSatisfy { !LibProc.listeningSockets($0.processIdentifier).isEmpty }
            if listening { found = HeadlessLaunch.listeners(carrying: token, startedAtOrAfter: started, except: 0).map(\.pid); break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(found, [ours.processIdentifier])
        // One that started before the launcher is not its child, whatever its environment says.
        XCTAssertEqual(HeadlessLaunch.listeners(carrying: token, startedAtOrAfter: Date(), except: 0).map(\.pid), [])
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}

extension CLIMCPTests {
    /// A headless run's entry stays in the registry for 24 hours so `vibekit logs` can read a crash. Two runs of the same
    /// server in that time, such as an earlier restart that was later stopped and a new one that crashed, are not two
    /// servers to choose between: the logs for its port or title are the newest run's. Different servers stay ambiguous.
    func testLogsForAStoppedServerReadItsNewestRun() async throws {
        let dir = try temporaryDirectory(), now = Date()
        func log(_ name: String, _ text: String, age: TimeInterval) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
            return url
        }
        let older = try log("older.log", "stopped earlier\n", age: 3600)
        let newer = try log("newer.log", "SyntaxError\n", age: 60)
        let owner = ManagedProcess.LogOwner(title: "Web", ports: [3000, 3001], directory: "/tmp/web")
        try ManagedRegistry(directory: dir).update {
            $0["11-1"] = ManagedProcess(pid: 11, started: now.addingTimeInterval(-3700), log: older, owner: owner)
            $0["12-1"] = ManagedProcess(pid: 12, started: now.addingTimeInterval(-70), log: newer, owner: owner)
        }
        let offline = ListCommand(support: dir, logs: dir, scan: { _, _ in [] })
        for target in ["3000", "web"] {
            let output = try await offline.run(.logs(target, tail: 1), format: .text)
            XCTAssertEqual(output.text, "SyntaxError\n", target)
        }
        // A PID still picks that one run.
        let first = try await offline.run(.logs("11", tail: 1), format: .text)
        XCTAssertEqual(first.text, "stopped earlier\n")
        // So does the PID of a panel launch, whose entry has no owner to compare.
        let bare = try log("bare.log", "panel launch\n", age: 30)
        try ManagedRegistry(directory: dir).update { $0["14-1"] = ManagedProcess(pid: 14, started: now, log: bare) }
        let unowned = try await offline.run(.logs("14", tail: 1), format: .text)
        XCTAssertEqual(unowned.text, "panel launch\n")

        // A run the panel recorded in Recently Stopped is the same server when its folder and port match.
        let panelLog = try log("panel.log", "from the panel\n", age: 10)
        let recent = RecentServer(title: "Web", frameworkName: "Vite", frameworkColor: nil, port: 3000, branch: nil,
                                  launch: LaunchSpec(executable: "vite", arguments: ["vite"], directory: "/tmp/web", viaShell: false,
                                                     environment: nil), stoppedAt: now, log: panelLog, projectFolder: "/tmp/web")
        try JSONEncoder().encode([recent]).write(to: dir.appendingPathComponent("recents.json"))
        let mixed = try await offline.run(.logs("3000", tail: 1), format: .text)
        XCTAssertEqual(mixed.text, "from the panel\n")

        // Another project with the same title is a different server, so the choice stays the user's.
        let other = try log("other.log", "other\n", age: 5)
        try ManagedRegistry(directory: dir).update {
            $0["13-1"] = ManagedProcess(pid: 13, started: now, log: other,
                                        owner: .init(title: "Web", ports: [4000], directory: "/tmp/other-web"))
        }
        do {
            _ = try await offline.run(.logs("web", tail: 1), format: .text)
            XCTFail("Two different servers named Web are ambiguous")
        } catch {
            XCTAssertEqual((error as? CLIError)?.code, 2)
            XCTAssertTrue(error.localizedDescription.contains("PID 13"), error.localizedDescription)
        }
        // So is another project that later ran on the same port.
        let samePort = try log("same-port.log", "api\n", age: 1)
        try ManagedRegistry(directory: dir).update {
            $0["15-1"] = ManagedProcess(pid: 15, started: now, log: samePort,
                                        owner: .init(title: "API", ports: [3000], directory: "/tmp/api"))
        }
        do {
            _ = try await offline.run(.logs("3000", tail: 1), format: .text)
            XCTFail("Two projects that used port 3000 are ambiguous")
        } catch {
            XCTAssertEqual((error as? CLIError)?.code, 2)
            XCTAssertTrue(error.localizedDescription.contains("PID 15"), error.localizedDescription)
        }
    }
}

extension CLIMCPTests {
    /// Only the panel dropped finished registry entries and old logs, and only its scan or launch did it. Each CLI or
    /// MCP restart writes a new log, so with the panel closed both piled up, and an entry kept past its day for
    /// another project on the same port left `vibekit logs <port>` ambiguous for good. A restart now tidies both,
    /// keeping whatever a running server or Recently Stopped still points at.
    func testHeadlessRestartDropsExpiredEntriesAndOldLogs() async throws {
        let dir = try temporaryDirectory()
        let mode = dir.appendingPathComponent("mode")
        let (process, original, port, service) = try await startModalFixture(in: dir, mode: mode)
        defer { if process.isRunning { process.terminate() } }
        let logs = service.logs, now = Date()
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        func log(_ name: String, days: Double) throws -> URL {
            let url = logs.appendingPathComponent(name)
            try Data("\(name)\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: url.path)
            return url
        }
        // Another project that ran on this port two months ago, long dead.
        let expired = try log("server-\(port)-old.log", days: 60)
        // A running server's log, quiet for as long, and a stopped one the panel still lists.
        let running = try log("running.log", days: 60)
        let listed = try log("listed.log", days: 60)
        let unreferenced = try log("unreferenced.log", days: 60)
        let panelExited = try log("panel-exited.log", days: 60)
        let replaced = try log("replaced.log", days: 60)
        let me = getpid(), myStart = try XCTUnwrap(LibProc.startDate(me))
        try ManagedRegistry(directory: service.support).update {
            $0["9-1"] = ManagedProcess(pid: 999_999, started: now.addingTimeInterval(-60 * 86_400), log: expired,
                                       owner: .init(title: "Old", ports: [port], directory: "/tmp/old-project"))
            $0["\(me)-1"] = ManagedProcess(pid: me, started: myStart, log: running)
            // A panel launch that has just exited. The panel copies its log to Recently Stopped before it drops the
            // entry, so a restart from elsewhere leaves both alone.
            $0["8-1"] = ManagedProcess(pid: 999_998, started: now.addingTimeInterval(-60 * 86_400), log: panelExited)
            // The server being restarted, started by an earlier CLI restart over a day ago. Once stopped, its entry looks
            // expired, but an open panel still holds it and saves its log to Recently Stopped.
            $0[original.id] = ManagedProcess(pid: original.rootPid, started: now.addingTimeInterval(-2 * 86_400), log: replaced,
                                             owner: .init(title: original.title, ports: [port], directory: "/tmp/restarted"))
        }
        let recent = RecentServer(title: "Listed", frameworkName: "Vite", frameworkColor: nil, port: 1, branch: nil,
                                  launch: LaunchSpec(executable: "vite", arguments: ["vite"], directory: "/tmp/listed", viaShell: false,
                                                     environment: nil), stoppedAt: now, log: listed)
        try JSONEncoder().encode([recent]).write(to: service.support.appendingPathComponent("recents.json"))

        try Data("crash".utf8).write(to: mode)
        var isolated = service
        isolated.scan = { _, _ in [original] }
        do {
            _ = try await isolated.run(.restart(String(original.rootPid)), format: .json)
            XCTFail("The fixture crashes on restart")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("exited with code 3"), error.localizedDescription)
        }

        let entries = try ManagedRegistry(directory: service.support).load()
        XCTAssertNil(entries["9-1"], "An entry past its day with nothing running is dropped")
        XCTAssertNotNil(entries["\(me)-1"], "A running server's entry stays")
        XCTAssertNotNil(entries["8-1"], "The panel's own entries are the panel's to drop")
        XCTAssertEqual(entries.count, 3, "The crashed restart's own entry stays for `vibekit logs`")
        let fm = FileManager.default
        // An open panel may still hold the dropped entry and save its log to Recently Stopped, so it stays this time.
        // Nothing points at it now, so the next prune removes it, as it did `unreferenced`.
        XCTAssertTrue(fm.fileExists(atPath: expired.path))
        XCTAssertFalse(fm.fileExists(atPath: unreferenced.path))
        XCTAssertTrue(fm.fileExists(atPath: running.path))
        XCTAssertTrue(fm.fileExists(atPath: listed.path))
        XCTAssertTrue(fm.fileExists(atPath: panelExited.path))
        XCTAssertTrue(fm.fileExists(atPath: replaced.path), "The panel still saves the restarted server's log to Recently Stopped")

        var offline = service
        offline.scan = { _, _ in [] }
        let saved = try await offline.run(.logs(String(port), tail: 1), format: .text)
        XCTAssertEqual(saved.text, "boom: config error\n", "The other project's old run no longer makes the port ambiguous")
    }

    /// A Recently Stopped list that cannot be read could name any log, so nothing is pruned then.
    func testHeadlessRestartKeepsLogsWhenRecentlyStoppedCannotBeRead() async throws {
        let dir = try temporaryDirectory()
        let mode = dir.appendingPathComponent("mode")
        let (process, original, _, service) = try await startModalFixture(in: dir, mode: mode)
        defer { if process.isRunning { process.terminate() } }
        let logs = service.logs
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let old = logs.appendingPathComponent("old.log")
        try Data("old\n".utf8).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60 * 86_400)], ofItemAtPath: old.path)
        try FileManager.default.createDirectory(at: service.support, withIntermediateDirectories: true)
        // A folder where the file should be cannot be read as one.
        try FileManager.default.createDirectory(at: service.support.appendingPathComponent("recents.json"), withIntermediateDirectories: true)

        try Data("crash".utf8).write(to: mode)
        var isolated = service
        isolated.scan = { _, _ in [original] }
        _ = try? await isolated.run(.restart(String(original.rootPid)), format: .json)
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    }
}

/// macOS's AirPlay Receiver (ControlCenter) listens on every address on ports 5000 and 7000, so a Flask app on
/// 127.0.0.1:5000 shares its port with a listener `vibekit --list` hides.
extension CLIMCPTests {
    private func flask(pid: Int32 = 300) -> Server {
        Server(id: "\(pid)-0", pid: pid, rootPid: pid, listenerPids: [pid], startDate: Date(timeIntervalSince1970: 0),
               ports: [PortBinding(port: 5000, address: "127.0.0.1", isIPv6: false)], framework: .flask,
               project: Project(name: "shop", root: "/tmp/shop", subpath: nil, branch: "main", worktree: nil),
               processName: "python", executable: "/usr/bin/python3", command: "flask run", directory: "/tmp/shop", launch: nil)
    }

    private func airPlay(pid: Int32 = 697) -> Server {
        Server(id: "\(pid)-0", pid: pid, rootPid: pid, listenerPids: [pid], startDate: Date(timeIntervalSince1970: 0),
               ports: [PortBinding(port: 5000, address: "0.0.0.0", isIPv6: false),
                       PortBinding(port: 5000, address: "::", isIPv6: true, acceptsIPv4: false),
                       PortBinding(port: 7000, address: "0.0.0.0", isIPv6: false)],
               framework: .app, project: nil, processName: "ControlCenter",
               executable: "/System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter",
               command: "ControlCenter", directory: nil, launch: nil)
    }

    /// `vibekit stop 5000`, `restart 5000` and `logs 5000` called the Flask app ambiguous with ControlCenter, a row
    /// `--list` does not even show, and exited 2.
    func testAPortSharedWithAHiddenListenerNamesTheServerTheListShows() async throws {
        let dir = try temporaryDirectory(), app = flask(), receiver = airPlay()
        XCTAssertEqual(try ListCommand.resolve("5000", servers: [receiver, app]), app)
        XCTAssertEqual(try ListCommand.resolve("5000", servers: [app, receiver]), app)
        // The hidden listener is still named by its own PID, and by a port only it holds.
        XCTAssertEqual(try ListCommand.resolve("697", servers: [app, receiver]), receiver)
        XCTAssertEqual(try ListCommand.resolve("7000", servers: [app, receiver]), receiver)

        let log = dir.appendingPathComponent("flask.log")
        try Data("Running on http://127.0.0.1:5000\nGET / 200\n".utf8).write(to: log)
        try ManagedRegistry(directory: dir).update {
            $0[app.id] = ManagedProcess(pid: app.rootPid, started: app.startDate, log: log)
        }
        let service = ListCommand(support: dir, logs: dir, scan: { _, _ in [receiver, app] })
        let output = try await service.run(.logs("5000", tail: 1), format: .text)
        XCTAssertEqual(output.text, "GET / 200\n")
        let mcp = MCPServer(allowControl: true) { try await service.run($0, format: .mcp) }
        let reply = try await rpc(mcp, "tools/call", params: ["name": "read_server_logs", "arguments": ["target": "5000", "tail_lines": 1]])
        XCTAssertEqual(try content(reply), "GET / 200\n")
    }

    /// Only a listener that matched by that same port gives way. A number that is one server's port and another's PID,
    /// or a port two listed servers share, still asks which one.
    func testAPortThatIsAlsoAPIDOrSharedByListedServersStaysAmbiguous() throws {
        let app = flask(), pidClash = airPlay(pid: 5000), other = flask(pid: 400)
        for servers in [[app, pidClash], [app, other]] {
            XCTAssertThrowsError(try ListCommand.resolve("5000", servers: servers)) {
                XCTAssertEqual(($0 as? CLIError)?.code, 2)
            }
        }
    }

    /// `localhost` reaches ControlCenter over IPv6 first, which answers 403. `--list --json` and MCP `list_servers`
    /// hid that listener, so they missed that the port is shared and gave `http://localhost:5000`. The panel and
    /// `--list --all` give `http://127.0.0.1:5000`.
    func testListURLsCountListenersTheListHides() async throws {
        let dir = try temporaryDirectory(), app = flask(), receiver = airPlay()
        let measured = Calls()
        // The scan returns every listener. Its first flag only says whether to measure the ones the list hides.
        let service = ListCommand(support: dir, scan: { all, cpu in measured.record(all, cpu); return [app, receiver] })
        for format in [ListCommand.Format.json, .mcp] {
            let listed = try await service.run(.list(all: false, cpu: true), format: format)
            let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(listed.text.utf8)) as? [Object])
            XCTAssertEqual(rows.map { $0["title"] as? String }, ["shop"])
            XCTAssertEqual(rows.first?["url"] as? String, "http://127.0.0.1:5000")
        }
        let text = try await service.run(.list(all: false, cpu: false), format: .text)
        XCTAssertFalse(text.text.contains("ControlCenter"))
        let all = try await service.run(.list(all: true, cpu: false), format: .json)
        let allRows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(all.text.utf8)) as? [Object])
        XCTAssertEqual(allRows.count, 2)
        XCTAssertEqual(allRows.first?["url"] as? String, "http://127.0.0.1:5000")
        // A hidden listener inside a listed server's tree must not take that child's CPU sample from the server, so
        // the default list never asks for hidden listeners to be measured.
        XCTAssertEqual(measured.flags.map(\.all), [false, false, false, true])
        XCTAssertEqual(measured.flags.map(\.cpu), [true, true, false, false])
    }

    /// A language server or MCP server an editor or agent starts in the project folder, which `--list` hides.
    private func languageServer(pid: Int32 = 900, folder: String = "/tmp/shop") -> Server {
        Server(id: "\(pid)-0", pid: pid, rootPid: pid, listenerPids: [pid], startDate: Date(timeIntervalSince1970: 0),
               ports: [PortBinding(port: 64317, address: "127.0.0.1", isIPv6: false)], framework: .app, project: nil,
               processName: "antigravity", executable: "/Applications/Antigravity.app/Contents/Resources/bin/language_server",
               command: "language_server", directory: folder, launch: nil)
    }

    /// `vibekit stop shop`, `restart shop` and `logs shop` matched the language server running in the shop folder too,
    /// a row `--list` does not show, and exited 2 as ambiguous. A name now prefers the servers the list shows.
    func testANameSharedWithAHiddenListenerNamesTheServerTheListShows() async throws {
        let dir = try temporaryDirectory(), app = flask(), helper = languageServer()
        XCTAssertEqual(try ListCommand.resolve("shop", servers: [helper, app]), app)
        XCTAssertEqual(try ListCommand.resolve("/tmp/shop", servers: [app, helper]), app)
        // The hidden listener is still named by its own name, and by a folder only it runs in.
        XCTAssertEqual(try ListCommand.resolve("antigravity", servers: [app, helper]), helper)
        XCTAssertEqual(try ListCommand.resolve("shop", servers: [helper]), helper)
        // Two listed servers that match stay the user's choice.
        XCTAssertThrowsError(try ListCommand.resolve("shop", servers: [app, flask(pid: 400), helper])) {
            XCTAssertEqual(($0 as? CLIError)?.code, 2)
        }

        let log = dir.appendingPathComponent("flask.log")
        try Data("Running on http://127.0.0.1:5000\nGET / 200\n".utf8).write(to: log)
        try ManagedRegistry(directory: dir).update {
            $0[app.id] = ManagedProcess(pid: app.rootPid, started: app.startDate, log: log)
        }
        let service = ListCommand(support: dir, logs: dir, scan: { _, _ in [helper, app] })
        let output = try await service.run(.logs("shop", tail: 1), format: .text)
        XCTAssertEqual(output.text, "GET / 200\n")
        let mcp = MCPServer(allowControl: true) { try await service.run($0, format: .mcp) }
        let reply = try await rpc(mcp, "tools/call", params: ["name": "read_server_logs", "arguments": ["target": "shop", "tail_lines": 1]])
        XCTAssertEqual(try content(reply), "GET / 200\n")
    }

    /// With the server stopped, the language server was the only live match, so `vibekit logs shop` looked for its log
    /// instead of the stopped server's and said there was none.
    func testLogsForAStoppedServerLookPastAHiddenListenerInItsFolder() async throws {
        let dir = try temporaryDirectory(), helper = languageServer()
        let log = dir.appendingPathComponent("shop.log")
        try Data("Traceback\nKeyError: 'SECRET_KEY'\n".utf8).write(to: log)
        let recent = RecentServer(title: "shop", frameworkName: "Flask", frameworkColor: nil, port: 5000, branch: "main",
                                  launch: LaunchSpec(executable: "/usr/bin/python3", arguments: ["python3", "-m", "flask", "run"],
                                                     directory: "/tmp/shop", viaShell: false, environment: nil),
                                  stoppedAt: Date(), log: log, projectFolder: "/tmp/shop")
        try JSONEncoder().encode([recent]).write(to: dir.appendingPathComponent("recents.json"))
        let service = ListCommand(support: dir, logs: dir, scan: { _, _ in [helper] })
        let output = try await service.run(.logs("shop", tail: 1), format: .text)
        XCTAssertEqual(output.text, "KeyError: 'SECRET_KEY'\n")
    }

    /// With `web` and `web-admin` both running, `vibekit stop web`, `restart web` and `logs web` exited 2 as
    /// ambiguous, because `web` is part of `web-admin`'s name and folder. Only the port or PID could name `web`. A name
    /// given in full now picks that server, and a part of one still matches when nothing is named in full.
    func testAFullNameWinsOverServersWhoseNamesContainIt() async throws {
        let dir = try temporaryDirectory()
        let web = server("web", pid: 40, port: 5173), admin = server("web-admin", pid: 60, port: 5183)
        for target in ["web", "WEB", "/tmp/web"] {
            XCTAssertEqual(try ListCommand.resolve(target, servers: [admin, web]), web, target)
        }
        XCTAssertEqual(try ListCommand.resolve("admin", servers: [web, admin]), admin)
        XCTAssertEqual(try ListCommand.resolve("web-admin", servers: [web, admin]), admin)
        XCTAssertThrowsError(try ListCommand.resolve("we", servers: [web, admin])) { XCTAssertEqual(($0 as? CLIError)?.code, 2) }
        // Two servers named in full, such as two checkouts of one repository, stay the user's choice.
        XCTAssertThrowsError(try ListCommand.resolve("web", servers: [web, admin, server("web", pid: 80, port: 5193)])) {
            XCTAssertEqual(($0 as? CLIError)?.code, 2)
        }
        // A listed server still comes before a hidden listener, even one whose folder carries the name in full.
        let helper = languageServer(folder: "/tmp/shop"), shopAdmin = server("shop-admin", pid: 100, port: 3000)
        XCTAssertEqual(try ListCommand.resolve("shop", servers: [helper, shopAdmin]), shopAdmin)

        // The same goes for live logs, over the CLI and MCP.
        let webLog = dir.appendingPathComponent("web.log"), adminLog = dir.appendingPathComponent("admin.log")
        try Data("web ready\n".utf8).write(to: webLog)
        try Data("admin ready\n".utf8).write(to: adminLog)
        try ManagedRegistry(directory: dir).update {
            $0[web.id] = ManagedProcess(pid: web.rootPid, started: web.startDate, log: webLog)
            $0[admin.id] = ManagedProcess(pid: admin.rootPid, started: admin.startDate, log: adminLog)
        }
        let live = ListCommand(support: dir, logs: dir, scan: { _, _ in [admin, web] })
        let output = try await live.run(.logs("web", tail: 1), format: .text)
        XCTAssertEqual(output.text, "web ready\n")
        let mcp = MCPServer(allowControl: true) { try await live.run($0, format: .mcp) }
        let reply = try await rpc(mcp, "tools/call", params: ["name": "read_server_logs", "arguments": ["target": "web", "tail_lines": 1]])
        XCTAssertEqual(try content(reply), "web ready\n")
    }

    /// The same for stopped servers: their logs in Recently Stopped and in headless restarts' registry entries.
    func testLogsOfAStoppedServerNamedInFullIgnoreOthersContainingItsName() async throws {
        let dir = try temporaryDirectory(), now = Date()
        func log(_ name: String, _ text: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            return url
        }
        func recent(_ title: String, port: UInt16, log: URL) -> RecentServer {
            RecentServer(title: title, frameworkName: "Vite", frameworkColor: nil, port: port, branch: "main",
                         launch: LaunchSpec(executable: "/bin/node", arguments: ["node", "vite", "--port", "\(port)"],
                                            directory: "/tmp/\(title)", viaShell: false, environment: nil),
                         stoppedAt: now, log: log, projectFolder: "/tmp/\(title)")
        }
        let stopped = [recent("api-gateway", port: 8080, log: try log("gateway.log", "gateway stopped\n")),
                       recent("api", port: 8000, log: try log("api.log", "api stopped\n"))]
        try JSONEncoder().encode(stopped).write(to: dir.appendingPathComponent("recents.json"))
        let offline = ListCommand(support: dir, logs: dir, scan: { _, _ in [] })
        let fromRecents = try await offline.run(.logs("api", tail: 1), format: .text)
        XCTAssertEqual(fromRecents.text, "api stopped\n")
        let partial = try await offline.run(.logs("gate", tail: 1), format: .text)
        XCTAssertEqual(partial.text, "gateway stopped\n")

        // Headless restarts that ended while the panel was closed.
        let headless = try temporaryDirectory()
        let crashed = try log("worker-crash.log", "worker crashed\n"), admin = try log("worker-admin.log", "admin crashed\n")
        try ManagedRegistry(directory: headless).update {
            $0["21-1"] = ManagedProcess(pid: 21, started: now, log: admin,
                                        owner: .init(title: "worker-admin", ports: [9001], directory: "/tmp/worker-admin"))
            $0["22-1"] = ManagedProcess(pid: 22, started: now, log: crashed,
                                        owner: .init(title: "worker", ports: [9000], directory: "/tmp/worker"))
        }
        let closed = ListCommand(support: headless, logs: headless, scan: { _, _ in [] })
        let fromRegistry = try await closed.run(.logs("worker", tail: 1), format: .text)
        XCTAssertEqual(fromRegistry.text, "worker crashed\n")
        do {
            _ = try await closed.run(.logs("work", tail: 1), format: .text)
            XCTFail("A part of two names is still ambiguous")
        } catch {
            XCTAssertEqual((error as? CLIError)?.code, 2)
        }
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(all: Bool, cpu: Bool)] = []
        var flags: [(all: Bool, cpu: Bool)] { lock.withLock { calls } }
        func record(_ all: Bool, _ cpu: Bool) { lock.withLock { calls.append((all, cpu)) } }
    }
}
