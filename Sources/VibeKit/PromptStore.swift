import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Observation
import VibeKitCore

/// Saved prompts, kept in a readable JSON file you can edit by hand or sync.
@MainActor @Observable
final class PromptStore {
    private(set) var prompts: [Prompt] = []
    /// The last deleted prompt, so the footer can offer Undo for a few seconds.
    private(set) var deleted: Prompt?
    /// Why changes are not reaching the file right now, shown in the panel. Nil when all is saved.
    private(set) var problem: String?

    private struct FileStamp: Equatable {
        let device: UInt64?
        let inode: UInt64?
        let modified: Date?
        let size: UInt64?
    }

    @ObservationIgnored private let file: URL
    @ObservationIgnored private var loadedStamp: FileStamp?
    @ObservationIgnored private var undoTask: Task<Void, Never>?
    @ObservationIgnored private let persists: Bool
    /// The file exists but could not be read. Saving now would replace it, so nothing is saved until it reads again.
    @ObservationIgnored private var unreadable = false
    /// The library before the first unsaved change. Keep it until a write succeeds so a reload
    /// can apply local changes without replacing unrelated fields from the repaired file.
    @ObservationIgnored private var pendingBase: [Prompt]?
    /// Clipboard contents captured right before copying a prompt for paste, so they can be restored after ⌘V.
    @ObservationIgnored private var pendingClipboardRestore: ClipboardSnapshot?
    /// Tracks the original user clipboard across overlapping quick pastes while Vibe Kit still owns the pasteboard.
    @ObservationIgnored private var activeClipboardRestore: ClipboardSnapshot?

    static let defaultFile = ServerStore.supportDirectory.appendingPathComponent("prompts.json")

    init(file: URL = PromptStore.defaultFile, persists: Bool = true) {
        self.file = file
        self.persists = persists
        if persists { reloadIfChanged() }
    }

    var pinnedCount: Int { prompts.count { $0.pinned } }

    func prompt(_ id: UUID) -> Prompt? { prompts.first { $0.id == id } }

    /// Picks up edits made to the file outside Vibe Kit. Cheap: one stat call when nothing changed.
    /// Every change calls it first, so a change never writes over an edit made elsewhere.
    func reloadIfChanged() {
        guard persists else { return }
        let stamp = currentStamp()
        if stamp == nil && loadedStamp == nil && !unreadable && prompts.isEmpty && pendingBase == nil { return }
        // A file that failed to read is tried again every time: fixing its permissions does not change its date.
        if !unreadable, let stamp, stamp == loadedStamp {
            if pendingBase != nil { save() }
            return
        }
        loadedStamp = stamp
        do {
            let loaded = try PromptLibrary.load(from: file)
            let merged = pendingBase.map { Self.merge(base: $0, local: prompts, loaded: loaded) } ?? loaded
            if prompts != merged { prompts = merged }
            unreadable = false
            problem = nil
            // A hand-written entry with no id gets a new one on every read. Save once, so the ids stay put.
            if merged != loaded || (stamp != nil && PromptLibrary.hasMissingIDs(at: file)) {
                pendingBase = loaded
                save()
            } else {
                pendingBase = nil
            }
        } catch {
            // Keep what was last read, and leave the file alone until it reads again.
            unreadable = true
            problem = "prompts.json has an error, so nothing is saved"
        }
    }

