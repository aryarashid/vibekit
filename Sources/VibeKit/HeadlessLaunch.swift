import Darwin
import Foundation
import VibeKitCore

enum HeadlessLaunch {
    /// Restarts `server` through `ProcessControl.spawn`, so headless CLI and MCP restarts preserve `argv[0]`
    /// (needed for Python virtualenvs and symlink-dispatched binaries), run in their own detached session, keep
    /// stdin open on a self-owned FIFO, and reap exited children in long-lived MCP processes.
    static func restart(_ spec: LaunchSpec, server: Server, support: URL, logs: URL) async throws -> ManagedProcess {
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
        try await stop(server, support: support) {
            pid = try ProcessControl.spawn(spec, environment: env, log: log).pid
            launched = true
        }
        guard let started = LibProc.startDate(pid) else { throw CLIError("Restart exited before registration. Log: \(log.path)") }
        let owner = ManagedProcess.LogOwner(title: server.title, ports: server.ports.map(\.port),
                                           directory: server.project?.folder ?? spec.directory)
        let record = ManagedProcess(pid: pid, started: started, log: log, owner: owner)
        do {
            try registry.update { entries in
                entries.removeValue(forKey: server.id)
                entries["\(pid)-\(Int(started.timeIntervalSince1970))"] = record
            }
        } catch { throw CLIError("Started PID \(pid), but could not save its log path: \(log.path). \(error.localizedDescription)") }
        return record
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
