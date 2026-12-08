import Darwin
import Foundation

/// Finds every TCP listener owned by the current user and groups them into servers.
/// Not thread safe: call it from one serial queue.
public final class PortScanner: @unchecked Sendable {
    public let classifier: Classifier
    private let ownPid = getpid()
    private var cache: [pid_t: Inspected] = [:]
    private var classified: [pid_t: (start: Date, framework: Framework)] = [:]
    private var cpuSamples: [pid_t: (cpu: UInt64, wall: UInt64)] = [:]
    private let sockets = LibProc.SocketLister()
    /// Monotonic time for the scan's sweep and young-process windows. Replaced in tests.
    var clock: () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    public init(classifier: Classifier = Classifier()) {
        self.classifier = classifier
    }

    private struct Known {
        var info: LibProc.ShortInfo
        let firstSeen: UInt64
        var ports: [PortBinding]
        /// Apps and tools are hidden by default, so their sockets only get rechecked on a sweep.
        var isOther = false
        /// When its sockets last showed a listening port, 0 if never.
        var lastListened: UInt64 = 0
    }

    private var known: [pid_t: Known] = [:]
    /// Counters for `--bench`.
    public private(set) var stats = (pids: 0, socketChecks: 0, newPids: 0)
    private var lastSweep: UInt64 = 0
    /// New processes have their sockets checked on every scan for this long. Dev servers bind within seconds.
    private static let youngWindow: UInt64 = 120 * NSEC_PER_SEC
    /// Older processes are only rechecked on a periodic full sweep, which is what keeps idle scans cheap.
    private static let sweepInterval: UInt64 = 30 * NSEC_PER_SEC
    /// A server that closes its port and opens it again in the same process (Vite after a config change, `deno
    /// --watch`) is still checked on every scan for this long, so one scan between the two does not hide it until the
    /// next sweep.
    private static let rebindWindow: UInt64 = 60 * NSEC_PER_SEC

    /// When a process already running at the first scan counts as first seen: its real start if that was within
    /// the young window, else long ago.
    private static func launchAge(_ pid: pid_t, now: UInt64) -> UInt64 {
        guard let start = LibProc.startDate(pid) else { return 0 }
        let age = Date().timeIntervalSince(start)
        guard age >= 0, age < Double(youngWindow) / Double(NSEC_PER_SEC) else { return 0 }
        return now &- UInt64(age * Double(NSEC_PER_SEC))
    }

    /// One pass over the process table.
    /// - Parameters:
    ///   - usageFor: categories whose process trees get CPU and memory totals.
    ///   - fullSweep: check every process's sockets now instead of only new ones and known listeners.
    public func scan(usageFor categories: Set<ServerCategory>, fullSweep: Bool = false) -> [Server] {
        let now = clock()
        let firstScan = known.isEmpty
        let sweep = fullSweep || firstScan || now &- lastSweep >= Self.sweepInterval
        if sweep { lastSweep = now }

        var next: [pid_t: Known] = [:]
        stats = (0, 0, 0)
        for pid in LibProc.userPids() where pid != ownPid {
            stats.pids += 1
            var entry: Known
            if let old = known[pid], !sweep {
                entry = old
            } else if let info = LibProc.shortInfo(pid) {
                if known[pid] == nil { stats.newPids += 1 }
                // Everything already running at launch counts as old, so the first two minutes stay cheap, except
                // processes started just before, such as a server still compiling when Vibe Kit opens at login.
                let firstSeen = known[pid]?.firstSeen ?? (firstScan ? Self.launchAge(pid, now: now) : now)
                entry = Known(info: info, firstSeen: firstSeen, ports: known[pid]?.ports ?? [],
                              lastListened: known[pid]?.lastListened ?? 0)
            } else {
                continue
            }
            let listenedLately = entry.lastListened != 0 && now &- entry.lastListened < Self.rebindWindow
            if sweep || now &- entry.firstSeen < Self.youngWindow || (listenedLately && !entry.isOther) {
                entry.ports = sockets.listeningSockets(pid)
                stats.socketChecks += 1
                if !entry.ports.isEmpty { entry.lastListened = now }
            }
            next[pid] = entry
        }
        known = next

        let table = known.mapValues(\.info)
        var listeners: [pid_t: [PortBinding]] = [:]
        for (pid, entry) in known where !entry.ports.isEmpty { listeners[pid] = entry.ports }

        var children: [pid_t: [pid_t]] = [:]
        for info in table.values { children[info.ppid, default: []].append(info.pid) }

        // Forget processes that have exited.
        cache = cache.filter { table[$0.key] != nil }
        classified = classified.filter { table[$0.key] != nil }

        var units: [pid_t: Unit] = [:]
        // Deterministic order: a launch unit with several listeners keeps the same root chain and framework across scans.
        for pid in listeners.keys.sorted() {
            guard let ports = listeners[pid], let process = inspect(pid) else { continue }
            let framework = classify(process)
            known[pid]?.isOther = framework.category == .other
            let chain: [Inspected]
            if framework.category != .other {
                chain = launchChain(from: process, table: table, children: children, listeners: listeners)
            } else if Self.isSpawnWorker(process.facts.argv) {
                // A multiprocessing spawn worker (`python -c "from multiprocessing.spawn ..." --multiprocessing-fork`)
                // reads as inline Python on its own, but it is how uvicorn `--reload` and `--workers` serve. It joins
                // the server above it. Under any other Python program it stays on its own, so Stop never reaches that program.
                // A script in your workspace reads as plain Python, which names no server, so it does not count.
                let above = launchChain(from: process, table: table, children: children, listeners: listeners)
                let serverAbove = above.dropLast().contains {
                    let framework = classify($0)
                    return framework.category != .other && framework != .python
                }
                chain = serverAbove ? above : [process]
            } else {
                chain = [process]
            }
            let root = chain[0]
            if var unit = units[root.pid] {
                unit.listeners.append((process, ports))
                units[root.pid] = unit
            } else {
                units[root.pid] = Unit(root: root, chain: chain, framework: framework, listeners: [(process, ports)])
            }
        }

        let wallNow = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var seenForUsage = Set<pid_t>()
        var servers: [Server] = []
        for unit in units.values {
            var server = builtServer(unit, now: now, table: table)
            if categories.contains(server.category) {
                // An app's process tree can hold hundreds of helpers and terminals, so other listeners count only themselves.
                let tree = server.category == .other ? server.listenerPids : descendants(of: unit.root.pid, children: children)
                var cpu = 0.0
                var memory: UInt64 = 0
                for pid in tree {
                    seenForUsage.insert(pid)
                    guard let usage = LibProc.usage(pid) else { continue }
                    memory += usage.footprint
                    if let previous = cpuSamples[pid], wallNow > previous.wall, usage.cpuNanos >= previous.cpu {
                        cpu += Double(usage.cpuNanos - previous.cpu) / Double(wallNow - previous.wall) * 100
                    }
                    cpuSamples[pid] = (usage.cpuNanos, wallNow)
                }
                server.cpu = cpu
                server.memory = memory
                server.processCount = tree.count
            }
            servers.append(server)
        }
        if !categories.isEmpty {
            cpuSamples = cpuSamples.filter { seenForUsage.contains($0.key) }
        }
        built = built.filter { units[$0.key] != nil }
        return servers
    }

