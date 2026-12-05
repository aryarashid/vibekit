import Darwin
import Foundation
import VibeKitCore

/// GUI and headless launches share one registry. Lock a separate inode because atomic JSON writes rename the file.
struct ManagedRegistry {
    let directory: URL
    typealias Entries = [String: ManagedProcess]

    /// A file that cannot be read throws, so `update` never writes over a registry that is fine. A file that reads but
    /// does not decode is recovered: entries that decode are kept and the rest are dropped. Nothing else rewrites
    /// this file, so throwing there would block every later restart, list and log lookup for good.
    func load() throws -> Entries {
        let data: Data
        do {
            data = try Data(contentsOf: directory.appendingPathComponent("managed.json"))
        } catch CocoaError.fileReadNoSuchFile { return [:] }
        do {
            return try JSONDecoder().decode([String: Lossy].self, from: data).compactMapValues(\.process)
        } catch is DecodingError {
            NSLog("Vibe Kit: managed.json could not be read as a registry, so it starts empty")
            return [:]
        }
    }

    /// Whether an entry still points at something: a headless run's log, kept for a day so `vibekit logs` can read a
    /// crash, or a process that is still running.
    static func isCurrent(_ process: ManagedProcess, now: Date = Date()) -> Bool {
        (process.owner != nil && process.started > now.addingTimeInterval(-86_400)
            && FileManager.default.fileExists(atPath: process.log.path))
            || (LibProc.startDate(process.pid).map { abs($0.timeIntervalSince(process.started)) < 1 } ?? false)
    }

    private struct Lossy: Decodable {
        let process: ManagedProcess?
        init(from decoder: Decoder) throws { process = try? ManagedProcess(from: decoder) }
    }

    @discardableResult
    func update(_ change: (inout Entries) -> Void) throws -> Entries {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = open(directory.appendingPathComponent("managed.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 {
            if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        var entries = try load()
        change(&entries)
        try JSONEncoder().encode(entries).write(to: directory.appendingPathComponent("managed.json"), options: .atomic)
        return entries
    }
}
