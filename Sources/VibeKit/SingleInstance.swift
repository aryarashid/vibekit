import AppKit
import Darwin

/// Keeps one Vibe Kit in the menu bar.
///
/// macOS starts a second copy when the app is opened from another path, which happens on the most common first run:
/// open the disk image, drag the app to Applications, open it from there. Two copies then show two icons, fight over
/// ⌃⌥⌘V, both scan, both write the same files, and the disk image cannot be ejected while its copy runs.
///
/// The GUI holds a lock file for its whole life. The kernel drops the lock when the process exits, and the command
/// line never takes it, so a held lock always means a live menu bar copy. Copies up to 1.4.11 hold no lock, so the
/// running-apps list is checked too.
///
/// The rule that matters most: never leave the user with no Vibe Kit. This copy exits only when it can see another
/// menu bar copy that is alive, and it reopens that copy so its panel shows. When in doubt, it runs.
enum SingleInstance {
    struct Copy: Equatable, Sendable {
        let pid: pid_t
        let bundlePath: String
        /// Done launching. A copy still deciding in `claim()` has not started its app yet.
        var launched = true
    }

    enum Decision: Equatable {
        /// Start as usual.
        case run
        /// Quit these copies running from a disk image or Gatekeeper's temporary folder, then start.
        case replace([pid_t])
        /// Show this copy's panel and exit.
        case handOff(Copy)
    }

    /// What this copy should do, given whether it got the lock and which other menu bar copies are running.
    static func decide(bundlePath: String, holdsLock: Bool, others: [Copy]) -> Decision {
        let temporary = others.filter { Settings.isRunningFromTemporaryLocation(bundlePath: $0.bundlePath) }
        // An installed copy takes over from copies that will stop working once the disk image is ejected.
        // It never quits an installed copy.
        if Settings.isInstalled(at: bundlePath) && !temporary.isEmpty {
            if holdsLock || temporary.count == others.count { return .replace(temporary.map(\.pid)) }
        }
        // Holding the lock means no other copy from 1.4.12 on is running, so a copy that is done launching is an older
        // one, such as 1.4.11 still running while the new version opens from its disk image. One still launching
        // started at the same moment and will hand off to this one, so handing off to it could leave none running.
        let candidates = holdsLock ? others.filter(\.launched) : others
        if let target = candidates.first(where: { Settings.isInstalled(at: $0.bundlePath) }) ?? candidates.first {
            return .handOff(target)
        }
        // Nothing to show: no copy is visible yet, or the only one is still launching. Run rather than risk having no
        // Vibe Kit at all.
        return .run
    }

    // MARK: Lock

    static var lockFile: URL { ServerStore.supportDirectory.appendingPathComponent("app.lock") }

    /// Opens `file` and takes an exclusive lock without waiting. Returns the descriptor, or nil when another process
    /// holds the lock. Close-on-exec, so servers Vibe Kit starts never inherit it and keep it after Vibe Kit quits.
    static func tryLock(_ file: URL) -> Int32? {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            close(fd)
            return nil
        }
        return fd
    }

    /// True when `file` cannot be opened at all, so there is no lock to go by.
    private static func lockUnavailable(_ file: URL) -> Bool {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(file.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return true }
        close(fd)
        return false
    }

    /// Held until the process exits.
    @MainActor private static var heldLock: Int32?

    // MARK: Launch

    /// Call before starting the app. False means another copy now has the user's attention and this one should exit.
    @MainActor static func claim(bundlePath: String = Bundle.main.bundlePath) -> Bool {
        guard bundlePath.hasSuffix(".app"), let bundleID = Bundle.main.bundleIdentifier else { return true }
        let file = lockFile
        // A copy that is quitting still holds the lock for a moment, for example right after `install.sh` quits it.
        heldLock = retry(for: .seconds(1)) { tryLock(file) }
        var holdsLock = heldLock != nil || lockUnavailable(file)
        var replaced = false
        while true {
            let others = runningCopies(bundleID: bundleID)
            switch decide(bundlePath: bundlePath, holdsLock: holdsLock, others: others) {
            case .run:
                return true
            case .replace(let pids):
                guard !replaced else { return true }
                replaced = true
                quit(pids)
                if heldLock == nil { heldLock = retry(for: .seconds(2)) { tryLock(file) } }
                holdsLock = heldLock != nil
            case .handOff(let copy):
                NSLog("Vibe Kit: already running from \(copy.bundlePath), showing that copy instead")
                reopen(copy)
                return false
            }
        }
    }

    /// Other menu bar copies of this app. Command line runs of the same binary are not apps, so they never appear.
    @MainActor private static func runningCopies(bundleID: String) -> [Copy] {
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.bundleIdentifier == bundleID, app.processIdentifier != me, !app.isTerminated,
                  app.activationPolicy != .prohibited, isAlive(app.processIdentifier),
                  let path = app.bundleURL?.path else { return nil }
            return Copy(pid: app.processIdentifier, bundlePath: path, launched: app.isFinishedLaunching)
        }
    }

    /// Asks each copy to quit, and forces it after a few seconds. Only ever copies from a temporary location.
    @MainActor private static func quit(_ pids: [pid_t]) {
        let apps = pids.compactMap { NSRunningApplication(processIdentifier: $0) }
        apps.forEach { $0.terminate() }
        if retry(for: .seconds(3), { apps.allSatisfy { !isAlive($0.processIdentifier) } ? true : nil }) == nil {
            apps.forEach { $0.forceTerminate() }
            _ = retry(for: .seconds(1)) { apps.allSatisfy { !isAlive($0.processIdentifier) } ? true : nil }
        }
    }

    /// Opening a running app's bundle again makes it show its panel. If it quit in the meantime, this starts it.
    private static func reopen(_ copy: Copy) {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = [copy.bundlePath]
        try? open.run()
        open.waitUntilExit()
    }

    private static func isAlive(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    private static func retry<T>(for duration: Duration, _ attempt: () -> T?) -> T? {
        let deadline = ContinuousClock.now + duration
        while true {
            if let value = attempt() { return value }
            if ContinuousClock.now >= deadline { return nil }
            usleep(100_000)
        }
    }
}