    private struct BuildKey: Equatable {
        let start: Date
        let chain: [pid_t]
        let listeners: [pid_t]
        let ports: [PortBinding]
    }

    /// Servers built on earlier scans. Building one formats command lines and reads git state, so it is reused
    /// while the unit's processes and ports stay the same. The age limit lets branch switches show up.
    private var built: [pid_t: (key: BuildKey, server: Server, at: UInt64)] = [:]
    private static let rebuildInterval: UInt64 = 12 * NSEC_PER_SEC

    private func builtServer(_ unit: Unit, now: UInt64, table: [pid_t: LibProc.ShortInfo]) -> Server {
        let listeners = unit.listeners.sorted { $0.0.pid < $1.0.pid }
        let key = BuildKey(start: unit.root.start, chain: unit.chain.map(\.pid),
                           listeners: listeners.map(\.0.pid), ports: listeners.flatMap(\.1))
        if let hit = built[unit.root.pid], hit.key == key, now &- hit.at < Self.rebuildInterval { return hit.server }
        let server = makeServer(unit, table: table)
        built[unit.root.pid] = (key, server, now)
        return server
    }

    /// PIDs of `root` and every process under it.
    public static func processTree(of root: pid_t) -> [pid_t] {
        var children: [pid_t: [pid_t]] = [:]
        for pid in LibProc.userPids() {
            if let info = LibProc.shortInfo(pid) { children[info.ppid, default: []].append(pid) }
        }
        return PortScanner().descendants(of: root, children: children)
    }

    private func descendants(of root: pid_t, children: [pid_t: [pid_t]]) -> [pid_t] {
        var result = [root]
        var index = 0
        while index < result.count {
            result.append(contentsOf: children[result[index]] ?? [])
            index += 1
        }
        return result
    }

    // MARK: Inspection

    struct Inspected {
        let pid: pid_t
        /// Read again on every `inspect`: it changes to 1 when the parent exits, and the old PID can be reused.
        var ppid: pid_t
        let start: Date
        let facts: ProcessFacts
        let environment: [String]

        /// False when node or another runtime overwrote argv with a process title like "npm run dev".
        var argvIntact: Bool {
            guard let first = facts.argv.first else { return false }
            // A lone argument with spaces is usually a title, but it is also how a binary in a folder with a space
            // in its name starts with no arguments: `/Users/dev/My App/.build/debug/server`.
            if facts.argv.count == 1 { return !first.contains(" ") || (first.hasPrefix("/") && first == facts.executable) }
            guard facts.argv.dropFirst().allSatisfy(\.isEmpty) else { return true }
            // A title blanks the arguments after it, with or without a space in it: `process.title = "api"` reads as
            // `["api", ""]`, and replaying that would run the runtime with no script. A program given an empty argument
            // on purpose still names itself first.
            let named = (first as NSString).lastPathComponent == (facts.executable as NSString).lastPathComponent
            return first == facts.executable || (named && !first.contains(" "))
        }

