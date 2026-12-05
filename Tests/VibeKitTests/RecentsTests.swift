import XCTest
@testable import VibeKit
import VibeKitCore

@MainActor
final class RecentsTests: XCTestCase {
    func testShortLivedServersThatExitOnTheirOwnAreNotRemembered() {
        // A test harness server that lived a few seconds.
        XCTAssertFalse(ServerStore.isWorthRemembering(reason: .exited, lifetime: 3, managed: false))
        // A real dev server stopped with Ctrl-C after a while.
        XCTAssertTrue(ServerStore.isWorthRemembering(reason: .exited, lifetime: 600, managed: false))
        // Stopped from Vibe Kit, or crashed, is always worth a row, however short.
        XCTAssertTrue(ServerStore.isWorthRemembering(reason: .stopped, lifetime: 2, managed: false))
        XCTAssertTrue(ServerStore.isWorthRemembering(reason: .crashed(code: 1), lifetime: 2, managed: false))
        // One Vibe Kit started is kept, so an exit code that arrives after the port closed can still mark a crash.
        XCTAssertTrue(ServerStore.isWorthRemembering(reason: .exited, lifetime: 3, managed: true))
    }

    /// Two copies of one command on different ports (`PORT=3001 npm start`). Stopping one must not hide it from
    /// Recently Stopped just because the other copy is still running.
    func testAnotherCopyStillRunningIsNotTheStoppedOneBack() {
        let spec = LaunchSpec(executable: "/usr/bin/env", arguments: ["node", "server.js"], directory: "/Users/dev/app",
                              viaShell: false, environment: nil)
        func server(_ id: String, port: UInt16) -> Server {
            Server(id: id, pid: 1, rootPid: 1, listenerPids: [1], startDate: Date(), ports: [PortBinding(port: port, address: "127.0.0.1", isIPv6: false)],
                   framework: .node, project: nil, processName: "node", executable: "/usr/bin/node", command: "node server.js",
                   directory: "/Users/dev/app", launch: spec)
        }
        let recent = RecentServer(title: "app", frameworkName: "Node.js", frameworkColor: nil, port: 3001, branch: nil,
                                  launch: spec, stoppedAt: Date())
        let survivor = server("survivor", port: 3000)
        XCTAssertTrue(ServerStore.returned([recent], running: [survivor], previousIDs: ["survivor", "stopped"]).isEmpty)
        // The same command started again is new since the last scan, so it is the stopped one back.
        XCTAssertEqual(ServerStore.returned([recent], running: [survivor, server("again", port: 3001)],
                                            previousIDs: ["survivor"]), [recent.id])
    }

    func testRowsSayHowTheyStoppedInWholeUnits() {
        let now = Date(timeIntervalSince1970: 100_000)
        func label(_ reason: StopReason?, _ secondsAgo: TimeInterval) -> String {
            let spec = LaunchSpec(executable: "/usr/bin/env", arguments: ["npm", "run", "dev"], directory: "/tmp",
                                  viaShell: false, environment: nil)
            let recent = RecentServer(title: "app", frameworkName: "Vite", frameworkColor: nil, port: 5173, branch: nil,
                                      launch: spec, stoppedAt: now.addingTimeInterval(-secondsAgo), reason: reason)
            return RecentRow.whenLabel(recent, now: now)
        }
        XCTAssertEqual(label(.exited, 14 * 60), "exited 14m ago")
        XCTAssertEqual(label(.stopped, 19 * 3600 + 3 * 60), "stopped 19h ago")
        XCTAssertEqual(label(.stopped, 20), "stopped just now")
        XCTAssertEqual(label(nil, 3 * 86_400), "3d ago")
    }

    /// One entry the app cannot read must not wipe Recently Stopped, which the next save would make permanent.
    func testOneUnreadableEntryKeepsTheRestOfRecentlyStopped() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vk-recents-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let spec = LaunchSpec(executable: "vite", arguments: ["vite"], directory: "/tmp/kept", viaShell: false, environment: nil)
        let kept = RecentServer(title: "Kept", frameworkName: "Vite", frameworkColor: nil, port: 5173, branch: nil,
                                launch: spec, stoppedAt: Date(timeIntervalSince1970: 1_000), reason: .stopped)
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode([kept, kept])) as? [[String: Any]])
        entries[0]["reason"] = ["timedOut": [:] as [String: Any]]
        try JSONSerialization.data(withJSONObject: entries).write(to: directory.appendingPathComponent("recents.json"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "VibeKitTests.\(UUID().uuidString)"))
        let store = ServerStore(settings: Settings(defaults: defaults), persistenceDirectory: directory)
        XCTAssertEqual(store.recents, [kept])
    }
}
