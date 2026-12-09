import Darwin
import Foundation
import Testing
@testable import VibeKitCore

/// The panel keeps one scanner for as long as Vibe Kit runs, often days. What it remembers about a process must not
/// outlive what is true about it, or Stop and Restart act on the wrong processes.
@Suite("Scanner state over a long run", .serialized, .timeLimit(.minutes(1)))
struct ScannerStalenessTests {
    // MARK: Parent PIDs

    /// A server started from a shell that then exits, such as an agent's background command or a `vibekit restart`
    /// from the command line, is reparented to launchd. The scanner must see that, not the parent from its first look.
    @Test func inspectReadsTheParentAgainAfterReparenting() async throws {
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vibekit-orphan-\(UUID().uuidString)")
        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        parent.arguments = ["-c", "/bin/sleep 60 & echo $! > \"$1\"; exec /bin/sleep 60", "sh", file.path]
        parent.standardOutput = FileHandle.nullDevice
        parent.standardError = FileHandle.nullDevice
        try parent.run()
        var child: pid_t?
        defer {
            kill(parent.processIdentifier, SIGKILL)
            if let child { kill(child, SIGKILL) }
            try? FileManager.default.removeItem(at: file)
        }
        for _ in 0..<100 where child == nil {
            child = (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if child == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let pid = try #require(child)
        for _ in 0..<100 where LibProc.shortInfo(pid)?.ppid != parent.processIdentifier {
            try await Task.sleep(for: .milliseconds(20))
        }

        let scanner = PortScanner()
        #expect(scanner.inspect(pid)?.ppid == parent.processIdentifier)

        kill(parent.processIdentifier, SIGKILL)
        try await parent.exited()
        for _ in 0..<100 where LibProc.shortInfo(pid)?.ppid != 1 { try await Task.sleep(for: .milliseconds(20)) }
        try #require(LibProc.shortInfo(pid)?.ppid == 1, "the child should have been reparented to launchd")

        #expect(scanner.inspect(pid)?.ppid == 1, "the scanner kept the parent PID of a process that has exited")
    }

    private static let now = Date()
    private static let listener = inspected(pid: 500, ppid: 400, start: now, executable: "/opt/homebrew/bin/node",
                                            argv: ["node", "/Users/dev/app/node_modules/.bin/vite"], cwd: "/Users/dev/app")

    private static func inspected(pid: pid_t, ppid: pid_t, start: Date, executable: String, argv: [String],
                                  cwd: String) -> PortScanner.Inspected {
        PortScanner.Inspected(pid: pid, ppid: ppid, start: start,
                              facts: ProcessFacts(pid: pid, comm: (executable as NSString).lastPathComponent,
                                                  executable: executable, argv: argv, cwd: cwd),
                              environment: [])
    }

    private func chain(parent: PortScanner.Inspected) -> [pid_t] {
        let listener = Self.listener
        let info = { (p: PortScanner.Inspected) in
            LibProc.ShortInfo(pid: p.pid, ppid: p.ppid, pgid: p.pid, uid: getuid(), comm: p.facts.comm)
        }
        return PortScanner().launchChain(
            from: listener,
            table: [listener.pid: info(listener), parent.pid: info(parent)],
            children: [parent.pid: [listener.pid], parent.ppid: [parent.pid]],
            listeners: [listener.pid: [PortBinding(port: 5173, address: "127.0.0.1", isIPv6: false)]],
            lookup: { $0 == parent.pid ? parent : nil }
        ).map(\.pid)
    }

    /// The server's parent PID now names a process that started after the server, so it cannot be its parent: the
    /// real parent exited and the PID was handed out again. Joining it to the server would make Stop signal that
    /// unrelated process and leave the server running.
    @Test func aReusedParentPidDoesNotJoinTheServer() {
        let npm = { (start: Date) in
            Self.inspected(pid: 400, ppid: 300, start: start, executable: "/opt/homebrew/bin/npm",
                           argv: ["npm", "run", "build"], cwd: "/Users/dev")
        }
        #expect(chain(parent: npm(Self.now.addingTimeInterval(-5))) == [400, 500], "a real runner above the server joins it")
        #expect(chain(parent: npm(Self.now.addingTimeInterval(3600))) == [500])
    }

    /// The same for a parent that Vibe Kit started, which joins the server with no folder or runner check.
    @Test func aReusedParentPidUnderVibeKitDoesNotJoinTheServer() {
        let shell = { (start: Date) in
            Self.inspected(pid: 400, ppid: getpid(), start: start, executable: "/bin/zsh",
                           argv: ["/bin/zsh", "-c", "sleep 1"], cwd: "/")
        }
        #expect(chain(parent: shell(Self.now.addingTimeInterval(-5))) == [400, 500])
        #expect(chain(parent: shell(Self.now.addingTimeInterval(3600))) == [500])
    }

    // MARK: Listeners that bind again

    /// Listens on `argv[1]`, stops listening on SIGUSR1 and listens again on SIGUSR2, as a dev server that restarts
    /// in place does (Vite after a config change, `deno --watch`).
    private static let rebinder = """
    import signal, socket, sys, time
    port = int(sys.argv[1])
    held = []
    def listen(*_):
        s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(("127.0.0.1", port)); s.listen(16); held.append(s)
    def close(*_):
        while held: held.pop().close()
    signal.signal(signal.SIGUSR1, close)
    signal.signal(signal.SIGUSR2, listen)
    listen()
    while True: time.sleep(0.05)
    """

    /// A server older than the young window is rechecked between sweeps only while it holds a port. One scan that
    /// lands while it is between ports must not hide it until the next sweep: the panel would drop its row, count it
    /// as stopped and offer to start a second copy.
    @Test func aServerThatListensAgainStaysListedBetweenSweeps() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vk-rebind-\(UUID().uuidString.prefix(8))")
        let script = folder.appendingPathComponent("bin/uvicorn")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.rebinder.write(to: script, atomically: true, encoding: .utf8)
        try "".write(to: folder.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8)

        var port: UInt16 = 0
        repeat { port = UInt16.random(in: 20_000...40_000) } while !Network.isPortFree(port)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "bin/uvicorn", String(port)]
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        defer { kill(pid, SIGKILL) }

        func listening(_ want: Bool) async throws {
            for _ in 0..<100 where LibProc.listeningSockets(pid).isEmpty == want { try await Task.sleep(for: .milliseconds(20)) }
            try #require(LibProc.listeningSockets(pid).isEmpty != want)
        }
        try await listening(true)

        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var elapsed: UInt64 = 0
        let scanner = PortScanner()
        scanner.clock = { start + elapsed * NSEC_PER_SEC }
        func listed(fullSweep: Bool = false) -> Bool {
            scanner.scan(usageFor: [], fullSweep: fullSweep).contains { $0.ports.contains { $0.port == port } }
        }

        #expect(listed())
        // A sweep, then a scan 15 s later: not a sweep, and the server is now past the young window.
        elapsed = 110
        #expect(listed(fullSweep: true))
        elapsed = 125
        #expect(listed())

        kill(pid, SIGUSR1)
        try await listening(false)
        elapsed = 126
        #expect(!listed())

        kill(pid, SIGUSR2)
        try await listening(true)
        elapsed = 127
        #expect(listed(), "the server listens again but stays hidden until the next sweep")
    }
}
