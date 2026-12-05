import Darwin
import Foundation
import Testing
@testable import VibeKitCore

/// Every server start reads the user's login shell environment. These use a stand-in shell script, so the tests do not
/// depend on the machine's real shell or its rc files.
@Suite("Shell environment")
struct ShellEnvironmentTests {
    private static func makeShell(_ body: String) throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vibekit-shell-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let shell = directory.appendingPathComponent("shell")
        try ("#!/bin/sh\n" + body).write(to: shell, atomically: true, encoding: .utf8)
        chmod(shell.path, 0o755)
        return shell
    }

    @Test func readsTheEnvironmentTheShellPrints() async throws {
        let shell = try Self.makeShell(#"printf '\n__VIBEKIT_ENV__\n'; printf 'PATH=/stand/in/bin\0VIBEKIT_TEST=yes\0'"#)
        defer { try? FileManager.default.removeItem(at: shell.deletingLastPathComponent()) }

        let env = ShellEnvironment.load(shell: shell.path, timeout: 5)
        // Bools, so a failure does not print the whole environment of the machine running the tests.
        let path = env.contains("PATH=/stand/in/bin"), variable = env.contains("VIBEKIT_TEST=yes")
        #expect(path)
        #expect(variable)
    }

    /// A shell that prints no PATH (or times out) is a failed read. `read` says so, so the app does not keep the
    /// fallback as if it were the shell's environment; `load` still hands back a usable one.
    @Test func aReadWithoutPATHFailsAndLoadFallsBack() async throws {
        let shell = try Self.makeShell(#"printf '\n__VIBEKIT_ENV__\n'; printf 'VIBEKIT_TEST=yes\0'"#)
        defer { try? FileManager.default.removeItem(at: shell.deletingLastPathComponent()) }

        #expect(ShellEnvironment.read(shell: shell.path, timeout: 5) == nil)
        let env = ShellEnvironment.load(shell: shell.path, timeout: 5)
        let hasPath = env.contains { $0.hasPrefix("PATH=") }, kept = env.contains("VIBEKIT_TEST=yes")
        #expect(hasPath)
        #expect(!kept)
    }

    /// An rc file that starts something in the background (`(daemon &)`, `cmd &`) hands it the shell's stdout. The shell
    /// prints the environment and exits, but the pipe stays open while that job runs. Waiting for end of file timed out,
    /// threw the complete environment away, and every server started with the fallback PATH instead.
    @Test func aBackgroundJobHoldingStdoutDoesNotLoseTheEnvironment() async throws {
        let shell = try Self.makeShell("""
        dir=$(dirname "$0")
        sleep 20 &
        echo $! > "$dir/job"
        export VIBEKIT_TEST=from-rc
        exec /bin/sh -c "$2"
        """)
        let directory = shell.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }
        defer {
            if let job = (try? String(contentsOf: directory.appendingPathComponent("job"), encoding: .utf8))
                .flatMap({ pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) { kill(job, SIGKILL) }
        }

        let started = Date()
        let env = ShellEnvironment.load(shell: shell.path, timeout: 4)
        // A Bool, so a failure does not print the whole environment of the machine running the tests.
        let kept = env.contains("VIBEKIT_TEST=from-rc")
        #expect(kept, "The environment the shell printed was thrown away")
        #expect(Date().timeIntervalSince(started) < 3, "Reading waited for the background job instead of the shell")
    }

    /// The reader waited for a thread from Dispatch's shared pool. When other work held that pool (a busy app, or
    /// tests running side by side on a small CI machine), the shell's output sat unread in the pipe until the timeout,
    /// and the read fell back as if the shell had hung.
    @Test func aBusyDispatchPoolDoesNotDelayTheRead() async throws {
        let shell = try Self.makeShell(#"printf '\n__VIBEKIT_ENV__\n'; printf 'PATH=/stand/in/bin\0__VIBEKIT_ENV_END__\n'"#)
        defer { try? FileManager.default.removeItem(at: shell.deletingLastPathComponent()) }

        let release = DispatchSemaphore(value: 0)
        let blockers = 128
        for _ in 0..<blockers { DispatchQueue.global().async { release.wait() } }
        defer { for _ in 0..<blockers { release.signal() } }

        let started = Date()
        let env = ShellEnvironment.read(shell: shell.path, timeout: 3)
        let elapsed = Date().timeIntervalSince(started)
        #expect(env != nil, "The read fell back after \(elapsed) seconds")
        #expect(elapsed < 2, "The read waited \(elapsed) seconds for a free thread")
    }

    /// An interactive zsh ignores SIGTERM, so a login shell stuck in its rc file (a network call, a prompt waiting for
    /// input) outlived the timeout, along with whatever it was waiting on, for as long as the app ran and after.
    @Test func aShellThatHangsIsKilledWithItsChildrenAtTheTimeout() async throws {
        let shell = try Self.makeShell("""
        trap '' TERM
        dir=$(dirname "$0")
        sleep 20 &
        echo $! > "$dir/child"
        echo $$ > "$dir/shell.pid"
        wait
        """)
        let directory = shell.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: directory) }

        let started = Date()
        let env = ShellEnvironment.load(shell: shell.path, timeout: 1)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(env.contains { $0.hasPrefix("PATH=") }, "A timeout falls back to a usable environment")

        func pid(_ name: String) -> pid_t? {
            (try? String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8))
                .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let shellPid = try #require(pid("shell.pid"), "The stand-in shell never ran")
        let childPid = try #require(pid("child"), "The stand-in shell never started its child")
        defer { kill(shellPid, SIGKILL); kill(childPid, SIGKILL) }

        for _ in 0..<20 where ProcessControl.isAlive(shellPid) || ProcessControl.isAlive(childPid) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!ProcessControl.isAlive(shellPid), "The shell outlived the timeout")
        #expect(!ProcessControl.isAlive(childPid), "What the shell was waiting on outlived the timeout")
    }
}
