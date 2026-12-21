import Foundation
import Observation
import VibeKitCore

struct Workspace: Codable, Identifiable, Equatable {
    struct Member: Codable, Equatable, Identifiable {
        let entry: RecentServer
        let root: String?
        let worktree: String?
        // The concrete binary found by a workspace Start after a runtime upgrade.
        var recoveredExecutable: String?
        var id: String { entry.id }

        init?(_ server: Server) {
            guard server.category != .other, !server.isContainerControlled,
                  var spec = server.launch, !ServerStore.isTestRun(spec) else { return nil }
            spec.environment = nil
            entry = RecentServer(server, launch: spec, reason: .stopped, log: nil)
            root = server.project?.root
            worktree = server.project?.worktree
        }

        // Never adopt a different command just because it took over the same port or folder.
        func matches(_ server: Server) -> Bool {
            guard !server.isContainerControlled, server.category != .other,
                  server.primaryPort == entry.port, let launch = server.launch else { return false }
            let saved = entry.launch
            return (launch.executable == saved.executable || launch.executable == recoveredExecutable)
                && launch.arguments == saved.arguments && launch.directory == saved.directory
                && launch.viaShell == saved.viaShell && server.project?.root == root
                && server.project?.branch == entry.branch && server.project?.worktree == worktree
        }

        func checkCheckout() throws {
            try ProcessControl.checkFolder(entry.launch)
            if let root, let branch = entry.branch, ProjectResolver.resolve(root).branch != branch {
                throw CLIError("Switch \(entry.title) back to \(branch) first.")
            }
        }
    }

    let id: UUID
    let name: String
    var members: [Member]
    let workers: [String]

    init(name: String, servers: [Server], workers: [String] = []) throws {
        self.id = UUID()
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        members = servers.compactMap(Member.init)
        self.workers = workers.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        guard !self.name.isEmpty, !members.isEmpty, members.count == servers.count,
              Set(members.map(\.id)).count == members.count,
              Set(members.map(\.entry.port)).count == members.count else {
            throw CLIError("Choose a name and servers with distinct commands and ports.")
        }
        guard Set(self.workers).count == workers.count, workers.allSatisfy({ $0.hasPrefix("/") && Self.executable($0) }) else {
            throw CLIError("Use a different absolute path for each executable worker script.")
        }
    }

    static func executable(_ path: String) -> Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder)
            && !folder.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }

    enum Action: String, CaseIterable { case start = "Start", restart = "Restart", stop = "Stop" }

    struct Plan {
        var running: [Server] = []
        var missing: [RecentServer] = []
    }

    func plan(for action: Action, among servers: [Server], isFree: (UInt16) -> Bool = Network.isPortFree) throws -> Plan {
        var plan = Plan()
        for member in members {
            let entry = member.entry
            let candidates = servers.filter { $0.launch?.signature == entry.id }
            if candidates.count == 1, let server = candidates.first, member.matches(server) {
                plan.running.append(server)
            } else if !candidates.isEmpty {
                throw CLIError("Check the branch, command and port for \(entry.title) before continuing.")
            } else if action != .stop {
                guard !servers.contains(where: { $0.ports.contains { $0.port == entry.port } }), isFree(entry.port) else {
                    throw CLIError("Port \(entry.port) is taken. No changes made.")
                }
                plan.missing.append(entry)
            }
        }
        return plan
    }
}

// A worker does not have to open a port. Only manage processes we started in their own sessions.
struct WorkspaceWorker: Codable, Equatable {
    let pid: Int32
    let started: Date
    let log: URL
    var running: Bool {
        pid > 1 && LibProc.shortInfo(pid)?.pgid == pid &&
            LibProc.startDate(pid).map { abs($0.timeIntervalSince(started)) < 0.001 } == true
    }
}

@MainActor @Observable
final class WorkspaceLibrary {
    private(set) var saved: [Workspace] = []
    private(set) var workers: [String: WorkspaceWorker] = [:]
    private(set) var busy = false
    private(set) var readError = false
    // Scope by workspace as well as command. Two checkouts can use the same launch signature.
    @ObservationIgnored private var environments: [UUID: [String: [String]]] = [:]
    private let directory: URL

    init(directory: URL) {
        self.directory = directory
        do {
            saved = try read([Workspace].self, "workspaces.json") ?? []
            workers = try read([String: WorkspaceWorker].self, "workers.json") ?? [:]
            refresh()
        } catch { readError = true }
    }

