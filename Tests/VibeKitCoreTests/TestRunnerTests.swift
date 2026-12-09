import Foundation
import Testing
@testable import VibeKitCore

private let home = "/Users/dev"
private let app = "/Users/dev/code/app"
private let classifier = Classifier(home: home, isProject: { _ in false }, fileExists: { $0 == "/Users/dev/code/api/go.mod" })
private let node = "/Users/dev/.nvm/versions/node/v22.0.0/bin/node"
private let python = "/opt/homebrew/Cellar/python@3.13/3.13.1/Frameworks/Python.framework/Versions/3.13/Resources/Python.app/Contents/MacOS/Python"

private func facts(_ executable: String, _ argv: [String], cwd: String? = app) -> ProcessFacts {
    ProcessFacts(comm: (executable as NSString).lastPathComponent, executable: executable, argv: argv, cwd: cwd)
}

/// A test that starts a server holds a port while the suite runs. Every command line here was read from a real run
/// of that runner, with a test that listened on a port, except `go test`, whose binary name comes from its source.
@Suite("Test runners")
struct TestRunnerTests {
    @Test func vitestWorkersAndTheRunnerItself() {
        // Vitest 4, the default forks pool: the test's port belongs to a worker.
        let pnpm = "\(app)/node_modules/.pnpm/vitest@4.1.12_vite@6.4.6/node_modules/vitest"
        let worker = facts(node, [node, "--experimental-import-meta-resolve", "--require", "\(pnpm)/suppress-warnings.cjs",
                                  "--conditions", "node", "--conditions", "development", "\(pnpm)/dist/workers/forks.js"])
        #expect(classifier.classify(worker) == .testRunner)
        // `--pool=threads` runs tests inside the runner, so the port is the runner's own.
        #expect(classifier.classify(facts(node, ["node", "node_modules/vitest/vitest.mjs", "run", "--pool=threads"])) == .testRunner)
        #expect(classifier.classify(facts(node, ["node", "\(app)/node_modules/.bin/vitest"])) == .testRunner)
        // The same under Bun: `bun --bun vitest run`.
        let bun = "/Users/dev/.bun/bin/bun"
        #expect(classifier.classify(facts(bun, ["bun", "--bun", "node_modules/vitest/vitest.mjs", "run"])) == .testRunner)
        #expect(classifier.classify(facts(bun, [bun, "--experimental-import-meta-resolve", "--require", "\(pnpm)/suppress-warnings.cjs",
                                                "--conditions", "node", "--conditions", "development",
                                                "\(pnpm)/dist/workers/forks.js"])) == .testRunner)
        // Vitest 3 renames the runner and its workers.
        #expect(classifier.classify(facts(node, ["node (vitest)", "", ""])) == .testRunner)
        #expect(classifier.classify(facts(node, ["node (vitest 1)", "", ""])) == .testRunner)
    }

    @Test func jestWorkersAndInBandRuns() {
        let worker = facts(node, [node, "\(app)/node_modules/jest-worker/build/workers/processChild.js"])
        #expect(classifier.classify(worker) == .testRunner)
        #expect(classifier.classify(facts(node, ["node", "node_modules/jest/bin/jest.js", "--runInBand", "a.test.js"])) == .testRunner)
        #expect(classifier.classify(facts(node, ["node", "--experimental-vm-modules", "node_modules/.bin/jest"])) == .testRunner)
    }

    @Test func playwrightTestRunsButNotItsReportServer() {
        let worker = facts(node, [node, "\(app)/node_modules/playwright/lib/worker/workerProcessEntry.js"])
        #expect(classifier.classify(worker) == .testRunner)
        #expect(classifier.classify(facts(node, ["node", "node_modules/@playwright/test/cli.js", "test"])) == .testRunner)
        #expect(classifier.classify(facts(node, ["node", "node_modules/.bin/playwright", "test", "--project=chromium"])) == .testRunner)
        // The HTML report and the trace viewer are pages to open.
        #expect(classifier.classify(facts(node, ["node", "node_modules/@playwright/test/cli.js", "show-report"])) == .node)
        #expect(classifier.classify(facts(node, ["node", "node_modules/.bin/playwright", "show-trace", "trace.zip"])) == .node)
    }

    @Test func mochaInOneProcessAndInParallel() {
        #expect(classifier.classify(facts(node, ["node", "node_modules/mocha/bin/mocha.js"])) == .testRunner)
        #expect(classifier.classify(facts(node, ["node", "node_modules/.bin/mocha", "--parallel"])) == .testRunner)
        #expect(classifier.classify(facts(node, [node, "\(app)/node_modules/mocha/lib/nodejs/worker.cjs"])) == .testRunner)
    }

    @Test func nodeBunAndDenoTestCommands() {
        #expect(classifier.classify(facts(node, ["node", "--test"])) == .testRunner)
        // `node --test` runs each file as `node <file>`.
        #expect(classifier.classify(facts(node, [node, "hold.test.js"])) == .testRunner)
        #expect(classifier.classify(facts(node, ["node", "--import", "tsx", "test/login.spec.ts"])) == .testRunner)
        #expect(classifier.classify(facts("/Users/dev/.bun/bin/bun", ["bun", "test"])) == .testRunner)
        #expect(classifier.classify(facts("/Users/dev/.deno/bin/deno", ["deno", "test", "--allow-net"])) == .testRunner)
    }

    @Test func pythonTestRunners() {
        #expect(classifier.classify(facts(python, [python, ".venv/bin/pytest", "-q"])) == .testRunner)
        #expect(classifier.classify(facts(python, [python, "-m", "pytest", "-q"])) == .testRunner)
        #expect(classifier.classify(facts(python, [python, "-m", "unittest", "test_hold"])) == .testRunner)
        #expect(classifier.classify(facts(python, [python, "-X", "dev", "-m", "pytest"])) == .testRunner)
        // Django's LiveServerTestCase serves on a port of its own during `manage.py test`.
        #expect(classifier.classify(facts(python, [python, "manage.py", "test", "app"])) == .testRunner)
    }

    @Test func compiledTestBinaries() {
        // cargo test, in the layout of current and of older cargo versions.
        #expect(classifier.classify(facts("\(app)/target/debug/build/app/f407b47cb8340083/out/app-f407b47cb8340083",
                                          ["\(app)/target/debug/build/app/f407b47cb8340083/out/app-f407b47cb8340083"])) == .testRunner)
        #expect(classifier.classify(facts("\(app)/target/debug/deps/my_api-0a1b2c3d4e5f6789", ["my_api-0a1b2c3d4e5f6789"])) == .testRunner)
        // Cargo used to keep `target/debug/<crate>` as a hard link to `deps/<crate>-<hash>`, and macOS names a running
        // process by whichever link was looked up last. A `cargo run` server is known by the name it was started with.
        #expect(classifier.classify(facts("\(app)/target/debug/deps/my_api-0a1b2c3d4e5f6789", ["target/debug/my_api"])) == .rust)
        #expect(classifier.classify(facts("\(app)/target/debug/examples/demo-0a1b2c3d4e5f6789",
                                          ["\(app)/target/debug/examples/demo", "--port", "8080"])) == .rust)
        // go test builds `<package>.test`, into its build folder or wherever `go test -c` puts it.
        #expect(classifier.classify(facts("/private/var/folders/x/T/go-build123/b001/api.test", ["api.test", "-test.v"],
                                          cwd: "/Users/dev/code/api")) == .testRunner)
        #expect(classifier.classify(facts("/Users/dev/code/api/api.test", ["./api.test"], cwd: "/Users/dev/code/api")) == .testRunner)
    }

    /// The servers the same tools run stay dev servers.
    @Test func serversStayServers() {
        #expect(classifier.classify(facts(node, ["node", "server.js"])) == .node)
        // A flag after the script is the script's own.
        #expect(classifier.classify(facts(node, ["node", "server.js", "--test"])) == .node)
        #expect(classifier.classify(facts(node, ["node", "scripts/test-server.js"])) == .node)
        #expect(classifier.classify(facts(node, ["node", "\(app)/node_modules/.bin/vite", "--port", "5173"])) == .vite)
        // Next.js runs its own copy of jest-worker for its render and build workers.
        #expect(classifier.classify(facts(node, [node, "\(app)/node_modules/next/dist/compiled/jest-worker/processChild.js"])) == .next)
        #expect(classifier.classify(facts("/Users/dev/.bun/bin/bun", ["bun", "run", "dev"])) == .bun)
        #expect(classifier.classify(facts("/Users/dev/.bun/bin/bun", ["bun", "test.ts"])) == .bun)
        #expect(classifier.classify(facts("/Users/dev/.deno/bin/deno", ["deno", "run", "--allow-net", "main.ts"])) == .deno)
        #expect(classifier.classify(facts(python, [python, "manage.py", "runserver"])) == .django)
        #expect(classifier.classify(facts(python, [python, "app.py"])) == .python)
        #expect(classifier.classify(facts(python, [python, "-m", "http.server", "8000"])) == .pythonHTTP)
        #expect(classifier.classify(facts("\(app)/target/debug/app", ["target/debug/app"])) == .rust)
        #expect(classifier.classify(facts("\(app)/target/release/my-api", ["my-api"])) == .rust)
        #expect(classifier.classify(facts("/private/var/folders/x/T/go-build123/b001/exe/main", ["main"], cwd: "/Users/dev/code/api")) == .go)
        #expect(classifier.classify(facts("/Users/dev/code/api/bin/api", ["./bin/api"], cwd: "/Users/dev/code/api")) == .go)
    }

    /// A test runner is listed with the other listeners: no Restart, no launcher, and nothing for Recently Stopped.
    @Test func listedWithOtherListeners() {
        #expect(Framework.testRunner.category == .other)
        #expect(!Framework.testRunner.speaksHTTP)
    }

    /// A server that a test spawned is a row of its own, without the test run above it. Read from `bun test` running
    /// a test that spawned `bun server.js`: the row was a Bun server whose command to start again was `bun test`.
    @Test func aServerStartedByATestDoesNotTakeTheTestRunWithIt() {
        let bun = "/Users/dev/.bun/bin/bun"
        let started = Date()
        func process(_ pid: pid_t, _ argv: [String]) -> PortScanner.Inspected {
            PortScanner.Inspected(pid: pid, ppid: pid - 100, start: started.addingTimeInterval(TimeInterval(pid)),
                                  facts: ProcessFacts(pid: pid, comm: "bun", executable: bun, argv: argv, cwd: app), environment: [])
        }
        let server = process(500, ["bun", "server.js"])
        func chain(under parent: PortScanner.Inspected) -> [pid_t] {
            let info = { (p: PortScanner.Inspected) in LibProc.ShortInfo(pid: p.pid, ppid: p.ppid, pgid: p.pid, uid: getuid(), comm: "bun") }
            return PortScanner().launchChain(
                from: server,
                table: [server.pid: info(server), parent.pid: info(parent)],
                children: [parent.pid: [server.pid], parent.ppid: [parent.pid]],
                listeners: [server.pid: [PortBinding(port: 4598, address: "127.0.0.1", isIPv6: false)]],
                lookup: { $0 == parent.pid ? parent : nil }
            ).map(\.pid)
        }
        #expect(chain(under: process(400, ["bun", "test"])) == [500])
        #expect(chain(under: process(400, ["bun", "run", "dev"])) == [400, 500], "a runner that is not a test still joins its server")
    }
}
