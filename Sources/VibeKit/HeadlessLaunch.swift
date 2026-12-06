import Darwin
import Foundation
import VibeKitCore

enum HeadlessLaunch {
    /// Restarts `server` through `ProcessControl.spawn`, so headless CLI and MCP restarts preserve `argv[0]`
    /// (needed for Python virtualenvs and symlink-dispatched binaries), run in their own detached session, keep
    /// stdin open on a self-owned FIFO, and reap exited children in long-lived MCP processes.
    ///
    /// It returns once the new server listens on a port, or once `startupWait` passes with it still running, since
    /// some servers take a while to bind. A server that exits first throws with its exit code and the end of its log,
    /// as the panel does, rather than reporting a restart while nothing runs.
    static func restart(_ spec: LaunchSpec, server: Server, support: URL, logs: URL,
                        startupWait: Duration = .seconds(10)) async throws -> ManagedProcess {
        // Before anything is stopped: a server whose folder is gone keeps running rather than being stopped for good.
        do { try ProcessControl.checkFolder(spec) } catch {
            throw CLIError("Could not restart \(server.title). \(error.localizedDescription)")
        }
        let registry = ManagedRegistry(directory: support)
        _ = try registry.load()
        let fm = FileManager.default
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        var environment = spec.environment
        if environment == nil { environment = await ShellEnvironment.load() }
        let entries = environment ?? ShellEnvironment.fallback()
        var env = entries.filter { $0.contains("=") && !$0.hasPrefix("VIBEKIT_MANAGED=") && !$0.hasPrefix("XPC_SERVICE_NAME=") }
        env.append("VIBEKIT_MANAGED=1")
        env.append("XPC_SERVICE_NAME=0")
        // Verify the runtime can still be resolved before stopping the running server.
        _ = try ProcessControl.resolveCommand(spec, environment: env)

        let log = logs.appendingPathComponent("server-\(server.primaryPort)-\(UUID()).log")
        let fd = open(log.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        close(fd)

        var launched = false
        defer { if !launched { try? fm.removeItem(at: log) } }
        var pid: pid_t = 0
        let exitStatus = ExitStatus()
        var spawnedAt = Date()
        try await stop(server, support: support) {
            spawnedAt = Date()
            pid = try ProcessControl.spawn(spec, environment: env, log: log) { _, code in exitStatus.record(code) }.pid
            launched = true
        }
        let deadline = ContinuousClock.now + startupWait
        // A server that exits at once may already be reaped. Register it anyway, so `vibekit logs` finds its log.
        let started = LibProc.startDate(pid) ?? spawnedAt
        let owner = ManagedProcess.LogOwner(title: server.title, ports: server.ports.map(\.port),
                                           directory: server.project?.folder ?? spec.directory)
        let record = ManagedProcess(pid: pid, started: started, log: log, owner: owner)
        var keep: [URL] = [log]
        do {
            try registry.update { entries in
                // An open panel may not have seen a server in here stop yet, and saves its log to Recently Stopped once
                // it does. So this restart deletes no log the registry names now; a dropped entry's log goes next time.
                keep += entries.values.map(\.log)
                // Only the panel dropped finished entries, so with it closed headless ones piled up, and a dead one for
                // another project on the same port kept `vibekit logs <port>` ambiguous. The panel's own entries (no
                // owner) stay for it: it copies their logs to Recently Stopped before it drops them.
                entries = entries.filter { $0.value.owner == nil || ManagedRegistry.isCurrent($0.value) }
                entries.removeValue(forKey: server.id)
                entries["\(pid)-\(Int(started.timeIntervalSince1970))"] = record
            }
        } catch { throw CLIError("Started PID \(pid), but could not save its log path: \(log.path). \(error.localizedDescription)") }
        pruneLogs(in: logs, keep: keep, support: support)
        if let code = await exitBeforeListening(pid, ports: server.ports.map(\.port), exit: exitStatus, deadline: deadline) {
            let what = code == 0 ? "exited before it opened a port" : "exited with code \(code)"
            let tail = ((try? ListCommand.tail(log, lines: 5)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            throw CLIError("\(server.title) \(what) after restarting. Log: \(log.path)" + (tail.isEmpty ? "" : "\n" + tail))
        }
        // A launcher that forks its server (`mongod --fork`, `memcached -d`) exits, and the scan then names the server
        // by the child that listens. Its output is in this log, so record the log under the child too, or `vibekit
        // logs`, MCP and the panel cannot find it by the server's port, PID or id.
        let launcherExited = exitStatus.code != nil
        let children = forkedListeners(of: pid, started: started, ports: server.ports.map(\.port), launcherExited: launcherExited)
        guard !children.isEmpty else { return record }
        let records = children.map { ManagedProcess(pid: $0.pid, started: $0.start, log: log, owner: owner) }
        do {
            try registry.update { entries in
                for child in records { entries["\(child.pid)-\(Int(child.started.timeIntervalSince1970))"] = child }
            }
        } catch {
            throw CLIError("Started PID \(records[0].pid), but could not save its log path: \(log.path). \(error.localizedDescription)")
        }
        // The launcher is gone, so its PID names nothing to stop or read. Report the one that runs.
        return launcherExited ? records[0] : record
    }

    /// Processes started by this restart that listen but are not `launcher`, earliest first: listeners under the
    /// launcher while it runs, and once it has exited, processes started after it that hold one of `ports`. The port
    /// alone is not enough: an older process on it, such as one the stop just ended, started before the launcher.
    private static func forkedListeners(of launcher: pid_t, started: Date, ports: [UInt16],
                                        launcherExited: Bool) -> [(pid: pid_t, start: Date)] {
        // An exited launcher's PID could already belong to someone else, so its tree is read only while it runs.
        var pids = launcherExited ? [] : Set(PortScanner.processTree(of: launcher).filter { !LibProc.listeningSockets($0).isEmpty })
        if launcherExited {
            let own = getpid()
            for candidate in LibProc.userPids() where candidate != own
                && LibProc.listeningSockets(candidate).contains(where: { ports.contains($0.port) }) {
                pids.insert(candidate)
            }
        }
        pids.remove(launcher)
        return pids.compactMap { pid in LibProc.startDate(pid).flatMap { $0 >= started ? (pid, $0) : nil } }
            .sorted { ($0.start, $0.pid) < ($1.start, $1.pid) }
    }

    /// Each headless restart writes a new log, and the panel prunes old ones only when it starts. Prune by the panel's
    /// rule, keeping `keep` and what Recently Stopped still points at. A Recently Stopped list that cannot be read could
    /// name any log, so then nothing is removed.
    private static func pruneLogs(in logs: URL, keep: [URL], support: URL) {
        guard let recents = try? RecentServer.loadList(from: support.appendingPathComponent("recents.json")) else { return }
        ServerStore.pruneLogs(in: logs, keep: Set(keep + recents.compactMap(\.log)))
    }

    /// The exit code if `pid` exits before it or a process under it listens on a port, nil once one listens or
    /// `deadline` passes with it still running. A launcher that forks its server and exits 0 (`mongod --fork`,
    /// `memcached -d`) leaves the listener outside this tree, so after a clean exit it waits for one of `ports`
    /// to be held again, and fails only if none is by `deadline`.
    private static func exitBeforeListening(_ pid: pid_t, ports: [UInt16], exit: ExitStatus,
                                            deadline: ContinuousClock.Instant) async -> Int32? {
        while true {
            switch exit.code {
            case nil:
                if PortScanner.processTree(of: pid).contains(where: { !LibProc.listeningSockets($0).isEmpty }) { return nil }
            case 0?:
                if ports.contains(where: { !Network.isPortFree($0) }) { return nil }
            case let code?:
                return code
            }
            guard ContinuousClock.now < deadline else { return exit.code }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Set from the reaper's queue when the restarted server exits. Only the reaper sees the exit status.
    private final class ExitStatus: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int32?
        var code: Int32? { lock.withLock { value } }
        func record(_ code: Int32) { lock.withLock { value = code } }
    }

    /// A second CLI that resolved the same old PID must not launch another copy after the first stopped it.
    static func stop(_ server: Server, support: URL, afterStop: () throws -> Void = {}) async throws {
        if server.isContainerControlled {
            let detail = server.containerName.map { "runs inside container '\($0)'" } ?? "is a container runtime"
            throw CLIError("\(server.title) \(detail). Stop or restart containers with docker or orb instead.")
        }
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let lockFile = support.appendingPathComponent(".control-\(server.id).lock")
        let fd = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CLIError("Another operation is controlling \(server.title).") }
        defer { unlink(lockFile.path) }
        guard LibProc.startDate(server.rootPid) == server.startDate else { throw CLIError("The selected process has already exited.") }
        guard await ProcessControl.stop(root: server.rootPid, started: server.startDate) != .failed else {
            throw CLIError("Could not stop \(server.title) (PID \(server.rootPid)).")
        }
        try afterStop()
    }
}
