import Darwin
import Foundation
import Testing
@testable import VibeKitCore

/// Some dev servers quit when their stdin closes (Create React App does). A server Vibe Kit starts must keep running
/// after Vibe Kit quits, crashes or relaunches to install an update, so its stdin must not depend on Vibe Kit staying alive.
@Suite("Spawned stdin")
struct SpawnStdinTests {
    @Test func aServerOutlivesTheAppThatStartedIt() async throws {
        let log = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vibekit-stdin-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        // The exit test runs in a child process that inherits this environment.
        setenv("VIBEKIT_STDIN_TEST_LOG", log.path, 1)
        defer { unsetenv("VIBEKIT_STDIN_TEST_LOG") }

        // Stand-in for Vibe Kit: start a server that exits when stdin closes, then quit.
        await #expect(processExitsWith: .success) {
            guard let path = ProcessInfo.processInfo.environment["VIBEKIT_STDIN_TEST_LOG"] else { exit(2) }
            let spec = LaunchSpec(executable: "/bin/sh", arguments: ["sh", "-c", "echo $$; cat > /dev/null; echo stdin-closed"],
                                  directory: NSTemporaryDirectory(), viaShell: false, environment: nil)
            guard (try? ProcessControl.spawn(spec, environment: ["PATH=/usr/bin:/bin"], log: URL(fileURLWithPath: path))) != nil
            else { exit(3) }
            // Wait for the server to start before quitting.
            for _ in 0..<50 where ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").isEmpty {
                usleep(20_000)
            }
            exit(0)
        }

        let pidLine = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").first
        let pid = try #require(pidLine.flatMap { pid_t($0) })
        let started = LibProc.startDate(pid)
        defer { if let started { ProcessControl.forceKill(root: pid, started: started) } }

        try await Task.sleep(for: .seconds(1))
        #expect(!(try String(contentsOf: log, encoding: .utf8)).contains("stdin-closed"))
        #expect(ProcessControl.isAlive(pid))
    }
}
