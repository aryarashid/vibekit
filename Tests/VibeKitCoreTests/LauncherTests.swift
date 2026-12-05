import Foundation
import Testing
@testable import VibeKitCore

private typealias A = PortScanner.Ancestor

private func shell(_ pid: pid_t, _ name: String = "zsh") -> A { A(pid: pid, executable: "/bin/\(name)", argv: ["-\(name)"]) }
private func app(_ pid: pid_t, _ bundle: String, _ binary: String) -> A {
    A(pid: pid, executable: "/Applications/\(bundle).app/Contents/MacOS/\(binary)", argv: [binary])
}
private let own: pid_t = 999
private func launcher(_ ancestors: [A]) -> String? { PortScanner.identifyLauncher(ancestors: ancestors, ownPid: own) }

@Suite("Launchers")
struct LauncherTests {
    @Test func claudeCodeBehindAShell() {
        // The native installer's binary is named after its version; argv[0] still says claude.
        let claude = A(pid: 20, executable: "/Users/dev/.local/share/claude/versions/2.1.3", argv: ["/Users/dev/.local/bin/claude", "--model", "x"])
        #expect(launcher([shell(10), claude, app(30, "Ghostty", "ghostty"), A(pid: 1, executable: "/sbin/launchd", argv: [])]) == "Claude Code")
    }

    @Test func claudeCodeFromNpm() {
        let claude = A(pid: 20, executable: "/opt/homebrew/bin/node",
                       argv: ["node", "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js"])
        #expect(launcher([shell(10), claude]) == "Claude Code")
    }

    @Test func codexAsNodeScriptAndNativeBinary() {
        let script = A(pid: 20, executable: "/Users/dev/.nvm/versions/node/v22/bin/node",
                       argv: ["node", "/Users/dev/.nvm/versions/node/v22/bin/codex"])
        #expect(launcher([shell(10), script]) == "Codex")
        let native = A(pid: 21, executable: "/Users/dev/.nvm/versions/node/v22/lib/node_modules/@openai/codex/vendor/aarch64-apple-darwin/codex/codex",
                       argv: ["codex", "exec"])
        #expect(launcher([shell(10), native, script]) == "Codex")
    }

    @Test func terminalsAndEditors() {
        let login = A(pid: 11, executable: "/usr/bin/login", argv: ["login", "-pfl", "dev"])
        #expect(launcher([shell(10), login, app(30, "Ghostty", "ghostty")]) == "Ghostty")
        #expect(launcher([shell(10), login, app(30, "Utilities/Terminal", "Terminal")]) == "Terminal")
        #expect(launcher([shell(10), login, app(30, "iTerm", "iTerm2")]) == "iTerm")
        #expect(launcher([shell(10), app(30, "Warp", "stable")]) == "Warp")
        #expect(launcher([shell(10), app(30, "kitty", "kitty")]) == "kitty")
        #expect(launcher([shell(10), app(30, "WezTerm", "wezterm-gui")]) == "WezTerm")
        #expect(launcher([shell(10), app(30, "Alacritty", "alacritty")]) == "Alacritty")
        #expect(launcher([shell(10), app(30, "Zed", "zed")]) == "Zed")
        let codeHelper = A(pid: 30, executable: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)",
                           argv: ["Code Helper (Plugin)"])
        #expect(launcher([shell(10), codeHelper]) == "VS Code")
        let cursorHelper = A(pid: 30, executable: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/Contents/MacOS/Cursor Helper (Plugin)",
                             argv: ["Cursor Helper (Plugin)"])
        #expect(launcher([shell(10), cursorHelper]) == "Cursor")
        #expect(launcher([shell(10), app(30, "Antigravity", "Electron")]) == "Antigravity")
    }

    @Test func tmuxServer() {
        let tmux = A(pid: 40, executable: "/opt/homebrew/bin/tmux", argv: ["tmux"])
        #expect(launcher([shell(10), tmux, A(pid: 1, executable: "/sbin/launchd", argv: [])]) == "tmux")
    }

    @Test func nearestRecognisedLauncherWins() {
        // Claude Code running inside VS Code's terminal is Claude Code.
        let claude = A(pid: 20, executable: "/Users/dev/.local/bin/claude", argv: ["claude"])
        let codeHelper = A(pid: 30, executable: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron", argv: ["Electron"])
        #expect(launcher([shell(10), claude, shell(25), codeHelper]) == "Claude Code")
    }

    @Test func vibeKitAndLaunchd() {
        #expect(launcher([A(pid: own, executable: "", argv: [])]) == "Vibe Kit")
        #expect(launcher([shell(10), A(pid: own, executable: "", argv: [])]) == "Vibe Kit")
        #expect(launcher([A(pid: 1, executable: "/sbin/launchd", argv: ["launchd"])]) == "launchd")
        // launchd far above an unknown supervisor did not start the server itself.
        let supervisor = A(pid: 50, executable: "/usr/bin/python3", argv: ["python3", "supervisor.py"])
        #expect(launcher([supervisor, A(pid: 1, executable: "/sbin/launchd", argv: [])]) == nil)
    }

    @Test func unknownAppFallsBackToItsBundleName() {
        let t3 = A(pid: 30, executable: "/Applications/T3 Code (Beta).app/Contents/MacOS/T3 Code (Beta)", argv: ["T3 Code (Beta)"])
        #expect(launcher([shell(10), t3, A(pid: 1, executable: "/sbin/launchd", argv: [])]) == "T3 Code (Beta)")
        #expect(launcher([]) == nil)
    }

    @Test func launchdManagedDistinguishesJobsFromOrphanedLaunches() {
        #expect(!PortScanner.isLaunchdManaged(ppid: 42, environment: ["XPC_SERVICE_NAME=homebrew.mxcl.redis"]))
        #expect(PortScanner.isLaunchdManaged(ppid: 1, environment: ["XPC_SERVICE_NAME=homebrew.mxcl.redis", "PATH=/usr/bin"]))
        #expect(PortScanner.isLaunchdManaged(ppid: 1, environment: []))
        // Headless CLI restarts and orphaned shell children reparented to PID 1 are not launchd jobs.
        #expect(!PortScanner.isLaunchdManaged(ppid: 1, environment: ["VIBEKIT_MANAGED=1", "XPC_SERVICE_NAME=homebrew.mxcl.redis"]))
        #expect(!PortScanner.isLaunchdManaged(ppid: 1, environment: ["XPC_SERVICE_NAME=0", "PATH=/usr/bin"]))
        #expect(!PortScanner.isLaunchdManaged(ppid: 1, environment: ["XPC_SERVICE_NAME=application.com.t3tools.t3code.13306541.13306552", "PATH=/usr/bin"]))
        #expect(!PortScanner.isLaunchdManaged(ppid: 1, environment: ["TERM_PROGRAM=ghostty", "PATH=/usr/bin"]))
    }
}