    /// Replay local changes by ID. An edited row omitted by the repair is recovered as a whole.
    /// Local edits win on the same field, except usage history is combined.
    private static func merge(base: [Prompt], local: [Prompt], loaded: [Prompt]) -> [Prompt] {
        let originals = Dictionary(base.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let localIDs = Set(local.map(\.id))
        let deletedIDs = Set(originals.keys).subtracting(localIDs)
        var result = loaded.filter { !deletedIDs.contains($0.id) }
        for prompt in local {
            let original = originals[prompt.id]
            guard original != prompt else { continue }
            guard let index = result.firstIndex(where: { $0.id == prompt.id }) else {
                result.append(prompt)
                continue
            }
            guard let original else {
                result[index] = prompt
                continue
            }
            func apply<Value: Equatable>(_ key: WritableKeyPath<Prompt, Value>) {
                if prompt[keyPath: key] != original[keyPath: key] {
                    result[index][keyPath: key] = prompt[keyPath: key]
                }
            }
            apply(\.title)
            apply(\.text)
            apply(\.pinned)
            // Replay pending increments on top of the recovered counter, not in place of it.
            if prompt.uses != original.uses {
                let (delta, deltaOverflow) = prompt.uses.subtractingReportingOverflow(original.uses)
                let (total, totalOverflow) = result[index].uses.addingReportingOverflow(delta)
                result[index].uses = deltaOverflow ? prompt.uses
                    : totalOverflow ? (delta > 0 ? Int.max : Int.min) : total
            }
            if let localUse = prompt.lastUsed, localUse != original.lastUsed {
                result[index].lastUsed = max(localUse, result[index].lastUsed ?? localUse)
            }
            apply(\.created)
        }
        return result
    }

    private func beginChange() {
        if persists && pendingBase == nil { pendingBase = prompts }
    }

    @discardableResult
    func add(text: String, title: String = "") -> Prompt {
        reloadIfChanged()
        let prompt = Prompt(title: title, text: text)
        beginChange()
        prompts.append(prompt)
        save()
        return prompt
    }

    /// Changes the stored prompt with this ID. Returns false when there is none, for example after it was
    /// deleted in the file.
    @discardableResult
    func edit(_ id: UUID, _ change: (inout Prompt) -> Void) -> Bool {
        reloadIfChanged()
        guard let index = prompts.firstIndex(where: { $0.id == id }) else { return false }
        var prompt = prompts[index]
        change(&prompt)
        guard prompts[index] != prompt else { return true }
        beginChange()
        prompts[index] = prompt
        save()
        return true
    }

    /// A prompt's title and text as an editor shows them.
    struct Fields: Equatable { var title: String; var text: String }

    /// Saves an editor's title and text. Only a field you changed since `before` is written, so an edit made in the
    /// file while the editor was open survives unless you changed that same field. False when the prompt is gone.
    @discardableResult
    func update(_ id: UUID, title: String, text: String, before: Fields) -> Bool {
        edit(id) { prompt in
            if title != before.title { prompt.title = title }
            if text != before.text { prompt.text = text }
        }
    }

    /// How long the delete Undo banner stays visible. Longer with VoiceOver so speech finishes before it expires.
    static func undoDeleteWindow(voiceOver: Bool) -> Duration { .seconds(voiceOver ? 10 : 5) }

    func delete(_ prompt: Prompt) {
        reloadIfChanged()
        // Undo brings back the prompt as stored, which may have changed in the file since the list showed it.
        guard let index = prompts.firstIndex(where: { $0.id == prompt.id }) else { return }
        beginChange()
        deleted = prompts.remove(at: index)
        save()
        undoTask?.cancel()
        let window = Self.undoDeleteWindow(voiceOver: NSWorkspace.shared.isVoiceOverEnabled)
        undoTask = Task {
            try? await Task.sleep(for: window)
            if !Task.isCancelled { deleted = nil }
        }
    }

    func undoDelete() {
        guard let deleted else { return }
        self.deleted = nil
        reloadIfChanged()
        // It may be back already, restored in the file.
        guard prompt(deleted.id) == nil else { return }
        beginChange()
        prompts.append(deleted)
        save()
    }

    func togglePin(_ prompt: Prompt) {
        edit(prompt.id) { $0.pinned.toggle() }
    }

    /// Puts raw text on the clipboard without changing prompt usage order.
    @discardableResult
    func copyToClipboard(_ text: String, pasteboard: NSPasteboard = .general) -> Int {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return pasteboard.changeCount
    }

    /// Puts the prompt on the clipboard without changing its order yet.
    func copyToClipboard(_ prompt: Prompt) {
        copyToClipboard(prompt.text)
    }

    /// Snapshots the clipboard (when `restore` is true) and writes `text` ready to paste into the front app.
    /// Overlapping quick pastes carry the user's original clipboard forward while Vibe Kit still owns it.
    func copyForPaste(_ text: String, restore: Bool, pasteboard: NSPasteboard = .general) {
        guard restore else {
            pendingClipboardRestore = nil
            activeClipboardRestore = nil
            _ = copyToClipboard(text, pasteboard: pasteboard)
            return
        }
        let savedItems: [NSPasteboardItem]
        if let existing = pendingClipboardRestore ?? activeClipboardRestore,
           pasteboard.changeCount == existing.expectedChangeCount {
            savedItems = existing.items
        } else {
            savedItems = ClipboardSnapshot.capture(from: pasteboard)
        }
        let changeCount = copyToClipboard(text, pasteboard: pasteboard)
        let snapshot = ClipboardSnapshot(items: savedItems, expectedChangeCount: changeCount)
        pendingClipboardRestore = snapshot
        activeClipboardRestore = snapshot
    }

    func takePendingClipboardRestore() -> ClipboardSnapshot? {
        defer { pendingClipboardRestore = nil }
        return pendingClipboardRestore
    }

    func clearPendingClipboardRestore() {
        pendingClipboardRestore = nil
        activeClipboardRestore = nil
    }

    @discardableResult
    func finishClipboardRestore(_ snapshot: ClipboardSnapshot, pasteboard: NSPasteboard = .general) -> Bool {
        let restored = snapshot.restore(to: pasteboard)
        if activeClipboardRestore?.expectedChangeCount == snapshot.expectedChangeCount {
            activeClipboardRestore = nil
        }
        return restored
    }

    /// Counts one use of `id` and saves.
    func recordUse(_ id: UUID) {
        edit(id) {
            if $0.uses < Int.max { $0.uses += 1 }
            $0.lastUsed = Date()
        }
    }

    /// Puts the prompt (or its expanded text) on the clipboard and counts the use.
    func copy(_ prompt: Prompt, expandedText: String? = nil) {
        copyToClipboard(expandedText ?? prompt.text)
        recordUse(prompt.id)
    }

    func revealFile() {
        if !FileManager.default.fileExists(atPath: file.path) { reloadIfChanged(); save() }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }

    private func save() {
        guard persists, !unreadable else { return }
        do {
            try PromptLibrary.save(prompts, to: file)
            loadedStamp = currentStamp()
            pendingBase = nil
            problem = nil
        } catch {
            problem = "Could not save prompts: \(error.localizedDescription)"
        }
    }

    /// Read fresh every time. `URL.resourceValues` caches on the URL, which hid edits made outside Vibe Kit
    /// and then let the next save write over them. Include file identity because an atomic
    /// replacement can preserve both the modification date and size.
    private func currentStamp() -> FileStamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: PromptLibrary.destination(of: file).path) else {
            return nil
        }
        return FileStamp(device: attributes[.systemNumber] as? UInt64,
                         inode: attributes[.systemFileNumber] as? UInt64,
                         modified: attributes[.modificationDate] as? Date,
                         size: attributes[.size] as? UInt64)
    }

    /// Sample prompts for `--snapshot --demo`. Nothing is saved.
    func showDemo(_ prompts: [Prompt]) { self.prompts = prompts }

    // MARK: Pasting

    /// Pasting into another app sends a ⌘V keystroke, which macOS allows only with Accessibility access.
    static var canPaste: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that leads to Privacy & Security › Accessibility.
    static func requestPasteAccess() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Sends ⌘V to the app in front. Call after the panel is gone, so the keystroke reaches that app.
    static func pasteIntoFrontApp() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let v = CGKeyCode(KeyLayout.keyCode(for: "v", fallback: kVK_ANSI_V))
        let down = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: v, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cgAnnotatedSessionEventTap)
        up?.post(tap: .cgAnnotatedSessionEventTap)
    }
}

/// All items on a pasteboard before a paste, restored afterward only if nothing else wrote to it meanwhile.
@MainActor
struct ClipboardSnapshot {
    let items: [NSPasteboardItem]
    let expectedChangeCount: Int

    static func capture(from pasteboard: NSPasteboard = .general) -> [NSPasteboardItem] {
        (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
    }

    @discardableResult
    func restore(to pasteboard: NSPasteboard = .general) -> Bool {
        guard pasteboard.changeCount == expectedChangeCount else { return false }
        pasteboard.clearContents()
        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
        return true
    }
}
