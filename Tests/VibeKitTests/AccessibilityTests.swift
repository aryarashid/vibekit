import AppKit
import XCTest
@testable import VibeKit
import VibeKitCore

/// What VoiceOver hears in the panel: toasts, rows that only showed some facts visually, and Stop All's second press.
@MainActor
final class AccessibilityTests: XCTestCase {
    private func store() -> (ServerStore, String) {
        _ = NSApplication.shared
        let name = "VibeKitTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let store = ServerStore(settings: Settings(defaults: defaults), persistenceDirectory: directory)
        DemoData.load(into: store)
        return (store, name)
    }

    private func recent(_ reason: StopReason?, stoppedAt: Date) -> RecentServer {
        RecentServer(title: "storefront", frameworkName: "Next.js", frameworkColor: nil, port: 3000, branch: nil,
                     launch: LaunchSpec(executable: "next", arguments: ["next", "dev"], directory: "/tmp/storefront",
                                        viaShell: false, environment: nil),
                     stoppedAt: stoppedAt, reason: reason)
    }

    func testEveryToastIsAnnouncedToVoiceOver() {
        let (store, name) = store()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        var heard: [String] = []
        store.announceToast = { heard.append($0.announcement) }
        // A server exiting while the panel is closed shows a toast but must not speak over other apps.
        store.show(Toast(message: "storefront exited before it opened a port.", isError: true))
        XCTAssertEqual(heard, [])
        store.isPanelOpen = true
        store.show(Toast(message: "Copied URL"))
        store.show(Toast(message: "Could not stop storefront", isError: true))
        XCTAssertEqual(heard, ["Copied URL", "Error: Could not stop storefront"])
        XCTAssertEqual(store.toast?.message, "Could not stop storefront")
    }

    func testServerRowLabelSkipsARepeatedFrameworkName() throws {
        let (store, name) = store()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let named = try XCTUnwrap(store.servers.first { $0.title != $0.framework.name })
        XCTAssertEqual(ServerRow.accessibilityLabel(for: named),
                       "\(named.title), \(named.framework.name), port \(named.primaryPort)")
        let plain = try XCTUnwrap(store.servers.first { $0.title == $0.framework.name })
        XCTAssertEqual(ServerRow.accessibilityLabel(for: plain), "\(plain.title), port \(plain.primaryPort)")
    }

    func testRecentRowReadsFrameworkAndWhenOrExitCode() {
        let now = Date()
        let stopped = recent(.stopped, stoppedAt: now.addingTimeInterval(-14 * 60))
        XCTAssertEqual(RecentRow.accessibilityValue(stopped, now: now), "Next.js, stopped 14m ago")
        let crashed = recent(.crashed(code: 137), stoppedAt: now.addingTimeInterval(-3 * 3600))
        XCTAssertEqual(RecentRow.accessibilityValue(crashed, now: now), "Next.js, exit code 137, 3h ago")
        let old = recent(nil, stoppedAt: now)
        XCTAssertEqual(RecentRow.accessibilityValue(old, now: now), "Next.js, just now")
    }

    /// The arrow keys move a highlight while focus stays in the search field, so the move is announced with the
    /// row's own label and where it sits in the list.
    func testArrowKeySelectionIsAnnouncedWithTheRowLabelAndPosition() throws {
        let (store, name) = store()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let server = try XCTUnwrap(store.servers.first)
        XCTAssertEqual(ListSelection.announcement(ServerRow.accessibilityLabel(for: server), position: 2, count: 5),
                       "\(ServerRow.accessibilityLabel(for: server)), 2 of 5")
        let now = Date()
        XCTAssertEqual(RecentRow.accessibilityLabel(for: recent(.stopped, stoppedAt: now)), "Stopped: storefront, port 3000")
        XCTAssertEqual(RecentRow.accessibilityLabel(for: recent(.crashed(code: 1), stoppedAt: now)), "Crashed: storefront, port 3000")
        XCTAssertEqual(RecentRow.accessibilityLabel(for: recent(nil, stoppedAt: now)), "Stopped: storefront, port 3000")
        XCTAssertEqual(ListSelection.announcement("Review this diff", position: 1, count: 1), "Review this diff, 1 of 1")
    }

    /// The prompt editor opens with focus in its body, so VoiceOver must name it apart from the title field.
    /// This guards the strings; the view wires them to the editor's label and hint.
    func testPromptEditorBodyHasItsOwnName() {
        XCTAssertEqual(PromptEditor.textLabel, "Prompt text")
        XCTAssertNotEqual(PromptEditor.textLabel, "Title (optional)")
        XCTAssertEqual(PromptEditor.textPlaceholder, "Write or paste the prompt…")
    }

    /// A section header is one heading that says its count, not "RECENTLY STOPPED" and then a bare "3".
    /// The Other header, which is a button, reads the same way. The Clear button beside Recently Stopped says what it clears.
    func testSectionHeadersReadTheirTitleWithTheCount() {
        XCTAssertEqual(SectionHeader.accessibilityLabel(title: "Recently Stopped", count: 3), "Recently Stopped, 3")
        XCTAssertEqual(SectionHeader.accessibilityLabel(title: "Other", count: 1), "Other, 1")
        XCTAssertEqual(ServerListPage.clearRecentsLabel, "Clear recently stopped servers")
    }

    func testStopAllWaitsLongerForASecondPressUnderVoiceOver() {
        XCTAssertEqual(ServerListPage.stopAllConfirmWindow(voiceOver: false), .seconds(3))
        XCTAssertGreaterThanOrEqual(ServerListPage.stopAllConfirmWindow(voiceOver: true), .seconds(8))
        XCTAssertEqual(ServerListPage.stopAllConfirmPrompt(count: 1), "Press again to stop 1 dev server")
        XCTAssertEqual(ServerListPage.stopAllConfirmPrompt(count: 4), "Press again to stop all 4 dev servers")
    }

    /// Gray readout text (counts, branch, commands, line icons) also sits on selected and open rows, not only the bare glass.
    func testReadoutTextReadsOnSelectedAndOpenRows() {
        for dark in [false, true] {
            let drawn = Theme.hex(.readout, dark: dark)
            for shade in [0, Theme.selectedRowShade, Theme.openRowShade] {
                let ratio = Contrast.onPanel(drawn, dark: dark, backdrop: Contrast.Backdrop(shade: shade, fill: 0))
                XCTAssertGreaterThanOrEqual(ratio, Contrast.minimum, "\(String(drawn, radix: 16)) dark: \(dark) shade: \(shade)")
            }
        }
    }

    /// Prompt rows act as buttons and tell VoiceOver whether activating them copies or pastes.
    /// This guards the hint copy; `scripts/test-public-metadata.sh` checks that `PromptRow` wires the trait and hint.
    func testPromptRowHintMatchesPasteSetting() {
        XCTAssertEqual(PromptRow.accessibilityHint(willPaste: false), "Copies to the clipboard")
        XCTAssertEqual(PromptRow.accessibilityHint(willPaste: true), "Pastes into the front app")
    }

    /// The header mark exposes overall dev-server health in words for VoiceOver, including on the Prompts tab.
    func testBrandMarkCarriesOverallHealthDescription() {
        let (store, name) = store()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let mark = BrandMark(state: store.overallLight, help: store.overallLightHelp)
        XCTAssertEqual(mark.help, store.overallLightHelp)
        XCTAssertFalse(store.overallLightHelp.isEmpty)
    }
}
