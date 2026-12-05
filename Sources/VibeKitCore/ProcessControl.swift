import Darwin
import Foundation

public enum ProcessControl {
    public enum StopResult: Sendable {
        case stopped
        case forced
        case failed
    }

    /// Sends SIGTERM to `root` and everything under it, like Ctrl-C in the terminal that started it,
    /// then SIGKILL to whatever is still alive after `grace` seconds.
    /// `started` is the root's start time from the scan. If the PID now belongs to another process, nothing is signalled.
    public static func stop(root: pid_t, started: Date, grace: TimeInterval = 4) async -> StopResult {
        var (tree, group) = identitiesAndGroup(of: root, started: started)
        guard !tree.isEmpty else { return .stopped }
        var signalled = Set<Identity>()
        func termNew() {
            for process in tree where process.isAlive && signalled.insert(process).inserted {
                Darwin.kill(process.pid, SIGTERM)
            }
        }
        termNew()

        let deadline = ContinuousClock.now + .seconds(max(0, grace))
        while ContinuousClock.now < deadline {
            tree = grow(tree, group: group, table: table())
            termNew()
            if !tree.contains(where: \.isAlive) {
                // Re-check once after everything appears gone: a process may have forked right before exiting.
                tree = grow(tree, group: group, table: table())
                termNew()
                if !tree.contains(where: \.isAlive) { return .stopped }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // Check once more before escalating to SIGKILL in case everything exited cleanly during the final sleep.
        tree = grow(tree, group: group, table: table())
        if !tree.contains(where: \.isAlive) { return .stopped }
        // A watcher that survives SIGTERM may have started a new worker since the tree was read, so `killTree` reads it again.
        let killed = killTree(tree, group: group)
        try? await Task.sleep(for: .milliseconds(200))
        return killed.contains(where: \.isAlive) ? .failed : .forced
    }

    /// SIGKILL the whole tree immediately.
    public static func forceKill(root: pid_t, started: Date) {
        let (tree, group) = identitiesAndGroup(of: root, started: started)
        _ = killTree(tree, group: group)
    }

    /// SIGKILLs `known`, every descendant they have now, and (when `group` is set) any reparented survivor in `group`,
    /// returning everything it signalled.
    /// A live parent can fork between reading the tree and killing it, and its new child would be reparented to launchd
    /// and keep the port. So freeze the tree first: a stopped process cannot fork. Then read it again until a pass finds
    /// no one new, and kill it all. `isAlive` checks the start time, so a PID reused meanwhile is left alone.
    static func killTree(_ known: [Identity], group: Identity? = nil, rounds: Int = 8) -> [Identity] {
        var tree = known
        for _ in 0..<rounds {
            for process in tree where process.isAlive { Darwin.kill(process.pid, SIGSTOP) }
            let grown = grow(tree, group: group, table: table())
            if grown.count == tree.count { break }
            tree = grown
        }
        for process in tree where process.isAlive { Darwin.kill(process.pid, SIGKILL) }
        // Never leave something we could not kill frozen.
        for process in tree where process.isAlive { Darwin.kill(process.pid, SIGCONT) }
        return tree
    }

    struct TableEntry {
        let ppid: pid_t
        let pgid: pid_t
        let start: Date
    }

    /// `known` plus every descendant in `table` of a known process that is still the one we knew.
    static func grow(_ known: [Identity], table: [pid_t: (ppid: pid_t, start: Date)]) -> [Identity] {
        grow(known, group: nil, table: table.mapValues { TableEntry(ppid: $0.ppid, pgid: 0, start: $0.start) })
    }

    /// `known` plus every descendant in `table` of a known process that is still the one we knew, and any reparented
    /// orphan (`ppid == 1`) in `group` that started at or after `group.start`.
    static func grow(_ known: [Identity], group: Identity? = nil, table: [pid_t: TableEntry]) -> [Identity] {
        var result = known
        var seen = Set(known)
        func appendTree(of pid: pid_t) {
            for member in tree(of: pid, table: table) where seen.insert(member).inserted {
                result.append(member)
            }
        }
        for process in known where table[process.pid]?.start == process.start {
            appendTree(of: process.pid)
        }
        // Only follow reparented orphans (`ppid == 1`) in `group` while `group.pid` is either gone or still the
        // original leader, never live unrelated siblings in the same process group (such as another stage of a
        // terminal pipeline) or a reused PID's new group.
        if let group, table[group.pid] == nil || table[group.pid]?.start == group.start {
            for (pid, entry) in table where entry.ppid == 1 && entry.pgid == group.pid && entry.start >= group.start {
                appendTree(of: pid)
            }
        }
        return result
    }

    /// Parent, process group, and start time of every process we can see, from one read per process.
    /// Excludes this process so a CLI or hook inside a server's tree or group never signals itself.
    private static func table() -> [pid_t: TableEntry] {
        let ownPid = getpid()
        var table: [pid_t: TableEntry] = [:]
        for pid in LibProc.userPids() where pid != ownPid {
            if let info = LibProc.processInfo(pid) {
                table[pid] = TableEntry(ppid: info.ppid, pgid: info.pgid, start: info.start)
            }
        }
        return table
    }

    /// A PID and its start time. PIDs get reused, the pair does not.
    struct Identity: Hashable {
        let pid: pid_t
        let start: Date
        var isAlive: Bool { ProcessControl.isAlive(pid) && LibProc.startDate(pid) == start }
    }

    /// The tree under `root`, or nothing if `root` is no longer the process that started at `started`.
    static func identities(of root: pid_t, started: Date) -> [Identity] {
        identitiesAndGroup(of: root, started: started).tree
    }

    /// The tree under `root`, plus `root` as a process group leader when it leads its own process group.
    private static func identitiesAndGroup(of root: pid_t, started: Date) -> (tree: [Identity], group: Identity?) {
        func matchesRoot(_ date: Date?) -> Bool { date.map { abs($0.timeIntervalSince(started)) < 0.001 } ?? false }
        guard root != getpid(), matchesRoot(LibProc.startDate(root)) else { return ([], nil) }
        // Parent, process group and start time come from one read per process. Reading the tree first and start times
        // after would let a child that exits in between hand its PID, and its place in the tree, to an unrelated process.
        let snapshot = table()
        // Verify the snapshot saw the original root and that `root` was not replaced by a different process meanwhile
        // (nil means `root` just exited after the snapshot, in which case surviving children/group still need cleanup).
        guard let rootEntry = snapshot[root], matchesRoot(rootEntry.start),
              LibProc.startDate(root).map({ abs($0.timeIntervalSince(started)) < 0.001 }) ?? true else { return ([], nil) }
        // Only follow reparented orphans in `root`'s process group when `root` leads its own process group AND either
        // leads its own session (`setsid`, as every Vibe Kit launch does) or still has a live parent (`ppid != 1`).
        // If `root` has `ppid == 1` without leading its own session (such as a terminal pipeline whose shell closed),
        // siblings in the same process group also have `ppid == 1`, so skip group matching.
        let canFollowOrphans = rootEntry.pgid == root && (rootEntry.ppid != 1 || Darwin.getsid(root) == root)
        let group = canFollowOrphans ? Identity(pid: root, start: rootEntry.start) : nil
        let initial = tree(of: root, table: snapshot)
        return (grow(initial, group: group, table: snapshot), group)
    }

    /// `root` and its descendants in `table`. A child that started before its parent is a reused PID, not a child.
    static func tree(of root: pid_t, table: [pid_t: (ppid: pid_t, start: Date)]) -> [Identity] {
        tree(of: root, table: table.mapValues { TableEntry(ppid: $0.ppid, pgid: 0, start: $0.start) })
    }

    /// `root` and its descendants in `table`. A child that started before its parent is a reused PID, not a child.
    static func tree(of root: pid_t, table: [pid_t: TableEntry]) -> [Identity] {
        var children: [pid_t: [pid_t]] = [:]
        for (pid, entry) in table where pid != root { children[entry.ppid, default: []].append(pid) }
        guard let rootEntry = table[root] else { return [] }
        var result = [Identity(pid: root, start: rootEntry.start)]
        var visited: Set<pid_t> = [root]
        var index = 0
        while index < result.count {
            let parent = result[index]
            for child in children[parent.pid] ?? [] {
                guard let entry = table[child], entry.start >= parent.start, visited.insert(child).inserted else { continue }
                result.append(Identity(pid: child, start: entry.start))
            }
            index += 1
        }
        return result
    }

    /// True for a live process. Zombies count as dead.
    public static func isAlive(_ pid: pid_t) -> Bool {
        guard Darwin.kill(pid, 0) == 0 || errno == EPERM else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status != UInt32(SZOMB)
    }

    public struct Spawned: Sendable {
        public let pid: pid_t
    }

    public enum SpawnError: Error, LocalizedError {
        case executableNotFound(String)
        case folderMissing(String)
        case failed(Int32)

        public var errorDescription: String? {
            switch self {
            case .executableNotFound(let name): "Could not find \(name) on PATH."
            case .folderMissing(let path): "Its folder \(path) no longer exists."
            case .failed(let code): "Launch failed: \(String(cString: strerror(code)))."
            }
        }
    }

    /// Throws when `spec` cannot start because its folder is gone, such as a removed git worktree. A restart calls
    /// this before it stops the server, so a server that still runs is not stopped for good.
    public static func checkFolder(_ spec: LaunchSpec) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: spec.directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SpawnError.folderMissing(spec.directory)
        }
    }

