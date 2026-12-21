import Foundation
import XCTest
@testable import VibeKit
import VibeKitCore

@MainActor
final class WorkspaceTests: XCTestCase {
    private func fixture(_ port: UInt16, branch: String = "main", container: String? = nil) -> Server {
        let pid = Int32(port)
        let root = "/sample/\(port)"
        let launch = LaunchSpec(executable: "/usr/bin/python3", arguments: ["python3", "-m", "http.server", String(port)],
                                directory: root, viaShell: false, environment: ["TEST_MARKER=must-stay-in-memory"])
        return Server(id: String(pid), pid: pid, rootPid: pid, listenerPids: [pid], startDate: Date(),
                      ports: [PortBinding(port: port, address: "127.0.0.1", isIPv6: false)], framework: .vite,
                      project: Project(name: "web", root: root, subpath: nil, branch: branch, worktree: "web-\(port)"),
                      processName: "python3", executable: launch.executable, command: "http.server",
                      directory: root, launch: launch, containerName: container)
    }

    private func temporary() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testExactCheckoutPersistenceAndBusyPorts() async throws {
        let dir = try temporary()
        let a = fixture(3100), b = fixture(3200)
        let stack = try Workspace(name: "Shop", servers: [a, b])
        let library = WorkspaceLibrary(directory: dir)
        try library.save(stack)
        XCTAssertThrowsError(try library.save(stack))
        XCTAssertThrowsError(try Workspace(name: "Bad", servers: [a, a]))
        XCTAssertThrowsError(try Workspace(name: "Bad", servers: [fixture(3100, container: "db")]))
        XCTAssertNil(stack.members.first?.entry.launch.environment)
        let data = try Data(contentsOf: dir.appendingPathComponent("workspaces.json"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("TEST_MARKER"))
        XCTAssertEqual(WorkspaceLibrary(directory: dir).saved, [stack])
        let plan = try stack.plan(for: .start, among: [a], isFree: { _ in true })
        XCTAssertEqual(plan.running, [a])
        XCTAssertEqual(plan.missing.map(\.port), [3200])
        XCTAssertThrowsError(try stack.plan(for: .restart, among: [a], isFree: { _ in false }))
        XCTAssertThrowsError(try stack.plan(for: .stop, among: [fixture(3100, branch: "other")]))
        XCTAssertThrowsError(try stack.plan(for: .stop, among: [a, a]))
        XCTAssertEqual(try stack.plan(for: .stop, among: [b]).running, [b])
        let service = ListCommand(support: dir, scan: { _, _ in [a, b] })
        let result = try await service.run(.list(all: false, cpu: false), format: .mcp)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [[String: Any]])
        XCTAssertEqual(json.first?["workspaces"] as? [String], ["Shop"])
        XCTAssertEqual(json.first?["directoryMissing"] as? Bool, true)
        try library.forget(stack)
        XCTAssertTrue(WorkspaceLibrary(directory: dir).saved.isEmpty)
    }

    func testChooseServerAndNeverSubstituteAnother() async throws {
        let dir = try temporary()
        let a = fixture(3100), b = fixture(3200, branch: "other")
        let store = ServerStore(settings: Settings(), persistenceDirectory: dir)
        store.liveScanning = false
        store.apply([a, b])
        store.promptServerID = a.id
        XCTAssertEqual(store.contextServer, a)
        store.apply([b])
        XCTAssertNil(store.contextServer)
        try PromptLibrary.save([Prompt(title: "check", text: "{{port}} {{branch}}")], to: dir.appendingPathComponent("prompts.json"))
        let command = ListCommand(support: dir, scan: { _, _ in [a, b] })
        let parsed = try CLIArguments.parse(["prompt", "check", "--server", "3100"])
        XCTAssertEqual(parsed, .action(.prompts("check", server: "3100"), json: false))
        let text = try await command.run(.prompts("check", server: "3100"), format: .text)
        XCTAssertEqual(text.text, "3100 main")
        do {
            _ = try await command.run(.prompts("check", server: "web"), format: .text)
            XCTFail("Two checkouts must stay ambiguous")
        } catch let error as CLIError { XCTAssertEqual(error.code, 2) }
    }

    func testCorruptWorkspaceDataAndInvalidWorkers() async throws {
        let dir = try temporary()
        let file = dir.appendingPathComponent("workspaces.json")
        let original = Data("broken".utf8)
        try original.write(to: file)
        let library = WorkspaceLibrary(directory: dir)
        let server = fixture(3100)
        XCTAssertTrue(library.readError)
        XCTAssertThrowsError(try library.save(Workspace(name: "Stack", servers: [server])))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertThrowsError(try Workspace(name: "Stack", servers: [server], workers: [dir.path]))
        XCTAssertThrowsError(try Workspace(name: "Stack", servers: [server], workers: ["worker"]))
    }