        var title: String { facts.argv.filter { !$0.isEmpty }.joined(separator: " ") }
        var exeName: String { (facts.executable as NSString).lastPathComponent }
    }

    func inspect(_ pid: pid_t) -> Inspected? {
        // Start time and parent come from one read. Only what a process cannot change about itself is cached: launchd
        // adopts it when its parent exits, and a parent PID kept from the first look would later name whatever process
        // reuses that PID.
        guard let live = LibProc.processInfo(pid) else { return nil }
        let start = live.start
        if var cached = cache[pid], cached.start == start {
            if cached.ppid != live.ppid {
                cached.ppid = live.ppid
                cache[pid] = cached
            }
            return cached
        }
        guard let info = LibProc.shortInfo(pid) else { return nil }
        let args = LibProc.arguments(pid)
        let executable = LibProc.executablePath(pid) ?? args?.executable ?? info.comm
        let facts = ProcessFacts(pid: pid, comm: info.comm, executable: executable,
                                 argv: args?.argv ?? [info.comm], cwd: LibProc.currentDirectory(pid))
        let inspected = Inspected(pid: pid, ppid: live.ppid, start: start, facts: facts, environment: args?.environment ?? [])
        cache[pid] = inspected
        return inspected
    }

    private func classify(_ process: Inspected) -> Framework {
        if let hit = classified[process.pid], hit.start == process.start { return hit.framework }
        let framework = classifier.classify(process.facts)
        classified[process.pid] = (process.start, framework)
        return framework
    }

    // MARK: Launch units

    /// Walks up from a listener through the wrappers that launched it (`npm run dev`, `pnpm --filter`,
    /// a Django autoreloader) and stops at a shell, terminal, agent or anything that also runs another server.
    /// Returns the chain from the topmost wrapper down to the listener.
    /// `lookup` reads a process, `inspect` unless a test passes its own.
    func launchChain(from listener: Inspected, table: [pid_t: LibProc.ShortInfo], children: [pid_t: [pid_t]],
                     listeners: [pid_t: [PortBinding]], lookup: ((pid_t) -> Inspected?)? = nil) -> [Inspected] {
        let inspect = lookup ?? { self.inspect($0) }
        var chain = [listener]
        var current = listener
        let listenerDir = listener.facts.cwd ?? ""
        let sockets = Set(listeners[listener.pid] ?? [])

        func runsAnotherServer(_ parent: pid_t, besides child: pid_t) -> Bool {
            for sibling in children[parent] ?? [] where sibling != child {
                for pid in descendants(of: sibling, children: children) {
                    // Workers that inherited the same listening socket (gunicorn, uvicorn --workers) are one server,
                    // even if one of them also opens a port of its own, such as metrics.
                    if let ports = listeners[pid], sockets.isDisjoint(with: ports) { return true }
                }
            }
            return false
        }

        while current.ppid > 1, table[current.ppid] != nil, chain.count < 8, let parent = inspect(current.ppid) {
            // A parent that started after its child is a reused PID: the real parent exited. Joining it would make Stop
            // signal an unrelated process and leave the server running.
            guard parent.start <= current.start else { break }
            // A server that a test started (`bun test` spawning `bun server.js`) is not the test run: Restart must not
            // run the suite again, and Stop must not end it.
            if classify(parent) == .testRunner { break }
            // Something that runs several servers (turbo, concurrently) is not part of this one. Wrangler's CLI is one
            // server made of several listeners: its proxy, and a workerd for the worker and one for its internals.
            if !Self.isWranglerCLI(parent.facts.argv), runsAnotherServer(parent.pid, besides: current.pid) { break }
            // Vibe Kit started this process, so it is the top of the unit even if it is a shell.
            if parent.ppid == ownPid {
                chain.insert(parent, at: 0)
                break
            }
            // A prefork master holds the socket its workers inherited, so it is the top of the same server.
            if let ports = listeners[parent.pid], !sockets.isDisjoint(with: ports) {
                chain.insert(parent, at: 0)
                current = parent
                continue
            }
            let parentDir = parent.facts.cwd ?? "/"
            guard parentDir != "/", listenerDir == parentDir || listenerDir.hasPrefix(parentDir + "/") else { break }

            if isRunner(parent, child: current) {
                chain.insert(parent, at: 0)
                current = parent
                continue
            }
            // `sh -c "vite"` spawned by npm is transparent; a shell started by a person or an agent is not.
            if isScriptShell(parent), parent.ppid > 1, let grandparent = inspect(parent.ppid), grandparent.start <= parent.start,
               isRunner(grandparent, child: parent), !runsAnotherServer(grandparent.pid, besides: parent.pid) {
                chain.insert(parent, at: 0)
                current = parent
                continue
            }
            break
        }
        // Never end the chain on a bare shell, unless Vibe Kit started it.
        while chain.count > 1, isScriptShell(chain[0]), chain[0].ppid != ownPid { chain.removeFirst() }
        return chain
    }

