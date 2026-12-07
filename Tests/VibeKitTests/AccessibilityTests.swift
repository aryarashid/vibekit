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

    /// Server rows expose an accessibility hint describing their primary action and never duplicate it in custom actions.
    func testServerRowHintsAndDeduplicatedActions() throws {
        let (store, name) = store()
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let web = try XCTUnwrap(store.servers.first { $0.opensInBrowser })
        XCTAssertEqual(ServerRow.primaryActionTitle(for: web, isExpanded: false), "Open in browser")
        XCTAssertEqual(ServerRow.accessibilityHint(for: web, isExpanded: false), "Opens in the browser")
        XCTAssertTrue(ServerRow.secondaryActionNames(for: web, isExpanded: false, hasLog: true).contains("Show details"))
        XCTAssertTrue(ServerRow.secondaryActionNames(for: web, isExpanded: false, hasLog: true).contains("Copy URL"))

        let db = try XCTUnwrap(store.servers.first { $0.framework.urlScheme != nil && !$0.opensInBrowser })
        XCTAssertEqual(ServerRow.primaryActionTitle(for: db, isExpanded: false), "Copy connection URL")
        XCTAssertEqual(ServerRow.accessibilityHint(for: db, isExpanded: false), "Copies the connection URL")
        XCTAssertFalse(ServerRow.secondaryActionNames(for: db, isExpanded: false, hasLog: false).contains("Copy connection URL"))
        XCTAssertTrue(ServerRow.secondaryActionNames(for: db, isExpanded: false, hasLog: false).contains("Show details"))

        let other = Server(id: "other-9000", pid: 900, rootPid: 900, listenerPids: [900], startDate: Date(),
                           ports: [PortBinding(port: 9000, address: "127.0.0.1", isIPv6: false)],
                           framework: Framework("other", "Other", nil, .other, http: false), project: nil,
                           processName: "daemon", executable: "/usr/bin/daemon",
                           command: "daemon", directory: nil, launch: nil)
        XCTAssertEqual(ServerRow.primaryActionTitle(for: other, isExpanded: false), "Show details")
        XCTAssertEqual(ServerRow.accessibilityHint(for: other, isExpanded: false), "Shows server details")
        XCTAssertFalse(ServerRow.secondaryActionNames(for: other, isExpanded: false, hasLog: false).contains("Show details"))
        XCTAssertEqual(ServerRow.primaryActionTitle(for: other, isExpanded: true), "Hide details")
        XCTAssertEqual(ServerRow.accessibilityHint(for: other, isExpanded: true), "Hides server details")
        XCTAssertFalse(ServerRow.secondaryActionNames(for: other, isExpanded: true, hasLog: false).contains("Hide details"))
    }

    /// Keyboard expand/collapse and collapsible Other Listeners hints give VoiceOver clear state feedback.
    func testDetailToggleAndOtherSectionAccessibilityCopy() {
        XCTAssertEqual(ServerListPage.detailsAnnouncement(expanded: true, title: "storefront"), "Expanded details for storefront")
        XCTAssertEqual(ServerListPage.detailsAnnouncement(expanded: false, title: "storefront"), "Collapsed details for storefront")
        XCTAssertEqual(ServerListPage.detailsAnnouncement(expanded: false, title: nil), "Collapsed details")
        XCTAssertEqual(ServerListPage.otherSectionHint(collapsed: true, searching: false), "Shows apps and system services that listen on a port")
        XCTAssertEqual(ServerListPage.otherSectionHint(collapsed: false, searching: false), "Hides them")
        XCTAssertEqual(ServerListPage.otherSectionHint(collapsed: false, searching: true), "Shown while searching")
    }

    /// Deleting a prompt extends its Undo window under VoiceOver and announces delete/restore actions.
    func testPromptUndoWindowAndAnnouncementsUnderVoiceOver() {
        XCTAssertEqual(PromptStore.undoDeleteWindow(voiceOver: false), .seconds(5))
        XCTAssertGreaterThanOrEqual(PromptStore.undoDeleteWindow(voiceOver: true), .seconds(8))
        let prompt = Prompt(title: "Review diff", text: "Review this diff carefully")
        XCTAssertEqual(PromptListPage.deleteAnnouncement(for: prompt), "Deleted Review diff. Press Command Z to undo.")
        XCTAssertEqual(PromptListPage.restoreAnnouncement(for: prompt), "Restored Review diff")
    }

    /// Footer lid-sleep indicator surfaces paused state and helper updates to VoiceOver, matching its visual tooltip.
    func testLidSleepIndicatorAccessibilityLabelIncludesOutdatedState() {
        XCTAssertEqual(LidSleepIndicator.accessibilityLabel(paused: true, minutes: 30, outdated: false), "Lid sleep helper paused")
        XCTAssertEqual(LidSleepIndicator.accessibilityLabel(paused: true, minutes: 30, outdated: true), "Lid sleep helper paused")
        XCTAssertEqual(LidSleepIndicator.accessibilityLabel(paused: false, minutes: 45, outdated: false),
                       "Staying awake for 45 minutes after lid close")
        XCTAssertEqual(LidSleepIndicator.accessibilityLabel(paused: false, minutes: 45, outdated: true),
                       "Staying awake for 45 minutes after lid close, helper update available")
    }

    /// Under macOS Increase Contrast, switches gain stronger off-track contrast and thicker borders so state stays clear.
    func testPanelSwitchStrengthensBoundariesUnderIncreaseContrast() {
        XCTAssertGreaterThan(PanelSwitch.trackOpacity(isOn: false, isEnabled: true, highContrast: true),
                             PanelSwitch.trackOpacity(isOn: false, isEnabled: true, highContrast: false))
        XCTAssertGreaterThan(PanelSwitch.borderOpacity(isOn: false, isEnabled: true, highContrast: true), 0.5)
        XCTAssertGreaterThan(PanelSwitch.borderOpacity(isOn: true, isEnabled: true, highContrast: true),
                             PanelSwitch.borderOpacity(isOn: true, isEnabled: true, highContrast: false))
        XCTAssertGreaterThan(PanelSwitch.borderWidth(highContrast: true), PanelSwitch.borderWidth(highContrast: false))
    }

    /// Pinning or unpinning a prompt moves it across sections, so VoiceOver announces the new state.
    func testPromptPinAndUnpinAnnounceToVoiceOver() {
        let prompt = Prompt(title: "Review diff", text: "Review this diff carefully")
        XCTAssertEqual(PromptListPage.pinAnnouncement(for: prompt, pinned: true), "Pinned Review diff")
        XCTAssertEqual(PromptListPage.pinAnnouncement(for: prompt, pinned: false), "Unpinned Review diff")
    }

    /// HTTP status chips separate their status label from the re-check hint for VoiceOver clarity.
    func testStatusChipAccessibilityCopy() {
        XCTAssertEqual(StatusChip.accessibilityLabel(status: 200), "HTTP 200")
        XCTAssertEqual(StatusChip.accessibilityLabel(status: 500), "HTTP 500")
        XCTAssertEqual(StatusChip.recheckHint, "Re-checks HTTP status")
    }

    /// Under macOS Increase Contrast, search fields gain a crisp outline and the prompt usage meter boosts track and fill contrast.
    func testPanelSearchFieldAndPromptGaugeAdaptToIncreaseContrast() {
        XCTAssertEqual(PanelSearchField.borderOpacity(highContrast: false), 0)
        XCTAssertEqual(PanelSearchField.borderWidth(highContrast: false), 0)
        XCTAssertGreaterThanOrEqual(PanelSearchField.borderOpacity(highContrast: true), 0.4)
        XCTAssertGreaterThan(PanelSearchField.borderWidth(highContrast: true), 0)

        XCTAssertGreaterThan(PromptRow.gaugeTrackOpacity(highContrast: true),
                             PromptRow.gaugeTrackOpacity(highContrast: false))
        XCTAssertGreaterThan(PromptRow.gaugeFillOpacity(heat: 0, highContrast: true),
                             PromptRow.gaugeFillOpacity(heat: 0, highContrast: false))
        XCTAssertEqual(PromptRow.gaugeFillOpacity(heat: 1, highContrast: true), 1, accuracy: 0.001)
    }

    /// VoiceOver status strings speak plain English for linked worktrees and shared ports instead of "wt:" shorthand or middots.
    func testServerRowWorktreeAndSharedPortAccessibilityCopyAvoidsShorthandAndMiddots() {
        let project = Project(name: "design-system", root: "/tmp/design-system", subpath: nil,
                              branch: "feat/tokens", worktree: "design-system-tokens")
        XCTAssertEqual(ServerRow.worktreeAccessibilityText(for: project, sameProjectCount: 1), "worktree")
        XCTAssertEqual(ServerRow.worktreeAccessibilityText(for: project, sameProjectCount: 2), "worktree tokens")
        XCTAssertNil(ServerRow.worktreeAccessibilityText(for: nil, sameProjectCount: 2))

        XCTAssertEqual(ServerRow.sharedPortAccessibilityText(for: "shared · IPv4"), "shared port, IPv4")
        XCTAssertEqual(ServerRow.sharedPortAccessibilityText(for: "shared · IPv6"), "shared port, IPv6")
        XCTAssertEqual(ServerRow.sharedPortAccessibilityText(for: "shared port"), "shared port")
    }

    /// Expanded detail rows carry semantic field labels for VoiceOver without duplicating selectable text.
    func testServerDetailAccessibilityLabelsIncludeFieldPrefix() {
        XCTAssertEqual(ServerDetail.detailAccessibilityLabel(prefix: "Network URL"), "Network URL")
        XCTAssertEqual(ServerDetail.detailAccessibilityLabel(prefix: "Command"), "Command")
        XCTAssertNil(ServerDetail.detailAccessibilityLabel(prefix: nil))
        XCTAssertNil(ServerDetail.detailAccessibilityLabel(prefix: "   "))
    }

    /// Temporary-location banner copy distinguishes disk images from translocated folders, and the empty-state
    /// shortcut hint speaks the shortcut in plain English for VoiceOver.
    func testOnboardingBannerAndEmptyStateAccessibilityCopy() {
        XCTAssertEqual(InstallLocationBanner.detail(for: "/Volumes/Vibe Kit/Vibe Kit.app"),
                       "Running from the disk image disables updates, launch at login, and the CLI.")
        XCTAssertEqual(InstallLocationBanner.detail(for: "/private/var/folders/x/T/AppTranslocation/1/d/Vibe Kit.app"),
                       "Running from a temporary folder disables updates, launch at login, and the CLI.")
        XCTAssertEqual(ServerListPage.emptyStateShortcutAccessibilityLabel,
                       "Press Control Option Command V anytime to open")
    }

    /// With macOS Keyboard Navigation on, Tab moves focus like everywhere else in macOS, and tooltips name ⌃Tab instead.
    func testTabKeyLeavesFocusMovementToKeyboardNavigation() {
        XCTAssertTrue(TabSwitch.tabKeySwitchesPages(fullKeyboardAccess: false))
        XCTAssertFalse(TabSwitch.tabKeySwitchesPages(fullKeyboardAccess: true))
        XCTAssertEqual(TabSwitch.switchKeyName(fullKeyboardAccess: false), "Tab")
        XCTAssertEqual(TabSwitch.switchKeyName(fullKeyboardAccess: true), "⌃Tab")
    }

    /// A toast takes the summary's place only. Stop All, New and the footer indicators stay where they were.
    func testFooterToastReplacesOnlyTheSummary() {
        XCTAssertEqual(FooterItem.servers(toast: false, devCount: 3, hotspot: true, lidSleep: true),
                       [.summary, .hotspot, .lidSleep, .stopAll])
        XCTAssertEqual(FooterItem.servers(toast: true, devCount: 3, hotspot: true, lidSleep: true),
                       [.toast, .hotspot, .lidSleep, .stopAll])
        XCTAssertEqual(FooterItem.servers(toast: true, devCount: 0, hotspot: false, lidSleep: false), [.toast])
        XCTAssertEqual(FooterItem.prompts(toast: false, promptCount: 4, clipboard: true, hotspot: false, lidSleep: true),
                       [.summary, .lidSleep, .newFromClipboard, .newPrompt])
        XCTAssertEqual(FooterItem.prompts(toast: true, promptCount: 4, clipboard: true, hotspot: false, lidSleep: true),
                       [.toast, .lidSleep, .newFromClipboard, .newPrompt])
        XCTAssertEqual(FooterItem.prompts(toast: true, promptCount: 0, clipboard: true, hotspot: false, lidSleep: false), [.toast])
    }

    /// Clear on Recently Stopped asks for a second press, and says what it will clear.
    func testClearRecentsAsksForASecondPress() {
        XCTAssertEqual(ServerListPage.clearRecentsConfirmPrompt(count: 1), "Press again to clear 1 recently stopped server")
        XCTAssertEqual(ServerListPage.clearRecentsConfirmPrompt(count: 5), "Press again to clear all 5 recently stopped servers")
        XCTAssertEqual(ServerListPage.clearedRecentsAnnouncement, "Cleared recently stopped servers")
    }
}