    func testDetachRequiresObservedAgentLossAndReparenting() async {
        XCTAssertEqual(ServerStore.detachedAgent(previous: "Codex", current: nil, parent: 1), "Codex")
        XCTAssertNil(ServerStore.detachedAgent(previous: "Terminal", current: nil, parent: 1))
        XCTAssertNil(ServerStore.detachedAgent(previous: "Claude Code", current: "Claude Code", parent: 1))
        XCTAssertNil(ServerStore.detachedAgent(previous: "Cursor", current: nil, parent: 44))
        XCTAssertNil(ServerStore.detachedAgent(previous: nil, current: nil, parent: 1))
    }

    func testDatabaseShutdownVerifiesIdentity() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["60"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let pid = process.processIdentifier
        let started = try XCTUnwrap(LibProc.startDate(pid))
        func database(_ date: Date) -> Server {
            Server(id: "test", pid: pid, rootPid: pid, listenerPids: [pid], startDate: date,
                   ports: [PortBinding(port: 5432, address: "127.0.0.1", isIPv6: false)], framework: .postgres,
                   project: nil, processName: "sleep", executable: "/bin/sleep", command: "sleep", directory: nil, launch: nil)
        }
        let stale = await ServerStore.stopProcess(database(started.addingTimeInterval(-2)))
        XCTAssertEqual(stale, .failed)
        XCTAssertTrue(process.isRunning)
        let stopped = await ServerStore.stopProcess(database(started))
        XCTAssertEqual(stopped, .stopped)
        XCTAssertFalse(ProcessControl.isAlive(pid))
    }

    private func database(in folder: URL, executable: String, port: UInt16, pid: Int32,
                          environment: [String]?) throws -> Server {
        let spec = LaunchSpec(executable: executable, arguments: ["sleep", "60"], directory: folder.path,
                              viaShell: false, environment: environment)
        let started = try XCTUnwrap(LibProc.startDate(pid))
        return Server(id: "\(pid)-\(Int(started.timeIntervalSince1970))", pid: pid, rootPid: pid, listenerPids: [pid],
                      startDate: started, ports: [PortBinding(port: port, address: "127.0.0.1", isIPv6: false)],
                      framework: .postgres, project: nil, processName: "sleep", executable: executable,
                      command: "sleep 60", directory: folder.path, launch: spec)
    }