    private func read<T: Decodable>(_ type: T.Type, _ name: String) throws -> T? {
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: directory.appendingPathComponent(name))) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private func write<T: Encodable>(_ value: T, _ name: String) throws {
        guard !readError else { throw CLIError("Could not read saved workspaces.") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    func refresh() { workers = workers.filter { $0.value.running } }

    func rememberEnvironment(of server: Server) {
        guard let launch = server.launch else { return }
        for workspace in saved where workspace.members.contains(where: { $0.matches(server) }) {
            environments[workspace.id, default: [:]][launch.signature] = launch.environment
        }
    }

    func demo(_ examples: [Workspace]) {
        saved = examples
        workers = [:]
        readError = false
    }

    func save(_ workspace: Workspace) throws {
        guard !saved.contains(where: { $0.name.localizedCaseInsensitiveCompare(workspace.name) == .orderedSame
            || !Set($0.workers).isDisjoint(with: workspace.workers) }) else {
            throw CLIError("A workspace already uses that name or worker.")
        }
        try write(saved + [workspace], "workspaces.json")
        saved.append(workspace)
    }

    func forget(_ workspace: Workspace) throws {
        guard !busy, workspace.workers.allSatisfy({ workers[$0] == nil }) else {
            throw CLIError("Stop the workspace workers first.")
        }
        let remaining = saved.filter { $0.id != workspace.id }
        try write(remaining, "workspaces.json")
        environments[workspace.id] = nil
        saved = remaining
    }

    func perform(_ action: Workspace.Action, on selection: Workspace, store: ServerStore) async throws {
        guard !store.isDemo, !busy, !readError, let index = saved.firstIndex(where: { $0.id == selection.id }),
              store.hasScanned, store.pending.isEmpty else { throw CLIError("Wait for the current operation to finish.") }
        let workspace = saved[index]
        busy = true
        defer { busy = false }
        let env = action == .stop ? [] : await store.loadShellEnvironment()
        guard store.pending.isEmpty else { throw CLIError("A server is still changing.") }
        refresh()
        let plan = try workspace.plan(for: action, among: store.servers)
        let captured = environments[workspace.id] ?? [:]
        var prepared = workspace
        if action != .stop {
            for (offset, member) in workspace.members.enumerated() {
                let live = plan.running.first(where: member.matches)
                if live != nil && action == .start { continue }
                try member.checkCheckout()
                let spec = live?.launch ?? member.entry.launch
                let environment = live == nil ? captured[member.id] ?? env : spec.environment ?? env
                let resolved = try ProcessControl.resolveCommand(spec, environment: environment)
                if !spec.viaShell, resolved.executable != spec.executable {
                    // proc_pidpath reports the target of a Homebrew symlink. Never use the
                    // candidate listener's own PATH to decide which process we may stop.
                    prepared.members[offset].recoveredExecutable =
                        URL(fileURLWithPath: resolved.executable).resolvingSymlinksInPath().path
                }
            }
            for path in workspace.workers where !Workspace.executable(path) {
                throw CLIError("Check the executable for \((path as NSString).lastPathComponent).")
            }
        }

        for path in workspace.workers {
            if let worker = workers[path] {
                if action == .start { continue }
                workers[path] = nil
                guard await ProcessControl.stop(root: worker.pid, started: worker.started) != .failed else {
                    workers[path] = worker
                    throw CLIError("Could not stop \((path as NSString).lastPathComponent).")
                }
                try write(workers, "workers.json")
            }
            if action != .stop {
                let spec = LaunchSpec(executable: path, arguments: [path], directory: (path as NSString).deletingLastPathComponent,
                                      viaShell: false, environment: nil)
                let folder = directory.appendingPathComponent("WorkerLogs")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                ServerStore.pruneLogs(in: folder, keep: Set(workers.values.map(\.log)), maxCount: 50)
                let log = folder.appendingPathComponent("\(UUID().uuidString).log")
                let process = try ProcessControl.spawn(spec, environment: env, log: log) { [weak self] pid, code in
                    Task { @MainActor in
                        guard let self, self.workers[path]?.pid == pid else { return }
                        self.workers[path] = nil
                        if code != 0 { store.show(Toast(message: "Worker exited (\(code)).", isError: true)) }
                    }
                }
                guard let started = LibProc.startDate(process.pid) else { throw CLIError("Worker exited during startup.") }
                workers[path] = WorkspaceWorker(pid: process.pid, started: started, log: log)
                do { try write(workers, "workers.json") }
                catch {
                    _ = await ProcessControl.stop(root: process.pid, started: started)
                    refresh()
                    throw error
                }
            }
        }
        // A worker may take seconds to exit. Never act on a listener that changed during that wait.
        let latest = try workspace.plan(for: action, among: store.servers)
        guard store.pending.isEmpty, latest.running.map(\.id) == plan.running.map(\.id) else {
            throw CLIError("Servers changed while managing workers. Review the group and try again.")
        }
        if prepared != workspace {
            var updated = saved
            updated[index] = prepared
            try write(updated, "workspaces.json")
            saved = updated
        }
        for server in latest.running {
            switch action {
            case .stop: store.stop(server)
            case .restart: store.restart(server)
            case .start: break
            }
        }
        for entry in latest.missing { store.start(entry, environment: captured[entry.id] ?? env) }
    }
}
