import Darwin
import XCTest
@testable import VibeKit

final class SingleInstanceTests: XCTestCase {
    private let applications = "/Applications/Vibe Kit.app"
    private let userApplications = "/Users/me/Applications/Vibe Kit.app"
    private let diskImage = "/Volumes/Vibe Kit/Vibe Kit.app"
    private let translocated = "/private/var/folders/x/T/AppTranslocation/0A1B/d/Vibe Kit.app"

    private func copy(_ pid: pid_t, _ path: String) -> SingleInstance.Copy { .init(pid: pid, bundlePath: path) }

    func testAloneItRuns() {
        XCTAssertEqual(SingleInstance.decide(bundlePath: applications, holdsLock: true, others: []), .run)
        XCTAssertEqual(SingleInstance.decide(bundlePath: diskImage, holdsLock: true, others: []), .run)
    }

    /// The first run: open the disk image, drag the app to Applications, open it from there.
    func testAnInstalledCopyTakesOverFromADiskImageOrDownloadsCopy() {
        let dmg = copy(10, diskImage)
        let downloads = copy(11, translocated)
        // The disk image copy is 1.4.12 or later and holds the lock.
        XCTAssertEqual(SingleInstance.decide(bundlePath: applications, holdsLock: false, others: [dmg]), .replace([10]))
        // The disk image copy is 1.4.11 or older and holds no lock.
        XCTAssertEqual(SingleInstance.decide(bundlePath: applications, holdsLock: true, others: [dmg]), .replace([10]))
        XCTAssertEqual(SingleInstance.decide(bundlePath: userApplications, holdsLock: false, others: [dmg, downloads]),
                       .replace([10, 11]))
    }

    func testAnInstalledCopyIsNeverQuit() {
        let installed = copy(20, applications)
        // Opening the disk image again while the installed copy runs shows the installed copy.
        XCTAssertEqual(SingleInstance.decide(bundlePath: diskImage, holdsLock: false, others: [installed]), .handOff(installed))
        // A second installed copy, in ~/Applications, does the same.
        XCTAssertEqual(SingleInstance.decide(bundlePath: userApplications, holdsLock: false, others: [installed]),
                       .handOff(installed))
        // An installed copy and a disk image copy are both running: show the installed one, quit nothing.
        XCTAssertEqual(SingleInstance.decide(bundlePath: applications, holdsLock: false,
                                             others: [copy(21, diskImage), installed]), .handOff(installed))
        // Holding the lock, an installed copy still quits only the temporary copies.
        XCTAssertEqual(SingleInstance.decide(bundlePath: applications, holdsLock: true,
                                             others: [copy(21, diskImage), installed]), .replace([21]))
    }

    func testATemporaryCopyHandsOffToAnotherTemporaryCopy() {
        let dmg = copy(30, diskImage)
        XCTAssertEqual(SingleInstance.decide(bundlePath: translocated, holdsLock: false, others: [dmg]), .handOff(dmg))
    }

    /// 1.4.11 and older hold no lock, so a new copy gets it even while an older copy runs. A copy that is done
    /// launching is that older copy, so the new one hands off to it.
    func testAnOlderCopyThatHoldsNoLockIsStillFound() {
        let installed = copy(50, applications)
        // Opening the new version from its disk image while 1.4.11 runs from Applications.
        XCTAssertEqual(SingleInstance.decide(bundlePath: diskImage, holdsLock: true, others: [installed]), .handOff(installed))
        // Opening a second installed copy while 1.4.11 runs.
        XCTAssertEqual(SingleInstance.decide(bundlePath: userApplications, holdsLock: true, others: [installed]),
                       .handOff(installed))
        // An installed new copy still takes over from an older disk image copy first.
        XCTAssertEqual(SingleInstance.decide(bundlePath: applications, holdsLock: true, others: [copy(51, diskImage)]),
                       .replace([51]))
    }

    /// Exiting when no other copy is alive would leave the user with no Vibe Kit, which is worse than two.
    func testItNeverExitsWithoutALiveCopyToShow() {
        // Holding the lock, a copy still launching started at the same moment and will hand off to this one.
        let launching = SingleInstance.Copy(pid: 40, bundlePath: userApplications, launched: false)
        XCTAssertEqual(SingleInstance.decide(bundlePath: applications, holdsLock: true, others: [launching]), .run)
        XCTAssertEqual(SingleInstance.decide(bundlePath: diskImage, holdsLock: true,
                                             others: [.init(pid: 41, bundlePath: applications, launched: false)]), .run)
        // The lock is held but the holder is not visible yet.
        XCTAssertEqual(SingleInstance.decide(bundlePath: applications, holdsLock: false, others: []), .run)
        XCTAssertEqual(SingleInstance.decide(bundlePath: diskImage, holdsLock: false, others: []), .run)
    }

    // MARK: Lock

    private func temporaryLockFile() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VibeKitTests.lock.\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("app.lock")
    }

    func testOnlyOneHolderAtATimeAndClosingReleasesIt() throws {
        let file = temporaryLockFile()
        let first = try XCTUnwrap(SingleInstance.tryLock(file), "creates the folder and takes the lock")
        XCTAssertNil(SingleInstance.tryLock(file), "a second open file cannot take it")
        close(first)
        let second = try XCTUnwrap(SingleInstance.tryLock(file), "free again once the holder closes it, as on exit")
        close(second)
    }

    /// A server Vibe Kit started must not keep the lock after Vibe Kit quits, or the next launch would wait on it.
    func testServersStartedByVibeKitDoNotInheritTheLock() throws {
        let file = temporaryLockFile()
        let fd = try XCTUnwrap(SingleInstance.tryLock(file))
        XCTAssertNotEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, 0)

        // A plain spawn that passes on every descriptor not marked close-on-exec.
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("30"), nil]
        defer { argv.forEach { free($0) } }
        XCTAssertEqual(posix_spawn(&pid, "/bin/sleep", nil, nil, argv, environ), 0)
        defer {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }

        close(fd)
        let again = try XCTUnwrap(SingleInstance.tryLock(file), "the child must not hold the lock")
        close(again)
    }
}