    func testWorkspaceDatabaseStopStartKeepsSessionEnvironment() async throws {
        let dir = try temporary()
        let store = ServerStore(settings: Settings(), persistenceDirectory: dir, logsDirectory: dir.appendingPathComponent("logs"))
        store.liveScanning = false
        store.readShellEnvironment = { ["PATH=/usr/bin:/bin"] }
        let marker = "VK_TEST_DATA=workspace-only"
        let tool = dir.appendingPathComponent("sleep")
        try """
        #!/bin/sh
        if [ "$VK_TEST_DATA" = workspace-only ]; then echo present; else echo missing; fi
        exec /bin/sleep "$1"
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let process = Process()
        process.executableURL = tool
        process.standardOutput = FileHandle.nullDevice
        process.arguments = ["60"]
        process.environment = ["VK_TEST_DATA": "workspace-only", "PATH": "/bin"]
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let server = try database(in: dir, executable: tool.path, port: freePort(), pid: process.processIdentifier,
                                  environment: ["PATH=/bin", marker])
        store.apply([server])
        let workspace = try Workspace(name: "Database", servers: [server])
        try store.workspaces.save(workspace)
        try await store.workspaces.perform(.stop, on: workspace, store: store)
        for _ in 0..<100 where process.isRunning { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertFalse(process.isRunning)
        store.apply([])
        XCTAssertTrue(store.recents.isEmpty)
        try await store.workspaces.perform(.start, on: workspace, store: store)
        let record = try await spawned(in: dir)
        defer { ProcessControl.forceKill(root: record.pid, started: record.started) }
        let output = try await childOutput(record)
        XCTAssertEqual(output, "present", "Workspace Start lost the database environment")
        let data = try Data(contentsOf: dir.appendingPathComponent("workspaces.json"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(marker))
    }

    private func childOutput(_ record: ManagedProcess) async throws -> String {
        for _ in 0..<100 {
            let text = try String(contentsOf: record.log, encoding: .utf8)
            if !text.isEmpty { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw CLIError("No output from workspace launch")
    }

    func testWorkspaceRecognizesOnlyTheRuntimeItResolved() async throws {
        let dir = try temporary()
        let store = ServerStore(settings: Settings(), persistenceDirectory: dir, logsDirectory: dir.appendingPathComponent("logs"))
        store.liveScanning = false
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("sleep"),
                                                  withDestinationURL: URL(fileURLWithPath: "/bin/sleep"))
        store.readShellEnvironment = { ["PATH=" + dir.path] }
        store.apply([])
        let port = freePort()
        let original = try database(in: dir, executable: dir.appendingPathComponent("removed/sleep").path,
                                    port: port, pid: getpid(), environment: nil)
        let workspace = try Workspace(name: "Moved", servers: [original])
        try store.workspaces.save(workspace)
        try await store.workspaces.perform(.start, on: workspace, store: store)
        let record = try await spawned(in: dir)
        defer { ProcessControl.forceKill(root: record.pid, started: record.started) }
        let actual = try XCTUnwrap(LibProc.executablePath(record.pid))
        let live = try database(in: dir, executable: actual, port: port, pid: record.pid, environment: nil)
        let unrelated = try database(in: dir, executable: "/different/sleep", port: port, pid: record.pid,
                                     environment: ["PATH=/different"])
        let reloaded = try XCTUnwrap(WorkspaceLibrary(directory: dir).saved.first)
        XCTAssertThrowsError(try reloaded.plan(for: .stop, among: [unrelated]))
        XCTAssertEqual(try reloaded.plan(for: .stop, among: [live]).running.map(\.id), [live.id])
        store.apply([live])
        try await store.workspaces.perform(.stop, on: workspace, store: store)
        for _ in 0..<100 where ProcessControl.isAlive(record.pid) { try await Task.sleep(for: .milliseconds(30)) }
        XCTAssertFalse(ProcessControl.isAlive(record.pid))
    }

    private func freePort() -> UInt16 {
        var port: UInt16
        repeat { port = .random(in: 41_000...49_000) } while !Network.isPortFree(port)
        return port
    }

    private func spawned(in dir: URL) async throws -> ManagedProcess {
        for _ in 0..<100 {
            if let record = try ManagedRegistry(directory: dir).load().values.first { return record }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw CLIError("No workspace process registered")
    }

    func testStartRestartStopRealStack() async throws {
        let dir = try temporary()
        let worker = dir.resolvingSymlinksInPath().appendingPathComponent("worker")
        try "#!/bin/sh\nexec /bin/sleep 120\n".write(to: worker, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
        var ports = Set<UInt16>()
        while ports.count < 2 {
            let port = UInt16.random(in: 41_000...49_000)
            if Network.isPortFree(port) { ports.insert(port) }
        }
        let store = ServerStore(settings: Settings(), persistenceDirectory: dir, logsDirectory: dir.appendingPathComponent("logs"))
        let library = store.workspaces
        let processes = ports.map { port in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1"]
            process.currentDirectoryURL = dir
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
        func mine() -> [Server] {
            store.servers.filter { server in
                guard ports.contains(server.primaryPort), let path = server.launch?.directory else { return false }
                return URL(fileURLWithPath: path).resolvingSymlinksInPath().path == dir.resolvingSymlinksInPath().path
            }
        }
        defer {
            for process in processes where process.isRunning { process.terminate() }
            for server in mine() { ProcessControl.forceKill(root: server.rootPid, started: server.startDate) }
            for worker in library.workers.values { ProcessControl.forceKill(root: worker.pid, started: worker.started) }
            store.liveScanning = false
        }
        func wait(_ stage: String, _ done: () -> Bool) async throws {
            for _ in 0..<160 {
                if done() && store.pending.isEmpty { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            let seen = store.servers.filter { ports.contains($0.primaryPort) }
            throw CLIError("Timed out during \(stage). Seen \(seen.count), matched \(mine().count), pending \(store.pending.count).")
        }
        for process in processes { try process.run() }
        store.isPanelOpen = true
        store.start()
        try await wait("discovery") { mine().count == 2 }
        let workspace = try Workspace(name: "Local", servers: mine(), workers: [worker.path])
        try library.save(workspace)
        try await library.perform(.restart, on: workspace, store: store)
        let initial = Set(processes.map(\.processIdentifier))
        try await wait("restart") { mine().count == 2 && mine().allSatisfy { !initial.contains($0.rootPid) } }
        let first = try XCTUnwrap(library.workers[worker.path])
        XCTAssertTrue(first.running)
        XCTAssertThrowsError(try library.forget(workspace))
        try await library.perform(.stop, on: workspace, store: store)
        try await wait("stop") { mine().isEmpty }
        XCTAssertFalse(first.running)
        try await library.perform(.start, on: workspace, store: store)
        try await wait("start") { mine().count == 2 }
        let second = try XCTUnwrap(library.workers[worker.path])
        XCTAssertTrue(second.running)
        try await library.perform(.stop, on: workspace, store: store)
        try await wait("cleanup") { mine().isEmpty }
        XCTAssertFalse(second.running)
    }
}
