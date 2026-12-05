import Darwin
import Foundation

/// Installs only a symlink. Existing files and links to a different executable belong to their owners.
struct CLIInstaller {
    enum Status: Equatable {
        /// `stale`: a link Vibe Kit made to a copy of the app that is gone, for example one that was moved to
        /// Applications or opened from the disk image. It runs nothing, so repairing it takes nothing from anyone.
        case installed(URL), notInstalled, conflict(URL), stale(URL)
    }

    let executable: URL
    let directory: URL
    private var link: URL { directory.appendingPathComponent("vibekit") }

    init(executable: URL, directory: URL) {
        self.executable = executable.standardizedFileURL.resolvingSymlinksInPath()
        self.directory = directory
    }

    init() {
        let local = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin")
        let system = URL(fileURLWithPath: "/usr/local/bin", isDirectory: true)
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
        // Honor an existing user link even if /usr/local/bin became writable later.
        let user = Self(executable: executable, directory: local)
        if user.status() != .notInstalled || !FileManager.default.isWritableFile(atPath: system.path) {
            self = user
        } else {
            self.init(executable: executable, directory: system)
        }
    }

    func status() -> Status {
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
            let absolute = URL(fileURLWithPath: target, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
            if absolute.resolvingSymlinksInPath().path == executable.path { return .installed(link) }
            return isGoneCopyOfThisApp(absolute) ? .stale(link) : .conflict(link)
        }
        return FileManager.default.fileExists(atPath: link.path) ? .conflict(link) : .notInstalled
    }

    /// True when `target` no longer exists and has the shape of this app's executable inside an app bundle
    /// (`….app/Contents/MacOS/VibeKit`). A dangling link to anything else, or a link to another copy that still
    /// exists, may be someone's on purpose and stays a conflict.
    private func isGoneCopyOfThisApp(_ target: URL) -> Bool {
        guard !FileManager.default.fileExists(atPath: target.path) else { return false }
        let macOS = target.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        return target.lastPathComponent == executable.lastPathComponent
            && macOS.lastPathComponent == "MacOS"
            && contents.lastPathComponent == "Contents"
            && contents.deletingLastPathComponent().pathExtension == "app"
    }

    /// Creates the link, or points a stale one at this copy.
    @discardableResult func install() throws -> Status {
        let existing = status()
        if existing == .stale(link) {
            try removeLink()
        } else if existing != .notInstalled {
            return existing
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: executable.path)
        } catch CocoaError.fileWriteFileExists { return status() }
        return .installed(link)
    }

    @discardableResult func uninstall() throws -> Status {
        let existing = status()
        guard existing == .installed(link) || existing == .stale(link) else { return existing }
        try removeLink()
        return .notInstalled
    }

    /// At launch: point a stale link at this copy, so `vibekit` works again after the app is moved. Only from where the
    /// app is installed, or it would point the link at another copy that goes away. Returns nil when nothing changed.
    @discardableResult func repairIfStale(bundlePath: String = Bundle.main.bundlePath) -> Status? {
        guard Settings.isInstalled(at: bundlePath), status() == .stale(link) else { return nil }
        return try? install()
    }

    private func removeLink() throws {
        guard unlink(link.path) == 0 || errno == ENOENT else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
