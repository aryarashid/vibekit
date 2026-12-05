import Darwin
import Foundation
import Testing
@testable import VibeKitCore

/// A watcher that survives SIGTERM and starts its worker again (nodemon, `cargo watch`, a shell loop) must not leave
/// that new worker running after Stop. The worker is forked after the tree was first read.
@Suite("Stopping a respawning server", .serialized, .timeLimit(.minutes(1)))
struct ProcessStopTests {
    /// A shell that catches SIGTERM and starts a new `sleep` each time its worker dies. Every worker PID goes to `pids`.
    private func respawner(pids: URL) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "trap 'true' TERM; while :; do /bin/sleep 30 & echo $! >> \"$1\"; wait $!; done", "sh", pids.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    private func workerPids(_ file: URL) -> [pid_t] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }

    private func run(_ stop: (pid_t, Date) async -> Void) async throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vibekit-respawn-\(UUID().uuidString)")
        let process = try respawner(pids: file)
        defer {
            kill(process.processIdentifier, SIGKILL)
            for pid in workerPids(file) { kill(pid, SIGKILL) }
            try? FileManager.default.removeItem(at: file)
        }
        for _ in 0..<50 where workerPids(file).isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!workerPids(file).isEmpty)
        let started = try #require(LibProc.startDate(process.processIdentifier))

        await stop(process.processIdentifier, started)
        try await Task.sleep(for: .milliseconds(300))

        #expect(workerPids(file).count >= 2, "the shell should have started another worker after SIGTERM")
        for pid in workerPids(file) {
            #expect(!ProcessControl.isAlive(pid), "worker \(pid) outlived its server")
        }
        #expect(!ProcessControl.isAlive(process.processIdentifier))
    }

    @Test func stopKillsAWorkerStartedDuringTheGracePeriod() async throws {
        try await run { pid, started in
            let result = await ProcessControl.stop(root: pid, started: started, grace: 0.5)
            #expect(result == .forced)
        }
    }
}

@Suite("Growing a process tree")
struct ProcessTreeGrowthTests {
    @Test func addsChildrenStartedSinceTheFirstReadButNotReusedPids() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let known = [ProcessControl.Identity(pid: 100, start: t0), ProcessControl.Identity(pid: 101, start: t0.addingTimeInterval(1))]
        let table: [pid_t: (ppid: pid_t, start: Date)] = [
            100: (1, t0),
            101: (100, t0.addingTimeInterval(1)),
            // Forked by 100 after the first read.
            102: (100, t0.addingTimeInterval(5)),
            103: (102, t0.addingTimeInterval(6)),
            // Its parent PID is 101's, but it started first, so 101 was reused and this is not a child.
            200: (101, t0.addingTimeInterval(-50)),
            300: (1, t0.addingTimeInterval(7)),
        ]
        let grown = ProcessControl.grow(known, table: table)
        #expect(Set(grown.map(\.pid)) == [100, 101, 102, 103])
        #expect(grown.count == 4)
    }

    @Test func doesNotFollowAKnownPidThatNowBelongsToAnotherProcess() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let known = [ProcessControl.Identity(pid: 100, start: t0)]
        // 100 exited and its PID went to an unrelated process, whose children are not ours.
        let table: [pid_t: (ppid: pid_t, start: Date)] = [
            100: (1, t0.addingTimeInterval(30)),
            101: (100, t0.addingTimeInterval(31)),
        ]
        #expect(ProcessControl.grow(known, table: table).map(\.pid) == [100])
    }
}
