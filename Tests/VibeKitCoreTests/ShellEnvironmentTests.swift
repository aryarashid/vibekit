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
        #expect(env.contains("PATH=/stand/in/bin"))
        #expect(env.contains("VIBEKIT_TEST=yes"))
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
