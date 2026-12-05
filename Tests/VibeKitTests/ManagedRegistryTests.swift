import Foundation
import XCTest
@testable import VibeKit
import VibeKitCore

/// `managed.json` is written only through `ManagedRegistry.update`, which reads the file first. A file that does not
/// decode must not block every later update, or the CLI can never restart, list or tail a server again.
final class ManagedRegistryTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vk-registry-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func record(pid: Int32, in dir: URL) -> ManagedProcess {
        ManagedProcess(pid: pid, started: Date(timeIntervalSince1970: 1_000), log: dir.appendingPathComponent("\(pid).log"))
    }

    func testUnparseableFileDoesNotBlockUpdates() throws {
        let dir = try temporaryDirectory()
        let file = dir.appendingPathComponent("managed.json")
        try Data("{\"40-1000\": {\"pid\": 40,".utf8).write(to: file)
        let registry = ManagedRegistry(directory: dir)

        XCTAssertEqual(try registry.load(), [:])
        let fresh = record(pid: 41, in: dir)
        let saved = try registry.update { $0["41-1000"] = fresh }
        XCTAssertEqual(saved, ["41-1000": fresh])
        // The file is valid again, so the next reader sees the new entry.
        XCTAssertEqual(try JSONDecoder().decode(ManagedRegistry.Entries.self, from: Data(contentsOf: file)), ["41-1000": fresh])
    }

    func testValidJSONOfTheWrongShapeIsTreatedAsEmpty() throws {
        let dir = try temporaryDirectory()
        try Data("[]".utf8).write(to: dir.appendingPathComponent("managed.json"))
        let registry = ManagedRegistry(directory: dir)
        XCTAssertEqual(try registry.load(), [:])
        XCTAssertNoThrow(try registry.update { $0["42-1000"] = self.record(pid: 42, in: dir) })
    }

    func testOneBadEntryKeepsTheOthers() throws {
        let dir = try temporaryDirectory()
        let file = dir.appendingPathComponent("managed.json")
        let good = record(pid: 40, in: dir)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(["40-1000": good])) as? [String: Any])
        object["99-1000"] = ["pid": "not a number"]
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        let registry = ManagedRegistry(directory: dir)

        XCTAssertEqual(try registry.load(), ["40-1000": good])
        let other = record(pid: 41, in: dir)
        XCTAssertEqual(try registry.update { $0["41-1000"] = other }, ["40-1000": good, "41-1000": other])
    }

    func testReadFailureStillThrows() throws {
        // A file that cannot be read is not the same as one that is broken: treating it as empty would let the next
        // update write over a registry that is fine.
        let dir = try temporaryDirectory()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("managed.json"), withIntermediateDirectories: true)
        let registry = ManagedRegistry(directory: dir)
        XCTAssertThrowsError(try registry.load())
        XCTAssertThrowsError(try registry.update { _ in })
    }

    func testCLIListRecoversFromAnUnparseableRegistry() async throws {
        let dir = try temporaryDirectory()
        try Data("not json".utf8).write(to: dir.appendingPathComponent("managed.json"))
        let service = ListCommand(support: dir, scan: { _, _ in [] })
        let result = try await service.run(.list(all: true, cpu: false), format: .json)
        XCTAssertEqual(result.text.trimmingCharacters(in: .whitespacesAndNewlines), "[]")
    }
}
