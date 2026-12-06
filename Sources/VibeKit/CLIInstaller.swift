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

    #if DEBUG
    static let currentIsDebugBuild = true
    #else
    static let currentIsDebugBuild = false
    #endif

    /// False when a release build runs straight from a disk image or Gatekeeper's translocated folder, because a
    /// symlink pointing there breaks as soon as the disk image is ejected or the app moves.
    static func canInstall(bundlePath: String = Bundle.main.bundlePath, isDebugBuild: Bool = currentIsDebugBuild) -> Bool {
        isDebugBuild || Settings.isInstalled(at: bundlePath)
    }

    /// Whether `directory` appears on `PATH` in `environment` (normalizing `~`, trailing slashes, and symlinks).
    static func isDirectoryInPath(_ directory: URL, environment: [String], home: String = NSHomeDirectory()) -> Bool {
        guard let pathEntry = environment.first(where: { $0.hasPrefix("PATH=") }) else { return false }
        let normalizedHome = URL(fileURLWithPath: home).standardizedFileURL.path
        let rawTarget = directory.standardizedFileURL.path
        let resolvedTarget = directory.standardizedFileURL.resolvingSymlinksInPath().path
        return pathEntry.dropFirst(5).split(separator: ":").contains { raw in
            let entry = String(raw).trimmingCharacters(in: .whitespaces)
            guard !entry.isEmpty else { return false }
            let expanded: String
            if entry == "~" {
                expanded = normalizedHome
            } else if entry.hasPrefix("~/") {
                expanded = normalizedHome + String(entry.dropFirst())
            } else {
                expanded = entry
            }
            guard expanded.hasPrefix("/") else { return false }
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            return url.path == rawTarget || url.resolvingSymlinksInPath().path == resolvedTarget
        }
    }

    /// One-line terminal command that adds `directory` to the user's login shell `PATH`.
    static func pathSetupCommand(for directory: URL,
                                 shell: String? = ProcessInfo.processInfo.environment["SHELL"],
                                 home: String = NSHomeDirectory()) -> String {
        let normalizedHome = URL(fileURLWithPath: home).standardizedFileURL.path
        let normalizedDir = directory.standardizedFileURL.path
        func escapeDoubleQuoted(_ value: String) -> String {
            value
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "$", with: "\\$")
                .replacingOccurrences(of: "`", with: "\\`")
        }
        let pathValue: String
        if normalizedDir == normalizedHome {
            pathValue = "$HOME"
        } else if normalizedDir.hasPrefix(normalizedHome + "/") {
            let suffix = String(normalizedDir.dropFirst(normalizedHome.count + 1))
            pathValue = "$HOME/\(escapeDoubleQuoted(suffix))"
        } else {
            pathValue = escapeDoubleQuoted(normalizedDir)
        }
        let name = shell.map { ($0 as NSString).lastPathComponent.lowercased() } ?? "zsh"
        if name == "fish" {
            let fishValue: String
            if normalizedDir == normalizedHome {
                fishValue = "$HOME"
            } else if normalizedDir.hasPrefix(normalizedHome + "/") {
                let suffix = String(normalizedDir.dropFirst(normalizedHome.count + 1))
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "$", with: "\\$")
                fishValue = "$HOME/\(suffix)"
            } else {
                fishValue = normalizedDir
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "$", with: "\\$")
            }
            return "fish_add_path \"\(fishValue)\""
        }
        let line = "export PATH=\"\(pathValue):$PATH\""
        let singleQuoted = line.replacingOccurrences(of: "'", with: "'\\''")
        let rcFile = name == "bash" ? "~/.bash_profile" : "~/.zshrc"
        return "echo '\(singleQuoted)' >> \(rcFile)"
    }

    private func removeLink() throws {
        guard unlink(link.path) == 0 || errno == ENOENT else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}