    /// Resolves the binary and exact `argv` to execute for `spec`, preserving `argv[0]` so symlink-dispatched
    /// executables (such as Python virtualenvs) keep their identity. Called before stopping on restart so a missing
    /// runtime is reported without stopping the running server first.
    public static func resolveCommand(_ spec: LaunchSpec, environment: [String]) throws -> (executable: String, argv: [String]) {
        if spec.viaShell {
            return ("/bin/sh", ["/bin/sh", "-c", "exec " + spec.arguments.joined(separator: " ")])
        } else if FileManager.default.isExecutableFile(atPath: spec.executable) {
            return (spec.executable, spec.arguments.isEmpty ? [spec.executable] : spec.arguments)
        } else {
            // The runtime moved (a Homebrew upgrade, a new nvm version): find it on PATH again.
            let name = (spec.arguments.first.map { ($0 as NSString).lastPathComponent }) ?? (spec.executable as NSString).lastPathComponent
            guard let found = which(name, environment: environment) else { throw SpawnError.executableNotFound(name) }
            return (found, spec.arguments.isEmpty ? [found] : spec.arguments)
        }
    }

    /// Starts `spec` in its own session with output going to `log`.
    /// `onExit` gets the PID and exit code when the process ends (128 + signal number when a signal ended it).
    public static func spawn(_ spec: LaunchSpec, environment: [String], log: URL,
                             onExit: @escaping @Sendable (_ pid: pid_t, _ code: Int32) -> Void = { _, _ in }) throws -> Spawned {
        try checkFolder(spec)
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)

