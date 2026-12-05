import XCTest
@testable import VibeKit
import VibeKitCore

@MainActor
final class PromptStoreTests: XCTestCase {
    func testUsesOnBothDevicesSurviveLibraryRepair() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        var synced = Prompt(text: "Shared prompt", uses: 10)
        try PromptLibrary.save([synced], to: file)
        let store = PromptStore(file: file)

        try Data("[".utf8).write(to: file, options: .atomic)
        store.recordUse(synced.id)
        XCTAssertNotNil(store.problem)
        XCTAssertEqual(store.prompt(synced.id)?.uses, 11)

        // While the local file was unreadable, another device used the prompt twice.
        synced.uses = 12
        let localUse = try XCTUnwrap(store.prompt(synced.id)?.lastUsed)
        synced.lastUsed = Date(timeIntervalSince1970: ceil(localUse.timeIntervalSince1970) + 1)
        try PromptLibrary.save([synced], to: file)
        store.reloadIfChanged()

        let saved = try XCTUnwrap(PromptLibrary.load(from: file).first)
        XCTAssertEqual(saved.uses, 13)
        XCTAssertEqual(saved.lastUsed, synced.lastUsed)
        XCTAssertNil(store.problem)
    }

    func testAnEditMadeOutsideVibeKitIsSeenAndNotOverwritten() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        let store = PromptStore(file: file)
        let prompt = store.add(text: "Original")

        // Edit by hand, as a person in a text editor would.
        var edited = try PromptLibrary.load(from: file)
        edited[0].text = "Edited by hand"
        try PromptLibrary.save(edited, to: file)

        store.reloadIfChanged()
        XCTAssertEqual(store.prompt(prompt.id)?.text, "Edited by hand")
        store.togglePin(prompt)
        XCTAssertEqual(try PromptLibrary.load(from: file).first?.text, "Edited by hand")
    }

    func testAHandWrittenPromptKeepsItsIDAcrossReloads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"[{"title": "Review", "text": "Review this diff"}]"#.utf8).write(to: file)

        let store = PromptStore(file: file)
        let id = try XCTUnwrap(store.prompts.first?.id)
        XCTAssertFalse(PromptLibrary.hasMissingIDs(at: file))

        // Another edit by hand, then a reload: the same prompt is still the same row.
        var edited = try PromptLibrary.load(from: file)
        edited[0].text = "Review this diff carefully"
        try PromptLibrary.save(edited, to: file)
        store.reloadIfChanged()
        XCTAssertEqual(store.prompt(id)?.text, "Review this diff carefully")
        XCTAssertEqual(store.prompts.count, 1)
    }

    func testSameSecondExternalEditChangingLengthIsDetected() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        let store = PromptStore(file: file)
        let prompt = store.add(text: "Short")
        let mtime = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)

        var edited = try PromptLibrary.load(from: file)
        edited[0].text = "Much longer external edit"
        try PromptLibrary.save(edited, to: file)
        // Pin modification date back to the exact timestamp the store recorded.
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path)

        store.reloadIfChanged()
        XCTAssertEqual(store.prompt(prompt.id)?.text, "Much longer external edit")
    }

    func testSameSizeReplacementWithPreservedTimestampSurvivesLocalEdit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let prompt = Prompt(title: "Review", text: "Before")
        try PromptLibrary.save([prompt], to: file)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        let original = try FileManager.default.attributesOfItem(atPath: file.path)
        let store = PromptStore(file: file)

        var external = prompt
        external.text = "Synced"
        try PromptLibrary.save([external], to: file)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: file.path)
        let replacement = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual(original[.size] as? UInt64, replacement[.size] as? UInt64)
        XCTAssertEqual(original[.modificationDate] as? Date, replacement[.modificationDate] as? Date)
        XCTAssertNotEqual(original[.systemFileNumber] as? UInt64, replacement[.systemFileNumber] as? UInt64)

        store.togglePin(prompt)
        let saved = try XCTUnwrap(PromptLibrary.load(from: file).first)
        XCTAssertTrue(saved.pinned)
        XCTAssertEqual(saved.text, "Synced")
    }

    func testAPromptAddedWhileTheFileIsBrokenIsSavedOnceItIsFixed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        let store = PromptStore(file: file)
        let kept = store.add(text: "Already saved")

        // Half way through a hand edit, the file does not parse. A prompt added now cannot be written yet.
        try Data(#"[{"text": "Already saved"},"#.utf8).write(to: file)
        let added = store.add(text: "Added while broken")
        XCTAssertNotNil(store.problem)

        // The hand edit is finished. The prompt added meanwhile is kept and written.
        var fixed = [kept]
        fixed[0].text = "Fixed by hand"
        try PromptLibrary.save(fixed, to: file)
        store.reloadIfChanged()
        XCTAssertNil(store.problem)
        XCTAssertEqual(store.prompts.map(\.text), ["Fixed by hand", "Added while broken"])
        XCTAssertEqual(try PromptLibrary.load(from: file).map(\.id), [kept.id, added.id])
    }

    func testEditsToAnExistingPromptSurviveRepeatedMalformedReadsAndRepair() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        let store = PromptStore(file: file)
        let original = store.add(text: "Original", title: "Old title")
        let broken = Data("[{".utf8)
        try broken.write(to: file)

        XCTAssertTrue(store.update(original.id, title: "Old title", text: "First edit",
                                   before: .init(title: "Old title", text: "Original")))
        XCTAssertTrue(store.update(original.id, title: "Old title", text: "Final edit",
                                   before: .init(title: "Old title", text: "First edit")))
        XCTAssertEqual(store.prompt(original.id)?.text, "Final edit")
        XCTAssertNotNil(store.problem)
        XCTAssertEqual(try Data(contentsOf: file), broken)

        var repaired = original
        repaired.title = "Title changed on disk"
        repaired.pinned = true
        let external = Prompt(text: "Added on disk")
        try PromptLibrary.save([repaired, external], to: file)
        store.reloadIfChanged()

        repaired.text = "Final edit"
        XCTAssertNil(store.problem)
        XCTAssertEqual(PromptStore(file: file).prompts.map(\.id), [original.id, external.id])
        let saved = try XCTUnwrap(PromptLibrary.load(from: file).first)
        XCTAssertEqual(saved.title, repaired.title)
        XCTAssertEqual(saved.text, repaired.text)
        XCTAssertTrue(saved.pinned)
    }

    func testAnEditedPromptOmittedFromRepairIsRecoveredWithoutReturningUntouchedRows() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        let store = PromptStore(file: file)
        let original = store.add(text: "Original")
        store.add(text: "Untouched")
        try Data("[{".utf8).write(to: file)
        store.edit(original.id) { $0.text = "Recover me" }

        try Data(#"[{"text":"Repaired without original IDs"}]"#.utf8).write(to: file)
        store.reloadIfChanged()
        let saved = try PromptLibrary.load(from: file)
        XCTAssertEqual(saved.map(\.text), ["Repaired without original IDs", "Recover me"])
        XCTAssertEqual(saved.last?.id, original.id)
        XCTAssertFalse(PromptLibrary.hasMissingIDs(at: file))
    }

    func testAnEditorSavesOnlyTheFieldsYouChanged() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vk-store-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("prompts.json")
        let store = PromptStore(file: file)
        let prompt = store.add(text: "Original", title: "Name")

        // Edited by hand while the editor is open with the old text.
        var edited = try PromptLibrary.load(from: file)
        edited[0].text = "Edited by hand"
        try PromptLibrary.save(edited, to: file)

        // Done without typing anything keeps the hand edit.
        XCTAssertTrue(store.update(prompt.id, title: "Name", text: "Original", before: .init(title: "Name", text: "Original")))
        XCTAssertEqual(try PromptLibrary.load(from: file).first?.text, "Edited by hand")
        // Renaming it keeps the hand edit too.
        XCTAssertTrue(store.update(prompt.id, title: "Renamed", text: "Original", before: .init(title: "Name", text: "Original")))
        let saved = try XCTUnwrap(PromptLibrary.load(from: file).first)
        XCTAssertEqual(saved.title, "Renamed")
        XCTAssertEqual(saved.text, "Edited by hand")
    }

    func testClipboardSnapshotRestoresOnlyWhenUnchanged() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("original clipboard", forType: .string)

        let store = PromptStore(persists: false)
        store.copyForPaste("expanded prompt", restore: true, pasteboard: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "expanded prompt")

        let snapshot = store.takePendingClipboardRestore()
        XCTAssertNotNil(snapshot)
        XCTAssertTrue(snapshot?.restore(to: pasteboard) == true)
        XCTAssertEqual(pasteboard.string(forType: .string), "original clipboard")

        // If the user copies something else before restore runs, do not clobber it.
        store.copyForPaste("another prompt", restore: true, pasteboard: pasteboard)
        let second = store.takePendingClipboardRestore()
        pasteboard.clearContents()
        pasteboard.setString("user copied meanwhile", forType: .string)
        XCTAssertTrue(second?.restore(to: pasteboard) == false)
        XCTAssertEqual(pasteboard.string(forType: .string), "user copied meanwhile")
    }

    func testOverlappingQuickPastesPreserveOriginalClipboard() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("user original", forType: .string)

        let store = PromptStore(persists: false)
        // First paste writes prompt 1 and starts waiting to restore.
        store.copyForPaste("prompt one", restore: true, pasteboard: pasteboard)
        let first = try XCTUnwrap(store.takePendingClipboardRestore())
        XCTAssertEqual(pasteboard.string(forType: .string), "prompt one")

        // Second paste happens before first restore runs: must carry "user original", not "prompt one".
        store.copyForPaste("prompt two", restore: true, pasteboard: pasteboard)
        let second = try XCTUnwrap(store.takePendingClipboardRestore())
        XCTAssertEqual(pasteboard.string(forType: .string), "prompt two")

        // First timer fires and skips because prompt two owns the pasteboard.
        XCTAssertFalse(store.finishClipboardRestore(first, pasteboard: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "prompt two")

        // Second timer fires and restores the user's original clipboard.
        XCTAssertTrue(store.finishClipboardRestore(second, pasteboard: pasteboard))
        XCTAssertEqual(pasteboard.string(forType: .string), "user original")
    }
}