    private static let runnerNames: Set<String> = [
        "npm", "npx", "pnpm", "pnpx", "yarn", "bun", "bunx", "deno", "uv", "uvx", "poetry", "pipenv", "hatch",
        "bundle", "rake", "mix", "cargo", "cargo-watch", "go", "air", "make", "just", "nodemon", "watchexec",
        "dotnet", "gradle", "mvn",
    ]
    private static let jsRunnerScripts: Set<String> = [
        "npm", "npm-cli", "npx", "npx-cli", "pnpm", "pnpx", "yarn", "nodemon", "tsx", "ts-node-dev", "next",
        "nuxi", "nuxt", "astro", "wrangler", "vercel", "netlify", "expo", "react-scripts", "remix", "react-router",
        "nest", "storybook", "vite-node", "dotenv", "cross-env", "env-cmd",
    ]

    func isRunner(_ p: Inspected, child: Inspected) -> Bool {
        let exe = p.exeName.lowercased()
        if Self.runnerNames.contains(exe) { return true }
        if exe == "node" || exe == "bun" {
            if !p.argvIntact {
                let first = p.facts.argv.first?.split(separator: " ").first.map(String.init) ?? ""
                return ["npm", "npx", "pnpm", "yarn", "next-server", "node"].contains(first)
            }
            // `node --watch server.js` restarts its child on every change, so Stop must take the watcher too.
            if Self.isWatchMode(p.facts.argv) { return true }
            for arg in p.facts.argv.dropFirst().prefix(3) {
                let name = ((arg as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
                if Self.jsRunnerScripts.contains(name) { return true }
                if arg.contains("/node_modules/") && arg.contains("/bin/") { return true }
                // `wrangler dev` runs its bundled CLI, which starts workerd.
                if Self.isWranglerCLI(p.facts.argv) { return true }
            }
            return false
        }
        // Python autoreloaders (Django, Flask, uvicorn --reload) run the server as a python child.
        // Any other Python parent, such as a supervisor script, is its own program: stopping the server must not stop it.
        if isPython(p) {
            guard isPython(child), !Classifier.runsInlinePython(p.facts.argv) else { return false }
            return Self.isPythonReloader(parent: p.facts.argv, child: child.facts.argv)
        }
        return false
    }

    /// `node .../wrangler/wrangler-dist/cli.js dev`, the process `wrangler dev` runs.
    static func isWranglerCLI(_ argv: [String]) -> Bool {
        argv.dropFirst().prefix(3).contains { $0.contains("/wrangler/wrangler-dist/") }
    }

    /// True for `node --watch app.js`, `node --watch-path=src app.js` and `bun --watch run dev`. Only options
    /// before the script or `--` count: in `node app.js --watch` the flag belongs to the script. An option's value given
    /// as the next argument, as in `node -r dotenv/config --watch app.js`, is skipped rather than taken for the script.
    static func isWatchMode(_ argv: [String]) -> Bool {
        var options = argv.dropFirst().makeIterator()
        while let arg = options.next() {
            if arg == "--watch" || arg.hasPrefix("--watch=") || arg == "--watch-path" || arg.hasPrefix("--watch-path=") { return true }
            if arg == "run" { continue }  // `bun run --watch dev`
            if arg == "--" || !arg.hasPrefix("-") { return false }
            if valuedRuntimeOptions.contains(arg) { _ = options.next() }
        }
        return false
    }

    private static let valuedRuntimeOptions = Set(nodeValuedOptions + ["--inspect-port", "--debug-port"])

    /// Django and Flask reloaders run the same command again as a child. uvicorn and hypercorn `--reload` start the
    /// server through multiprocessing. Watchers such as watchfiles and hupper name themselves.
    static func isPythonReloader(parent: [String], child: [String]) -> Bool {
        let parentArgs = parent.dropFirst().filter { !$0.hasPrefix("-W") && !$0.hasPrefix("-X") }
        let childArgs = child.dropFirst().filter { !$0.hasPrefix("-W") && !$0.hasPrefix("-X") }
        if !parentArgs.isEmpty, parentArgs.elementsEqual(childArgs) { return true }
        if isSpawnWorker(child) { return true }
        let names = parent.dropFirst().map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased() }
        return names.contains { ["--reload", "runserver", "watchfiles", "watchmedo", "hupper"].contains($0) }
    }

    /// The spawn worker: `python -c "from multiprocessing.spawn import spawn_main; ..." --multiprocessing-fork`.
    static func isSpawnWorker(_ argv: [String]) -> Bool {
        argv.contains("--multiprocessing-fork") || argv.contains { $0.hasPrefix("from multiprocessing") }
    }

    private func isPython(_ p: Inspected) -> Bool {
        p.exeName.lowercased().hasPrefix("python") || p.facts.executable.contains("/Python.framework/")
    }

    private func isScriptShell(_ p: Inspected) -> Bool {
        ["sh", "bash", "zsh", "dash", "fish"].contains(p.exeName) && p.facts.argv.contains("-c")
    }

    // MARK: Server assembly

    private struct Unit {
        let root: Inspected
        let chain: [Inspected]
        let framework: Framework
        var listeners: [(Inspected, [PortBinding])]
    }

    private static let genericRuntimes: Set<String> = ["node", "bun", "deno", "python", "ruby", "php", "java", "dotnet"]

    private func makeServer(_ unit: Unit, table: [pid_t: LibProc.ShortInfo]) -> Server {
        let sortedListeners = unit.listeners.sorted { $0.0.pid < $1.0.pid }
        let primary = sortedListeners[0].0
        let frameworks = sortedListeners.map { classify($0.0) }
        // Prefer a named framework (Vite, Next.js) over a generic runtime (Node.js) when one unit holds several listeners.
        let framework = frameworks.first { $0.category != .other && !Self.genericRuntimes.contains($0.id) }
            ?? frameworks.first { $0.category != .other }
            ?? unit.framework
        // launchd brings back a database or service it manages (`brew services`) as soon as it stops, so starting
        // another copy on Restart would collide with it on the same port and data folder.
        let launchdManaged = Self.isLaunchdManaged(ppid: unit.root.ppid, environment: unit.root.environment)
            && (framework.category == .database || framework.category == .service)
        let launch = framework.category == .other || launchdManaged ? nil : Self.launchSpec(for: unit.chain)
        let ports = Self.orderedPorts(sortedListeners.flatMap(\.1), argvs: Self.portHints(chain: unit.chain, listeners: sortedListeners.map(\.0)),
                                      preferred: framework.preferredPorts)
        let launcher = framework.category == .other ? nil : launcher(above: unit.root, table: table)
        let projectDir = classifier.projectDirectory(primary.facts, framework: framework)
        let project = projectDir.map(resolveProject)

        let command: String
        if let launch {
            command = launch.viaShell ? launch.displayCommand : CommandLine.friendly(launch.arguments, home: classifier.home)
        } else {
            command = primary.argvIntact ? CommandLine.friendly(primary.facts.argv, home: classifier.home) : primary.title
        }

        var name = classifier.displayName(primary.facts)
        if framework.category != .other, let detail = classifier.detail(primary.facts, framework: framework) {
            name = detail
        }

        return Server(
            id: "\(unit.root.pid)-\(Int(unit.root.start.timeIntervalSince1970))",
            pid: primary.pid,
            rootPid: unit.root.pid,
            listenerPids: unit.listeners.map(\.0.pid).sorted(),
            startDate: unit.root.start,
            ports: ports,
            framework: framework,
            project: project,
            processName: name,
            executable: primary.facts.executable,
            command: command,
            directory: projectDir ?? primary.facts.cwd,
            launch: launch,
            launcher: launcher
        )
    }

    private var projects: [String: (project: Project, at: UInt64)] = [:]
    private static let projectLifetime: UInt64 = 5 * NSEC_PER_SEC

    /// Git branches change, so cached projects expire after a few seconds.
    private func resolveProject(_ directory: String) -> Project {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if let hit = projects[directory], now &- hit.at < Self.projectLifetime { return hit.project }
        let project = ProjectResolver.resolve(directory, home: classifier.home)
        projects[directory] = (project, now)
        if projects.count > 64 { projects = projects.filter { now &- $0.value.at < Self.projectLifetime } }
        return project
    }

    /// The process to run again on restart: the topmost one in the chain whose argv is still exact. A rewritten title
    /// such as "npm run dev" loses npm's own options (`--workspace`, `--ignore-scripts`) and argument boundaries, so it
    /// is replayed only when nothing below it is exact.
    static func launchSpec(for chain: [Inspected]) -> LaunchSpec? {
        if let exact = chain.first(where: \.argvIntact), let dir = exact.facts.cwd {
            return LaunchSpec(executable: exact.facts.executable, arguments: exact.facts.argv, directory: dir,
                              viaShell: false, environment: Self.cleaned(exact.environment))
        }
        // Node rewrote argv into a title such as "npm run dev". Replay it through a shell only when it reads as a command.
        guard let root = chain.first, let dir = root.facts.cwd, Self.isReplayableTitle(root.title) else { return nil }
        return LaunchSpec(executable: "/bin/sh", arguments: [root.title], directory: dir,
                          viaShell: true, environment: Self.cleaned(root.environment))
    }

    /// A title such as "pnpm run dev" can be run again through `sh -c`. One such as "next-server (v15.1.0)"
    /// is not a command, and nothing with characters the shell treats specially is run.
    static func isReplayableTitle(_ title: String) -> Bool {
        let runners: Set<String> = ["npm", "npx", "pnpm", "pnpx", "yarn", "bun", "bunx", "node", "deno"]
        guard let first = title.split(separator: " ").first, runners.contains(String(first)) else { return false }
        let plain = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " _-./:=@%+,"))
        return title.unicodeScalars.allSatisfy(plain.contains)
    }

    /// Drops variables that only make sense inside the old process tree. An environment without PATH was not
    /// readable (macOS hides some), so the restart falls back to the login shell's instead of running with none.
    static func cleaned(_ env: [String]) -> [String]? {
        guard env.contains(where: { $0.hasPrefix("PATH=") }) else { return nil }
        let drop: Set<String> = ["RUN_MAIN", "WERKZEUG_RUN_MAIN", "WERKZEUG_SERVER_FD", "NODE_CHANNEL_FD",
                                 "NODE_UNIQUE_ID", "TERM_SESSION_ID", "ITERM_SESSION_ID", "SHLVL", "_",
                                 "VIBEKIT_MANAGED", "VIBEKIT_LAUNCH"]
        return env.filter { entry in
            guard let eq = entry.firstIndex(of: "=") else { return false }
            return !drop.contains(String(entry[..<eq]))
        }
    }

    /// The argv that names a unit's ports, one entry per process: its launch chain first, then every listener grouped
    /// into it, such as the workerd whose `--socket-addr=entry=` names the worker's port below Wrangler's own proxy.
    static func portHints(chain: [Inspected], listeners: [Inspected]) -> [[String]] {
        let inChain = Set(chain.map(\.pid))
        return chain.map(\.facts.argv) + listeners.filter { !inChain.contains($0.pid) }.map(\.facts.argv)
    }

    /// Node options that take a value (from `node --help`, Node 22). Each also accepts it as the next argument.
    static let nodeValuedOptions: [String] = [
        "-e", "--eval", "-p", "--print", "-r", "--require", "-C", "--conditions", "--import", "--loader",
        "--experimental-loader", "--input-type", "--title", "--env-file", "--env-file-if-exists", "--watch-path",
        "--watch-kill-signal", "--run", "--allow-fs-read", "--allow-fs-write", "--build-snapshot-config",
        "--cpu-prof-dir", "--cpu-prof-interval", "--cpu-prof-name", "--heap-prof-dir", "--heap-prof-interval",
        "--heap-prof-name", "--heapsnapshot-near-heap-limit", "--heapsnapshot-signal", "--diagnostic-dir",
        "--disable-proto", "--disable-warning", "--dns-result-order", "--experimental-config-file",
        "--experimental-default-type", "--experimental-sea-config", "--experimental-test-isolation", "--icu-data-dir",
        "--inspect-publish-uid", "--localstorage-file", "--max-http-header-size", "--max-old-space-size-percentage",
        "--network-family-autoselection-attempt-timeout", "--openssl-config", "--redirect-warnings",
        "--report-directory", "--report-dir", "--report-filename", "--report-signal", "--secure-heap",
        "--secure-heap-min", "--snapshot-blob", "--test-concurrency", "--test-coverage-branches",
        "--test-coverage-exclude", "--test-coverage-functions", "--test-coverage-include", "--test-coverage-lines",
        "--test-name-pattern", "--test-reporter", "--test-reporter-destination", "--test-shard", "--test-skip-pattern",
        "--test-timeout", "--tls-cipher-list", "--tls-keylog", "--trace-event-categories", "--trace-event-file-pattern",
        "--trace-require-module", "--unhandled-rejections", "--use-largepages", "--v8-pool-size",
    ]

    /// Ports a debugger listens on, read from each process's own options. Node's debugger runs only with `--inspect`,
    /// `--inspect-brk` or `--inspect-wait`, on 9229 unless they or `--inspect-port` (alias `--debug-port`) name another
    /// port; the last port named wins. Those flags count only before the script name or `--`, since what follows is
    /// the app's own arguments. Bun reads them the same way, and Deno after its subcommand. workerd's
    /// `--inspector-addr` runs a debugger on its own.
    static func inspectorPorts(_ argvs: [[String]]) -> Set<UInt16> {
        func port(_ value: String) -> UInt16? { UInt16(value.split(separator: ":").last ?? "") }
        let enabling = ["--inspect", "--inspect-brk", "--inspect-wait"]
        let setting = ["--inspect-port", "--debug-port"]
        // Runtime options whose value may be the next argument, so it is not taken for the script name: every option
        // `node --help` lists with a value, plus Deno's -c, --config and --import-map.
        let valued = Set(setting + Self.nodeValuedOptions + ["-c", "--config", "--import-map"])
        var inspectors: Set<UInt16> = []
        for argv in argvs {
            guard let exe = argv.first?.split(separator: "/").last.map(String.init) else { continue }
            if exe == "workerd" {
                for arg in argv where arg.hasPrefix("--inspector-addr=") {
                    if let p = port(String(arg.dropFirst(17))) { inspectors.insert(p) }
                }
                continue
            }
            guard exe.hasPrefix("node") || exe == "bun" || exe == "deno" else { continue }
            var options = argv.dropFirst()
            if exe == "deno", let first = options.first, !first.hasPrefix("-") { options = options.dropFirst() }
            var enabled = false
            var nodePort: UInt16?
            var i = options.startIndex
            while i < options.endIndex {
                let arg = options[i]
                guard arg.hasPrefix("-"), arg != "--" else { break }
                let name = String(arg.prefix { $0 != "=" })
                var value: String?
                if arg.contains("=") {
                    value = String(arg.drop { $0 != "=" }.dropFirst())
                } else if valued.contains(name), i + 1 < options.endIndex {
                    i += 1
                    value = options[i]
                }
                if enabling.contains(name) {
                    enabled = true
                    if let value, let p = port(value) { nodePort = p }
                } else if setting.contains(name), let value, let p = port(value) {
                    nodePort = p
                } else if name == "--no-inspect" {
                    enabled = false  // Until a later --inspect, --inspect-brk or --inspect-wait, as in Node.
                }
                i += 1
            }
            if enabled { inspectors.insert(nodePort ?? 9229) }
        }
        return inspectors
    }

    static func orderedPorts(_ bindings: [PortBinding], hints: [String], preferred: [UInt16] = []) -> [PortBinding] {
        orderedPorts(bindings, argvs: [hints], preferred: preferred)
    }

    /// One entry per port: the one named in argv first, then the framework's web UI ports in its order, then ascending.
    /// A debugger port (`inspectorPorts`) goes last: it answers only WebSocket requests.
    /// When a port is bound on several addresses, all interfaces wins, then localhost, so the URL reaches it.
    static func orderedPorts(_ bindings: [PortBinding], argvs: [[String]], preferred: [UInt16] = []) -> [PortBinding] {
        func reach(_ binding: PortBinding) -> Int {
            if binding.isWildcard { return binding.acceptsIPv4 ? 5 : 4 }
            if binding.isLocalhost { return binding.acceptsIPv4 ? 3 : 2 }
            return binding.isLoopback ? 1 : 0
        }
        var byPort: [UInt16: PortBinding] = [:]
        for binding in bindings {
            if let existing = byPort[binding.port] {
                // Separate IPv4 and IPv6 wildcard sockets on the same port (AirPlay Receiver, nginx, Docker) accept
                // both families, just like a single dual-stack `::` socket. Keep that dual-stack capability so
                // shared-port disambiguation knows which address family still reaches this server.
                if existing.isWildcard && binding.isWildcard && existing.isIPv6 != binding.isIPv6 {
                    byPort[binding.port] = PortBinding(port: binding.port, address: "::", isIPv6: true, acceptsIPv4: true)
                    continue
                }
                if reach(existing) >= reach(binding) { continue }
            }
            byPort[binding.port] = binding
        }
        let inspectors = inspectorPorts(argvs)
        let hints = argvs.flatMap { $0 }
        var hinted: UInt16?
        for (i, arg) in hints.enumerated() {
            var value: String?
            if ["--port", "-p", "--http-port", "--listen"].contains(arg), i + 1 < hints.count { value = hints[i + 1] }
            else if arg.hasPrefix("--port=") { value = String(arg.dropFirst(7)) }
            // workerd under `wrangler dev`: the socket named "entry" serves the worker.
            else if arg.hasPrefix("--socket-addr=entry=") { value = String(arg.dropFirst(20)) }
            if let value, let port = UInt16(value.split(separator: ":").last ?? ""), byPort[port] != nil {
                hinted = port
                break
            }
        }
        func rank(_ port: UInt16) -> (Int, Int, Int, UInt16) {
            (port == hinted ? 0 : 1, inspectors.contains(port) ? 1 : 0, preferred.firstIndex(of: port) ?? preferred.count, port)
        }
        return byPort.values.sorted { rank($0.port) < rank($1.port) }
    }

    func orderedPorts(_ bindings: [PortBinding], hints: [String], preferred: [UInt16] = []) -> [PortBinding] {
        Self.orderedPorts(bindings, hints: hints, preferred: preferred)
    }

    // MARK: Launcher

    /// One process above a launch unit, as `identifyLauncher` sees it.
    public struct Ancestor: Sendable, Hashable {
        public let pid: pid_t
        public let executable: String
        public let argv: [String]

        public init(pid: pid_t, executable: String, argv: [String]) {
            self.pid = pid
            self.executable = executable
            self.argv = argv
        }
    }

    /// Up to this many processes above the unit are checked, not counting shells and `login`.
    private static let launcherHops = 4

    /// True when `launchd` itself supervises this process (such as a `brew services` LaunchAgent), rather than an
    /// orphaned process reparented to PID 1 (such as a detached `vibekit restart` or closed terminal tab).
    static func isLaunchdManaged(ppid: pid_t, environment: [String]) -> Bool {
        guard ppid == 1 else { return false }
        if environment.contains("VIBEKIT_MANAGED=1") { return false }
        guard !environment.isEmpty else { return true }
        if let xpc = environment.first(where: { $0.hasPrefix("XPC_SERVICE_NAME=") }) {
            let value = xpc.dropFirst("XPC_SERVICE_NAME=".count)
            // LaunchServices tags GUI apps with `application.<bundle-id>.*`, which their detached children inherit.
            return !value.isEmpty && value != "0" && !value.hasPrefix("application.")
        }
        return !environment.contains { $0.hasPrefix("TERM_PROGRAM=") || $0.hasPrefix("SSH_TTY=") || $0.hasPrefix("SHELL=") }
    }

    /// The processes above `root`, nearest first, ending at Vibe Kit, launchd or the hop limit.
    private func launcher(above root: Inspected, table: [pid_t: LibProc.ShortInfo]) -> String? {
        if root.environment.contains("VIBEKIT_MANAGED=1") { return "Vibe Kit" }
        var ancestors: [Ancestor] = []
        var pid = root.ppid
        var hops = 0
        // The table holds only this user's processes and leaves out Vibe Kit, so a root-owned `login` between a
        // terminal and its shell is read directly.
        while ancestors.count < 12 {
            if pid <= 1 {
                if ancestors.isEmpty && !Self.isLaunchdManaged(ppid: 1, environment: root.environment) { break }
                ancestors.append(Ancestor(pid: 1, executable: "/sbin/launchd", argv: ["launchd"]))
                break
            }
            if pid == ownPid {
                ancestors.append(Ancestor(pid: pid, executable: "", argv: []))
                break
            }
            let next: pid_t
            if let process = inspect(pid) {
                ancestors.append(Ancestor(pid: pid, executable: process.facts.executable, argv: process.facts.argv))
                next = process.ppid
            } else if let info = table[pid] ?? LibProc.shortInfo(pid) {
                ancestors.append(Ancestor(pid: pid, executable: LibProc.executablePath(pid) ?? info.comm, argv: [info.comm]))
                next = info.ppid
            } else {
                break
            }
            if !Self.isPassThrough(ancestors[ancestors.count - 1]) {
                hops += 1
                if hops >= Self.launcherHops { break }
            }
            pid = next
        }
        return Self.identifyLauncher(ancestors: ancestors, ownPid: ownPid)
    }

    private static let passThroughNames: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "login", "env", "sudo", "nohup"]

    /// Shells and `login` sit between every terminal and the command typed into it, so they never name a launcher.
    private static func isPassThrough(_ ancestor: Ancestor) -> Bool {
        let name = ((ancestor.executable as NSString).lastPathComponent).lowercased()
        let arg0 = ((ancestor.argv.first ?? "") as NSString).lastPathComponent.lowercased()
        return passThroughNames.contains(name) || passThroughNames.contains(arg0.trimmingCharacters(in: CharacterSet(charactersIn: "-")))
    }

    /// Names the agent, editor or terminal behind a server from the processes above it, nearest first.
    /// The nearest one that is recognised wins, so `claude` inside Ghostty is Claude Code. Shells are skipped.
    /// launchd counts only when it started the server directly. Failing all of these, the nearest app bundle's name.
    public static func identifyLauncher(ancestors: [Ancestor], ownPid: pid_t = getpid()) -> String? {
        var fallback: String?
        var sawProcess = false
        for (index, ancestor) in ancestors.enumerated() where index < 12 {
            if ancestor.pid == ownPid { return "Vibe Kit" }
            if ancestor.pid == 1 { return sawProcess ? fallback : "launchd" }
            if isPassThrough(ancestor) { continue }
            if let name = knownLauncher(ancestor) { return name }
            sawProcess = true
            if fallback == nil { fallback = appBundleName(ancestor.executable) }
        }
        return fallback
    }

    private static func knownLauncher(_ ancestor: Ancestor) -> String? {
        let path = ancestor.executable
        let exe = (path as NSString).lastPathComponent.lowercased()
        let arg0 = ((ancestor.argv.first ?? "") as NSString).lastPathComponent.lowercased()
        // A node CLI such as Codex runs as `node …/bin/codex.js`; its script is the second argument.
        let script = ancestor.argv.dropFirst().first(where: { !$0.hasPrefix("-") }) ?? ""
        let scriptName = ((script as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        let names: Set<String> = [exe, arg0, scriptName]

        // The native installer links `claude` to a binary named after its version, such as `versions/2.1.3`.
        if names.contains("claude") || path.contains("/claude/versions/") || path.contains("/@anthropic-ai/claude-code/")
            || script.contains("/@anthropic-ai/claude-code/") { return "Claude Code" }
        if names.contains("codex") || path.contains("/@openai/codex/") || script.contains("/@openai/codex/") { return "Codex" }
        if path.contains("/Cursor.app/") || names.contains("cursor-agent") { return "Cursor" }
        if path.contains("/Antigravity.app/") || names.contains("antigravity") { return "Antigravity" }
        if path.contains("/Visual Studio Code.app/") || path.contains("/Visual Studio Code - Insiders.app/") { return "VS Code" }
        if path.contains("/Zed.app/") || path.contains("/Zed Preview.app/") { return "Zed" }
        if path.contains("/Ghostty.app/") || names.contains("ghostty") { return "Ghostty" }
        if path.contains("/Warp.app/") || path.contains("/WarpPreview.app/") { return "Warp" }
        if path.contains("/iTerm.app/") || path.contains("/iTerm2.app/") { return "iTerm" }
        if path.contains("/Terminal.app/") { return "Terminal" }
        if path.contains("/kitty.app/") || names.contains("kitty") { return "kitty" }
        if path.contains("/WezTerm.app/") || names.contains("wezterm-gui") || names.contains("wezterm") { return "WezTerm" }
        if path.contains("/Alacritty.app/") || names.contains("alacritty") { return "Alacritty" }
        if names.contains("tmux") || arg0.hasPrefix("tmux") { return "tmux" }
        return nil
    }

    /// The outermost app bundle's name, such as `T3 Code` for a helper inside it.
    private static func appBundleName(_ path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        let bundle = path[..<range.lowerBound]
        guard let slash = bundle.lastIndex(of: "/") else { return nil }
        let name = String(bundle[bundle.index(after: slash)...])
        return name.isEmpty ? nil : name
    }
}