        var env = environment
        if !env.contains(where: { $0.hasPrefix("FORCE_COLOR=") }) { env.append("FORCE_COLOR=1") }
        env.removeAll { $0.hasPrefix("PWD=") }
        env.append("PWD=\(spec.directory)")

        let (executable, argv) = try resolveCommand(spec, environment: env)

        let input = try openStdin(in: log.deletingLastPathComponent())
        defer { close(input) }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, input, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        posix_spawn_file_actions_addchdir_np(&actions, spec.directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attributes, &all)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attributes, &none)

        var pid: pid_t = 0
        let status = withCStrings(argv) { argvPointer in
            withCStrings(env) { envPointer in
                posix_spawn(&pid, executable, &actions, &attributes, argvPointer, envPointer)
            }
        }
        guard status == 0 else { throw SpawnError.failed(status) }
        reapWhenDone(pid, onExit: onExit)
        return Spawned(pid: pid)
    }

    /// A stdin that never reaches end of file. Some servers (Create React App) exit when stdin closes, and a pipe whose
    /// writer Vibe Kit holds closes when Vibe Kit quits, crashes or relaunches for an update. A FIFO opened for reading
    /// and writing is its own writer, so the server keeps it open itself. The name is removed at once; only the open
    /// descriptor remains.
    static func openStdin(in directory: URL) throws -> Int32 {
        let fifo = directory.appendingPathComponent(".stdin-\(UUID().uuidString)")
        guard mkfifo(fifo.path, 0o600) == 0 else { throw SpawnError.failed(errno) }
        let fd = open(fifo.path, O_RDWR | O_CLOEXEC)
        let openError = errno
        unlink(fifo.path)
        guard fd >= 0 else { throw SpawnError.failed(openError) }
        return fd
    }

    /// We are the parent of spawned servers, so we must reap them or they linger as zombies.
    private static func reapWhenDone(_ pid: pid_t, onExit: @escaping @Sendable (pid_t, Int32) -> Void) {
        let queue = DispatchQueue(label: "dev.vibekit.reap.\(pid)", qos: .utility)
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        let state = ReapState()
        let reap: @Sendable (_ block: Bool) -> Void = { block in
            guard !state.done else { return }
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, block ? 0 : WNOHANG) } while result == -1 && errno == EINTR
            guard result == pid else { return }
            state.done = true
            source.cancel()
            onExit(pid, exitCode(status))
        }
        // The exit event can arrive a moment before the child becomes a zombie, and it fires only once,
        // so this wait blocks until the child can be reaped. Both paths run on the same serial queue.
        source.setEventHandler { reap(true) }
        source.resume()
        // The process may have exited before the source was armed.
        queue.async { reap(false) }
    }

    private final class ReapState: @unchecked Sendable {
        var done = false
    }

    /// Decodes a `waitpid` status: the exit code, or 128 + the signal number, like a shell's `$?`.
    static func exitCode(_ status: Int32) -> Int32 {
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }

    public static func which(_ name: String, environment: [String]) -> String? {
        if name.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: name) ? name : nil }
        let path = environment.first { $0.hasPrefix("PATH=") }.map { String($0.dropFirst(5)) } ?? "/usr/bin:/bin"
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer { pointers.forEach { free($0) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}

/// The user's login shell environment, for starting servers whose original environment is gone.
public enum ShellEnvironment {
    /// The login shell's environment, or `fallback()` when it could not be read.
    public static func load(timeout: TimeInterval = 6) async -> [String] {
        await read(timeout: timeout) ?? fallback()
    }

    /// The login shell's environment, or nil when the shell timed out, failed or printed no PATH. Unlike `load`, a
    /// caller can tell the fallback apart from a real read, so it never keeps the fallback in place of the real one.
    public static func read(timeout: TimeInterval = 6) async -> [String]? {
        // A thread of its own, not a shared pool's: the read blocks for up to `timeout`.
        await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: read(shell: nil, timeout: timeout)) }.start()
        }
    }

    /// `shell` is the user's `$SHELL` unless a test passes its own.
    static func load(shell: String?, timeout: TimeInterval) -> [String] {
        read(shell: shell, timeout: timeout) ?? fallback()
    }

    static func read(shell: String?, timeout: TimeInterval) -> [String]? {
        let shell = shell ?? ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let marker = "__VIBEKIT_ENV__"
        let endMarker = "__VIBEKIT_ENV_END__"
        // `env -0` ends its last entry with a NUL, so the end marker is matched together with it.
        let end = Data([0] + Array((endMarker + "\n").utf8))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // Interactive login shell, so PATH changes in .zshrc (nvm, fnm, mise, asdf) are included. The end marker says
        // the environment is all here: something the rc file started in the background can hold stdout open long
        // after the shell exits, so end of file may not come. The last command replaces the shell, so a login zsh
        // never runs `.zlogout` or exit hooks, which could hang or stop something the rc file just started.
        process.arguments = ["-ilc", "printf '\\n\(marker)\\n'; /usr/bin/env -0; exec /usr/bin/printf '\(endMarker)\\n'"]
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var env: [String]?
        do {
            try process.run()
            let started = LibProc.startDate(process.processIdentifier)
            let deadline = DispatchTime.now() + timeout
            let group = DispatchGroup()
            group.enter()
            let box = DataBox()
            // The reader blocks until the end marker or end of file, so it gets a thread of its own. On Dispatch's
            // shared pool it waited behind other blocked work while the environment sat unread in the pipe, and the
            // read timed out and fell back even though the shell had answered at once.
            Thread {
                let descriptor = output.fileHandleForReading.fileDescriptor
                var data = Data()
                var finished = false
                func finish() {
                    guard !finished else { return }
                    finished = true
                    box.data = data
                    group.leave()
                }
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { break }
                    // Keep reading after the end marker and discard it, so a background job that writes to stdout
                    // later is not killed by SIGPIPE.
                    guard !finished else { continue }
                    let searchFrom = max(0, data.count - end.count + 1)
                    data.append(contentsOf: buffer[..<count])
                    if data.range(of: end, in: searchFrom..<data.count) != nil { finish() }
                }
                finish()
            }.start()
            if group.wait(timeout: deadline) == .timedOut {
                // An interactive zsh ignores SIGTERM, and whatever its rc file is stuck on is a child of it. Kill the
                // whole tree so neither outlives the timeout, and the pipe closes so the reader thread ends too.
                if let started { ProcessControl.forceKill(root: process.processIdentifier, started: started) } else { process.terminate() }
                return nil
            }
            let data = box.data
            if let range = data.range(of: Data((marker + "\n").utf8)) {
                var body = data[range.upperBound...]
                if let stop = body.range(of: end) { body = body[..<stop.lowerBound] }
                let entries = body.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                    .filter { $0.contains("=") && !$0.hasPrefix("\n") }
                if entries.contains(where: { $0.hasPrefix("PATH=") }) { env = entries }
            }
        } catch {}
        return env
    }

    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    /// Our own environment plus the usual places developer tools live.
    public static func fallback() -> [String] {
        var env = ProcessInfo.processInfo.environment
        let home = NSHomeDirectory()
        let extra = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.bun/bin",
                     "\(home)/.cargo/bin", "\(home)/.deno/bin", "\(home)/go/bin", "\(home)/.volta/bin"]
        let current = env["PATH"]?.split(separator: ":").map(String.init) ?? ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        env["PATH"] = (extra.filter { !current.contains($0) } + current).joined(separator: ":")
        return env.map { "\($0.key)=\($0.value)" }
    }
}