@Suite("Runner detection")
struct RunnerTests {
    @Test func nodeAndBunWatchModeAreRunners() {
        #expect(PortScanner.isWatchMode(["node", "--watch", "server.js"]))
        #expect(PortScanner.isWatchMode(["node", "--watch-path=src", "server.js"]))
        #expect(PortScanner.isWatchMode(["node", "--watch-path", "src", "server.js"]))
        #expect(PortScanner.isWatchMode(["bun", "--watch", "run", "dev"]))
        #expect(PortScanner.isWatchMode(["bun", "run", "--watch", "src/index.ts"]))
    }

    @Test func watchFlagForTheScriptDoesNotCount() {
        #expect(!PortScanner.isWatchMode(["node", "server.js", "--watch"]))
        #expect(!PortScanner.isWatchMode(["node", "server.js"]))
        #expect(!PortScanner.isWatchMode(["node", "--watch-preserve-output-only-is-not-a-flag", "x.js"]))
    }

    /// A runtime option's value, given as the next argument (`-r dotenv/config`, `--import tsx`), is not the script.
    /// Reading it as one stopped the search before `--watch`, so Stop left the watcher running and it brought the
    /// server back on the next save.
    @Test func watchAfterAnOptionWithASeparateValueCounts() {
        #expect(PortScanner.isWatchMode(["node", "-r", "dotenv/config", "--watch", "server.js"]))
        #expect(PortScanner.isWatchMode(["node", "--import", "tsx", "--watch", "src/index.ts"]))
        #expect(PortScanner.isWatchMode(["node", "--env-file", ".env", "--watch", "server.js"]))
        #expect(PortScanner.isWatchMode(["node", "--loader", "ts-node/esm", "--watch", "server.ts"]))
        #expect(PortScanner.isWatchMode(["node", "--require", "./env.cjs", "--max-old-space-size=4096", "--watch", "server.js"]))
        #expect(PortScanner.isWatchMode(["node", "--inspect-port", "9230", "--watch", "server.js"]))
    }

    @Test func watchAfterTheScriptOrSeparatorStillDoesNotCount() {
        #expect(!PortScanner.isWatchMode(["node", "-r", "./env.cjs", "server.js", "--watch"]))
        #expect(!PortScanner.isWatchMode(["node", "--import", "tsx", "server.ts", "--watch"]))
        #expect(!PortScanner.isWatchMode(["node", "--", "--watch"]))
        // A valued option at the end has nothing after it to skip.
        #expect(!PortScanner.isWatchMode(["node", "-r"]))
    }

    /// The watcher leads the unit, so Stop takes it with its child and Restart replays it with `--watch`.
    @Test func aWatcherWithPreloadedModulesLeadsItsChild() {
        let node = "/Users/dev/.nvm/versions/node/v22/bin/node"
        let watcher = process(30, node, ["node", "-r", "dotenv/config", "--watch", "server.js"])
        let child = process(31, node, [node, "-r", "dotenv/config", "server.js"])
        #expect(PortScanner().isRunner(watcher, child: child))
    }

