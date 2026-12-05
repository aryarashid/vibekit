import AppKit
import XCTest
@testable import VibeKit
import VibeKitCore

/// Runs a real throwaway server through restart, force quit and start again, with storage and logs in a temp folder.
/// Only the server this test starts is ever signalled.
@MainActor
final class ProcessFlowTests: XCTestCase {
    private var directory: URL!
    private var server: Process?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vk-flow-\(UUID())")
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("site"), withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        server?.terminate()
        try? FileManager.default.removeItem(at: directory)
    }

    private func pump(until condition: () -> Bool, timeout: TimeInterval = 15) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        return condition()
    }

    func testRestartForceQuitAndStartAgain() throws {
        var port: UInt16 = 0
        repeat { port = UInt16.random(in: 41_000...48_000) } while !Network.isPortFree(port)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1"]
        process.currentDirectoryURL = directory.appendingPathComponent("site")
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        server = process

        let suite = "VibeKitTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ServerStore(settings: Settings(defaults: defaults), persistenceDirectory: directory.appendingPathComponent("support"),
                                logsDirectory: directory.appendingPathComponent("logs"))
        store.isPanelOpen = true
        store.start()
        func running() -> Server? { store.servers.first { $0.ports.contains { $0.port == port } } }
        XCTAssertTrue(pump { running() != nil }, "The scan finds the server")
        let original = try XCTUnwrap(running())
        XCTAssertEqual(original.rootPid, process.processIdentifier)
        XCTAssertTrue(pump { store.pages[original.id] != nil }, "The panel reads its page")

        // Restart: the same command comes back under Vibe Kit, with a log.
        store.restart(original)
        XCTAssertTrue(pump { running().map { $0.rootPid != original.rootPid } ?? false }, "Restart brings it back")
        let restarted = try XCTUnwrap(running())
        XCTAssertTrue(pump { store.pending[original.id] == nil })
        XCTAssertNotNil(store.logURL(for: restarted), "A server Vibe Kit started has a log")

        // Force quit: gone, nothing pending, and remembered so it can be started again.
        store.forceQuit(restarted)
        XCTAssertTrue(pump { running() == nil && store.pending.isEmpty }, "Force quit leaves nothing running or pending")
        let recent = try XCTUnwrap(store.recents.first { $0.port == port })
        XCTAssertEqual(recent.reason, .stopped)

        // Start again from Recently Stopped.
        store.start(recent)
        XCTAssertTrue(pump { running() != nil }, "Start brings it back")
        XCTAssertTrue(pump { !store.recents.contains { $0.port == port } }, "Running again, it leaves Recently Stopped")
        let again = try XCTUnwrap(running())
        store.stop(again)
        XCTAssertTrue(pump { running() == nil && store.pending.isEmpty }, "Stop leaves nothing running or pending")
        XCTAssertFalse(ProcessControl.isAlive(again.rootPid))
    }
}

extension ProcessFlowTests {
    /// A server whose project folder was deleted (a removed git worktree) keeps running, but cannot be started again
    /// from that folder. Restart must say so and leave it running, not stop it first and then fail to bring it back.
    func testRestartLeavesAServerRunningWhenItsFolderIsGone() throws {
        let site = directory.appendingPathComponent("site")
        var port: UInt16 = 0
        repeat { port = UInt16.random(in: 41_000...48_000) } while !Network.isPortFree(port)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1"]
        process.currentDirectoryURL = site
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        server = process

        let suite = "VibeKitTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ServerStore(settings: Settings(defaults: defaults), persistenceDirectory: directory.appendingPathComponent("support"),
                                logsDirectory: directory.appendingPathComponent("logs"))
        store.isPanelOpen = true
        store.start()
        func running() -> Server? { store.servers.first { $0.ports.contains { $0.port == port } } }
        XCTAssertTrue(pump { running()?.launch != nil }, "The scan finds the server")
        let original = try XCTUnwrap(running())

