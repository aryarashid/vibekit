import Foundation
import Testing
@testable import VibeKitCore

/// uvicorn `--reload` and `--workers` bind the socket in the parent and serve it from a multiprocessing spawn worker,
/// `python -c "from multiprocessing.spawn import spawn_main; ..." --multiprocessing-fork`. This runs the same shape with
/// the system Python and scans it for real.
@Suite("Spawn workers", .serialized)
struct SpawnWorkerTests {
    private static let script = """
    import multiprocessing as mp, socket, sys, time
    def serve(sock):
        sock.listen(16)
        while True: time.sleep(1)
    if __name__ == "__main__":
        mp.set_start_method("spawn")
        s = socket.socket(); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(16)
        mp.Process(target=serve, args=(s,), daemon=True).start()
        while True: time.sleep(1)
    """

    /// Runs `script` as `<folder>/<scriptPath>` from `folder`, waits until two processes hold the port, and returns the
    /// servers that hold it.
    private func scanSpawned(scriptPath: String, project: Bool) async throws -> [Server] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("vk-spawn-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(scriptPath)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.script.write(to: file, atomically: true, encoding: .utf8)
        if project { try "".write(to: folder.appendingPathComponent("pyproject.toml"), atomically: true, encoding: .utf8) }

        var port: UInt16 = 0
        repeat { port = UInt16.random(in: 20_000...40_000) } while !Network.isPortFree(port)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", scriptPath, String(port), "--reload"]
        process.currentDirectoryURL = folder
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        defer {
            for pid in PortScanner.processTree(of: process.processIdentifier).reversed() { kill(pid, SIGKILL) }
        }

        let scanner = PortScanner()
        var holding: [Server] = []
        for _ in 0..<60 {
            holding = scanner.scan(usageFor: [], fullSweep: true).filter { $0.ports.contains { $0.port == port } }
            if holding.flatMap(\.listenerPids).count >= 2 { return holding }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("The spawn worker never listened on \(port)")
        return holding
    }

    @Test func aUvicornWorkerJoinsItsServer() async throws {
        let servers = try await scanSpawned(scriptPath: "bin/uvicorn", project: true)
        #expect(servers.count == 1)
        let server = try #require(servers.first)
        #expect(server.framework == .uvicorn)
        #expect(server.listenerPids.count == 2)
    }

    /// Under a Python program Vibe Kit does not recognise, the worker keeps its own row, so stopping it never stops
    /// that program.
    @Test func aWorkerUnderAnyOtherProgramStaysOnItsOwn() async throws {
        let servers = try await scanSpawned(scriptPath: "pool.py", project: false)
        #expect(servers.count == 2)
        #expect(servers.allSatisfy { $0.rootPid == $0.pid })
    }
}