    private func process(_ pid: pid_t, _ executable: String, _ argv: [String], env: [String] = ["PATH=/usr/bin:/bin"]) -> PortScanner.Inspected {
        PortScanner.Inspected(pid: pid, ppid: pid - 1, start: Date(), facts: ProcessFacts(comm: (executable as NSString).lastPathComponent,
                              executable: executable, argv: argv, cwd: "/Users/dev/code/app"), environment: env)
    }

    /// `wrangler dev` runs its CLI as `node .../wrangler/wrangler-dist/cli.js`, which starts workerd.
    @Test func wranglersCLIRunsItsWorker() {
        let node = "/Users/dev/.nvm/versions/node/v22/bin/node"
        let cli = process(20, node, [node, "--no-warnings", "/Users/dev/.nvm/versions/node/v22/lib/node_modules/wrangler/wrangler-dist/cli.js", "dev"])
        let workerd = process(21, "/Users/dev/.nvm/versions/node/v22/lib/node_modules/wrangler/node_modules/@cloudflare/workerd-darwin-arm64/bin/workerd",
                              ["workerd", "serve", "--binary"])
        #expect(PortScanner().isRunner(cli, child: workerd))
    }

    /// Wrangler's CLI holds a proxy port and leads the unit. The workerd grouped under it also holds the debugger on
    /// 9229, set through its config rather than argv, and names the worker's socket as "entry". Its argv counts too, so
    /// the worker's port wins without a `--port` flag (the port set in wrangler.toml).
    @Test func aGroupedWorkerNamesTheAppPort() {
        let node = "/Users/dev/.nvm/versions/node/v22/bin/node"
        let cli = process(20, node, [node, "/Users/dev/.nvm/versions/node/v22/lib/node_modules/wrangler/wrangler-dist/cli.js", "dev"])
        let workerd = process(21, "/Users/dev/.nvm/versions/node/v22/lib/node_modules/wrangler/node_modules/@cloudflare/workerd-darwin-arm64/bin/workerd",
                              ["workerd", "serve", "--binary", "--socket-addr=entry=localhost:43185", "--external-addr=loopback=127.0.0.1:61066"])
        let hints = PortScanner.portHints(chain: [cli], listeners: [cli, workerd])
        let ports = [9229, 43185, 61066].map { PortBinding(port: $0, address: "127.0.0.1", isIPv6: false) }
        #expect(PortScanner.orderedPorts(ports, argvs: hints).first?.port == 43185)
        // The CLI's argv alone names no port.
        #expect(PortScanner.orderedPorts(ports, hints: cli.facts.argv).first?.port == 9229)
    }

    /// `npm run dev` rewrites its argv into a title that drops npm's own options and argument boundaries. Restart runs
    /// the exact process below it, and replays the title only when nothing below is exact.
    @Test func restartRunsTheExactProcessBelowARewrittenTitle() throws {
        let node = "/opt/homebrew/bin/node"
        let npm = process(10, node, ["npm run dev"])
        let vite = process(12, node, [node, "/Users/dev/code/app/node_modules/.bin/vite", "--config", "my config.json"])
        #expect(PortScanner.launchSpec(for: [npm, vite])?.arguments == vite.facts.argv)
        let next = process(12, node, ["next-server (v15.1.0)"])
        let spec = try #require(PortScanner.launchSpec(for: [npm, next]))
        #expect(spec.viaShell)
        #expect(spec.arguments == ["npm run dev"])
    }

    /// `process.title = "api"` leaves macOS reporting `["api", ""]`: a title with no space and the old arguments
    /// blanked out. Replaying that ran node with an empty script, which sat at its prompt on Vibe Kit's open stdin,
    /// so Restart stopped a working server and reported success while nothing listened.
    @Test func aTitleWithoutSpacesIsNotReplayedAsArguments() throws {
        let node = "/opt/homebrew/bin/node"
        let api = process(12, node, ["api", ""])
        #expect(PortScanner.launchSpec(for: [api]) == nil)
        #expect(PortScanner.launchSpec(for: [process(12, node, ["api", "", ""])]) == nil)
        // Under `npm start`, the npm title is replayed instead of the child's.
        let spec = try #require(PortScanner.launchSpec(for: [process(10, node, ["npm start"]), api]))
        #expect(spec.viaShell)
        #expect(spec.arguments == ["npm start"])
    }
}

@Suite("Process trees")
struct ProcessTreeTests {
    @Test func aReusedPIDIsNotTakenForAChild() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let table: [pid_t: (ppid: pid_t, start: Date)] = [
            100: (1, t0),
            101: (100, t0.addingTimeInterval(1)),
            102: (101, t0.addingTimeInterval(2)),
            // An old process whose parent PID happens to be 100's: 100 was reused after it started.
            200: (100, t0.addingTimeInterval(-50)),
            300: (1, t0.addingTimeInterval(3)),
        ]
        let tree = ProcessControl.tree(of: 100, table: table)
        #expect(tree.map(\.pid) == [100, 101, 102])
        #expect(tree.map(\.start) == [t0, t0.addingTimeInterval(1), t0.addingTimeInterval(2)])
        #expect(ProcessControl.tree(of: 999, table: table).isEmpty)
    }
}
