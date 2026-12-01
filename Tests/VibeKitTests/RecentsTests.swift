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
}