        try FileManager.default.removeItem(at: site)
        store.restart(original)
        XCTAssertTrue(pump { store.toast?.isError == true }, "Restart reports that it cannot start the server again")
        XCTAssertTrue(store.toast?.message.contains("no longer exists") ?? false, store.toast?.message ?? "")
        XCTAssertTrue(ProcessControl.isAlive(original.rootPid), "The running server is left alone")
        XCTAssertFalse(Network.isPortFree(port), "It still holds its port")
        XCTAssertNil(store.pending[original.id])
        XCTAssertFalse(store.recents.contains { $0.port == port })
    }

    /// A server whose executable was deleted or moved off PATH (such as a deleted virtualenv or cleaned build output)
    /// must stay running when Restart is clicked in the panel, both with a captured environment and when the shell
    /// environment has to be loaded first.
    func testRestartLeavesAServerRunningWhenItsExecutableIsGone() throws {
        let site = directory.appendingPathComponent("site")
        var port: UInt16 = 0
        repeat { port = UInt16.random(in: 41_000...48_000) } while !Network.isPortFree(port)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1"]
        process.currentDirectoryURL = site
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        server = process

        let suite = "VibeKitTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ServerStore(settings: Settings(defaults: defaults), persistenceDirectory: directory.appendingPathComponent("support"),
                                logsDirectory: directory.appendingPathComponent("logs"))
        store.isPanelOpen = true
        store.start()
        func running() -> Server? { store.servers.first { $0.ports.contains { $0.port == port } } }
        XCTAssertTrue(pump { running()?.launch != nil }, "The scan finds the server")
        let original = try XCTUnwrap(running())

        for env in [["PATH=/usr/bin:/bin"], nil] as [[String]?] {
            let missingName = "vk-missing-runtime-\(UUID().uuidString.prefix(8))"
            let missingPath = site.appendingPathComponent(missingName).path
            let brokenLaunch = LaunchSpec(executable: missingPath, arguments: [missingPath, "serve"],
                                          directory: site.path, viaShell: false, environment: env)
            let serverWithMissingRuntime = Server(
                id: original.id, pid: original.pid, rootPid: original.rootPid, listenerPids: original.listenerPids,
                startDate: original.startDate, ports: original.ports, framework: original.framework,
                project: original.project, processName: original.processName, executable: missingPath,
                command: original.command, directory: original.directory, launch: brokenLaunch,
                launcher: original.launcher
            )

            let previousToastID = store.toast?.id
            store.restart(serverWithMissingRuntime)
            XCTAssertTrue(pump { store.toast?.id != previousToastID && store.toast?.isError == true && store.pending[original.id] == nil },
                          "Restart should report the missing executable and clear pending (env: \(env == nil ? "nil" : "captured"))")
            XCTAssertTrue(store.toast?.message.contains("Could not find \(missingName)") ?? false,
                          store.toast?.message ?? "")
            XCTAssertTrue(ProcessControl.isAlive(original.rootPid),
                          "The running server must stay alive (env: \(env == nil ? "nil" : "captured"))")
            XCTAssertFalse(Network.isPortFree(port), "It still holds its port")
            XCTAssertFalse(store.recents.contains { $0.port == port })
        }
    }

    /// After a relaunch, Start from Recently Stopped has no saved environment, so it reads the login shell's. A read that
    /// timed out (a slow rc file just after login) was kept for the rest of the session, so every later start ran with
    /// the fallback PATH and could not find tools that nvm, fnm or mise put on it, until Vibe Kit quit.
    func testAShellReadThatFailedIsTriedAgainOnTheNextStart() throws {
        let site = directory.appendingPathComponent("site")
        let tools = directory.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let name = "vk-shell-only-\(UUID().uuidString.prefix(8))"
        let marker = directory.appendingPathComponent("ran")
        let tool = tools.appendingPathComponent(name)
        try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: tool, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(tool.path, 0o755), 0)

        let suite = "VibeKitTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ServerStore(settings: Settings(defaults: defaults), persistenceDirectory: directory.appendingPathComponent("support"),
                                logsDirectory: directory.appendingPathComponent("logs"))
        // The first read fails, as a timeout does. Later reads work, and only the shell's PATH has the tool.
        let reads = ReadCount()
        let shellPath = "PATH=\(tools.path):/usr/bin:/bin"
        store.readShellEnvironment = { reads.next() == 1 ? nil : [shellPath] }

        // The executable it ran from is gone, so the start looks the tool up on PATH again.
        let launch = LaunchSpec(executable: directory.appendingPathComponent("gone/\(name)").path, arguments: [name],
                                directory: site.path, viaShell: false, environment: nil)
        let recent = RecentServer(title: "Shell only", frameworkName: "Node.js", frameworkColor: nil, port: 4321, branch: nil,
                                  launch: launch, stoppedAt: Date())

        store.start(recent)
        XCTAssertTrue(pump(until: { store.toast?.isError == true && store.pending.isEmpty }, timeout: 5),
                      "Without the shell's PATH the tool is not found")
        XCTAssertTrue(store.toast?.message.contains("Could not find \(name)") ?? false, store.toast?.message ?? "")

        store.start(recent)
        XCTAssertTrue(pump(until: { FileManager.default.fileExists(atPath: marker.path) }, timeout: 5),
                      "The next start reads the shell again and finds the tool: \(store.toast?.message ?? "no message")")
        XCTAssertEqual(reads.count, 2)

        // A read that worked is kept, so the next start does not wait for the shell again.
        try FileManager.default.removeItem(at: marker)
        XCTAssertTrue(pump(until: { store.pending.isEmpty }, timeout: 5))
        store.start(recent)
        XCTAssertTrue(pump(until: { FileManager.default.fileExists(atPath: marker.path) }, timeout: 5))
        XCTAssertEqual(reads.count, 2)
    }
}

/// Counts shell reads from the start task, which does not run on the main actor.
private final class ReadCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func next() -> Int { lock.withLock { value += 1; return value } }
}
