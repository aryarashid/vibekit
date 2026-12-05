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

    /// A wrapper that spawns a child while handling SIGTERM and then exits cleanly before the grace period ends
    /// must not leave that child alive when `stop` returns `.stopped`.
    @Test func stopKillsAWorkerSpawnedBeforeTheRootExitsCleanly() async throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vibekit-grace-spawn-\(UUID().uuidString)")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", """
            trap '/bin/sleep 30 & echo $! > "$1"; /bin/sleep 1.5; exit 0' TERM
            echo ready > "$1.ready"
            while :; do /bin/sleep 0.1; done
            """, "sh", file.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let ready = URL(fileURLWithPath: file.path + ".ready")
        defer {
            kill(process.processIdentifier, SIGKILL)
            for pid in workerPids(file) { kill(pid, SIGKILL) }
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: ready)
        }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: ready.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        let started = try #require(LibProc.startDate(process.processIdentifier))

        let result = await ProcessControl.stop(root: process.processIdentifier, started: started, grace: 3)
        #expect(result == .stopped)
        let pids = workerPids(file)
        try #require(pids.count == 1, "the shell should have spawned its worker during SIGTERM handling")
        #expect(!ProcessControl.isAlive(process.processIdentifier))
        #expect(!ProcessControl.isAlive(pids[0]), "worker \(pids[0]) outlived its stopped server")
    }

    /// Every server Vibe Kit spawns (and every interactive terminal job) leads its own process group.
    /// A worker whose intermediate parent exited (reparenting it to PID 1) still shares that process group,
    /// so both `stop` and `forceKill` must terminate it instead of leaving it holding the port.
    @Test func stopAndForceKillCleanUpReparentedWorkersInTheProcessGroup() async throws {
        for useForceKill in [false, true] {
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vibekit-pgid-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let pidFile = dir.appendingPathComponent("worker.pid")
            let log = dir.appendingPathComponent("server.log")
            // Run a subshell that backgrounds `sleep 30` and exits immediately, reparenting `sleep 30` to PID 1
            // while keeping it in the spawned root's process group.
            let spec = LaunchSpec(
                executable: "/bin/sh",
                arguments: ["/bin/sh", "-c", "(/bin/sleep 30 & echo $! > \"$1\"); exec /bin/sleep 30", "sh", pidFile.path],
                directory: dir.path,
                viaShell: false,
                environment: nil
            )
            let spawned = try ProcessControl.spawn(spec, environment: ["PATH=/usr/bin:/bin"], log: log)
            defer {
                kill(spawned.pid, SIGKILL)
                for pid in workerPids(pidFile) { kill(pid, SIGKILL) }
                try? FileManager.default.removeItem(at: dir)
            }
            for _ in 0..<50 where workerPids(pidFile).isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            let worker = try #require(workerPids(pidFile).first)
            // Wait until the intermediate subshell exits and the worker is reparented to PID 1.
            for _ in 0..<50 where LibProc.shortInfo(worker)?.ppid != 1 {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(LibProc.shortInfo(worker)?.ppid == 1, "worker should be reparented to PID 1")
            try #require(LibProc.shortInfo(worker)?.pgid == spawned.pid, "worker should remain in root's process group")
            let started = try #require(LibProc.startDate(spawned.pid))

            if useForceKill {
                ProcessControl.forceKill(root: spawned.pid, started: started)
                for _ in 0..<100 where ProcessControl.isAlive(spawned.pid) || ProcessControl.isAlive(worker) {
                    try await Task.sleep(for: .milliseconds(20))
                }
            } else {
                let result = await ProcessControl.stop(root: spawned.pid, started: started, grace: 1.5)
                #expect(result == .stopped)
            }
            #expect(!ProcessControl.isAlive(spawned.pid))
            #expect(!ProcessControl.isAlive(worker), "reparented worker \(worker) survived \(useForceKill ? "forceKill" : "stop")")
        }
    }

    /// In a terminal pipeline (`serverA | serverB`), the first stage leads the shared process group and the second
    /// stage is its sibling under the same shell. Stopping or force-killing the first stage must still clean up its
    /// own reparented orphans (`ppid == 1`) without killing the unrelated live sibling in the same process group.
    @Test func stopAndForceKillLeavePipelineSiblingsInTheSameProcessGroupAlive() async throws {
        for useForceKill in [false, true] {
            let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vibekit-pipeline-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let pidsFile = dir.appendingPathComponent("pids")
            let orphanFile = dir.appendingPathComponent("orphan.pid")
            // Mimic a shell launching a two-stage pipeline: `first` leads the shared process group (`pgid == first`)
            // and spawns a reparented orphan worker; `sibling` shares `ppid` and `pgid == first` as a separate stage.
            let parent = Process()
            parent.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            parent.arguments = ["-c", """
                import os, subprocess, sys, time
                pids_path, orphan_path = sys.argv[1], sys.argv[2]
                first = subprocess.Popen(
                    ["/bin/sh", "-c", '(/bin/sleep 30 & echo $! > "$1"); exec /bin/sleep 30', "sh", orphan_path],
                    preexec_fn=lambda: os.setpgid(0, 0),
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                # Ensure `first` has created its process group before placing `sibling` in it.
                for _ in range(50):
                    try:
                        if os.getpgid(first.pid) == first.pid:
                            break
                    except ProcessLookupError:
                        break
                    time.sleep(0.01)
                sibling = subprocess.Popen(
                    ["/bin/sleep", "30"],
                    preexec_fn=lambda: os.setpgid(0, first.pid),
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                with open(pids_path, "w") as f:
                    f.write(f"{first.pid}\\n{sibling.pid}\\n")
                time.sleep(30)
                """, pidsFile.path, orphanFile.path]
            parent.standardOutput = FileHandle.nullDevice
            parent.standardError = FileHandle.nullDevice
            try parent.run()
            defer {
                kill(parent.processIdentifier, SIGKILL)
                for pid in workerPids(pidsFile) + workerPids(orphanFile) { kill(pid, SIGKILL) }
                try? FileManager.default.removeItem(at: dir)
            }
            for _ in 0..<100 where workerPids(pidsFile).count < 2 || workerPids(orphanFile).isEmpty {
                try await Task.sleep(for: .milliseconds(20))
            }
            let stagePids = workerPids(pidsFile)
            try #require(stagePids.count == 2)
            let first = stagePids[0], sibling = stagePids[1]
            let orphan = try #require(workerPids(orphanFile).first)
            // Wait until the intermediate subshell exits and the orphan is reparented to PID 1.
            for _ in 0..<50 where LibProc.shortInfo(orphan)?.ppid != 1 {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(LibProc.shortInfo(orphan)?.ppid == 1)
            try #require(LibProc.shortInfo(orphan)?.pgid == first)
            try #require(LibProc.shortInfo(sibling)?.ppid == parent.processIdentifier)
            try #require(LibProc.shortInfo(sibling)?.pgid == first)
            let started = try #require(LibProc.startDate(first))

            if useForceKill {
                ProcessControl.forceKill(root: first, started: started)
                for _ in 0..<100 where ProcessControl.isAlive(first) || ProcessControl.isAlive(orphan) {
                    try await Task.sleep(for: .milliseconds(20))
                }
            } else {
                let result = await ProcessControl.stop(root: first, started: started, grace: 1.5)
                #expect(result == .stopped)
            }
            #expect(!ProcessControl.isAlive(first))
            #expect(!ProcessControl.isAlive(orphan), "reparented orphan \(orphan) survived \(useForceKill ? "forceKill" : "stop")")
            #expect(ProcessControl.isAlive(sibling), "unrelated pipeline sibling \(sibling) was killed by \(useForceKill ? "forceKill" : "stop")")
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

    @Test func followsReparentedProcessGroupMembersUnlessLeaderPidWasReused() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let leader = ProcessControl.Identity(pid: 100, start: t0)
        // Leader 100 already exited, leaving a reparented worker 105 in pgid 100 plus its child 106 (in its own pgid),
        // alongside an unrelated live sibling 102 (and its child 103) from the same shell pipeline (ppid 50).
        let activeGroupTable: [pid_t: ProcessControl.TableEntry] = [
            50: .init(ppid: 1, pgid: 50, start: t0.addingTimeInterval(-100)),
            102: .init(ppid: 50, pgid: 100, start: t0.addingTimeInterval(1)),
            103: .init(ppid: 102, pgid: 100, start: t0.addingTimeInterval(2)),
            105: .init(ppid: 1, pgid: 100, start: t0.addingTimeInterval(2)),
            106: .init(ppid: 105, pgid: 106, start: t0.addingTimeInterval(3)),
            // Started before the leader, so not a descendant even if pgid matched.
            90: .init(ppid: 1, pgid: 100, start: t0.addingTimeInterval(-10)),
            // Unrelated process in another group.
            200: .init(ppid: 1, pgid: 200, start: t0.addingTimeInterval(4)),
        ]
        let grown = ProcessControl.grow([leader], group: leader, table: activeGroupTable)
        #expect(Set(grown.map(\.pid)) == [100, 105, 106])

        // If PID 100 now belongs to a newer process, never match processes in the new process's group.
        let reusedLeaderTable: [pid_t: ProcessControl.TableEntry] = [
            100: .init(ppid: 1, pgid: 100, start: t0.addingTimeInterval(30)),
            107: .init(ppid: 1, pgid: 100, start: t0.addingTimeInterval(31)),
        ]
        #expect(ProcessControl.grow([leader], group: leader, table: reusedLeaderTable) == [leader])
    }
}
