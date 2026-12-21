import SwiftUI
import VibeKitCore

/// Switches the panel between servers and prompts. Tab switches from the keyboard, and ⌃Tab always does.
struct TabSwitch: View {
    @Binding var tab: PanelTab
    var fullKeyboardAccess = false
    @Environment(\.colorSchemeContrast) private var contrast

    /// With macOS Keyboard Navigation on, Tab must move focus to the next control, as everywhere else in macOS.
    /// Taking it in the search field left keyboard users unable to reach any button in the panel.
    static func tabKeySwitchesPages(fullKeyboardAccess: Bool) -> Bool { !fullKeyboardAccess }

    /// The key named in tooltips for switching pages: whichever one does it right now.
    static func switchKeyName(fullKeyboardAccess: Bool) -> String { fullKeyboardAccess ? "⌃Tab" : "Tab" }

    var body: some View {
        let highContrast = contrast == .increased
        HStack(spacing: 1) {
            segment(.servers, symbol: "server.rack", help: "Servers")
            segment(.prompts, symbol: "text.bubble", help: "Prompts")
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.045)))
        .overlay(Capsule().strokeBorder(Color.primary.opacity(highContrast ? 0.45 : 0.10), lineWidth: highContrast ? 0.75 : 0.5).allowsHitTesting(false))
    }

    private func segment(_ value: PanelTab, symbol: String, help: String) -> some View {
        let selected = tab == value
        let ink: Color = selected && value == .prompts ? Theme.violetChip : .primary
        return Button { tab = value } label: {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .frame(width: 27, height: 21)
        }
        .buttonStyle(PanelButtonStyle(ink: selected ? ink : Theme.readout, hoverInk: ink,
                                     tint: ink, restingFill: selected ? 0.12 : 0))
        .help("\(help)  (\(Self.switchKeyName(fullKeyboardAccess: fullKeyboardAccess)) switches)")
        .accessibilityLabel(help)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - List

struct PromptListPage: View {
    let store: ServerStore
    let prompts: PromptStore
    @Binding var tab: PanelTab
    @Binding var route: Route
    let onHeightChange: (CGFloat) -> Void
    let onUse: (Prompt) -> Void
    let close: () -> Void
    var initialQuery = ""
    var selectFirst = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var selection: UUID?
    @State private var used: UUID?
    @State private var keyboardMoved = false
    @State private var clipboardText: String?
    @State private var pendingUse: Task<Void, Never>?
    @State private var unrecordedUse: UUID?
    /// See `ServerListPage.hoverLock`.
    @State private var hoverLock: NSPoint?
    @FocusState private var searchFocused: Bool

    private static let headerHeight: CGFloat = 46
    private static let footerHeight: CGFloat = 38

    var body: some View {
        let list = PromptLibrary.search(prompts.prompts, query: query)
        VStack(spacing: 0) {
            header(list)
            Divider().opacity(0.6)
            ScrollViewReader { proxy in
                MeasuredScroll(onHeight: { onHeightChange($0 + Self.headerHeight + Self.footerHeight + 1) }) {
                    content(list)
                }
                .onChange(of: selection) { _, id in
                    guard let id, keyboardMoved else { return }
                    keyboardMoved = false
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { proxy.scrollTo(id, anchor: nil) }
                }
            }
            footer
        }
        .onAppear {
            DispatchQueue.main.async { searchFocused = true }
            query = initialQuery
            prompts.reloadIfChanged()
            if selectFirst { selection = PromptLibrary.search(prompts.prompts, query: initialQuery).first?.id }
            clipboardText = NSPasteboard.general.string(forType: .string).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        .onDisappear {
            pendingUse?.cancel()
            pendingUse = nil
            if let id = unrecordedUse {
                unrecordedUse = nil
                prompts.recordUse(id)
            }
        }
        .background(shortcuts)
    }

    static func deleteAnnouncement(for prompt: Prompt) -> String {
        "Deleted \(prompt.displayTitle). Press Command Z to undo."
    }

    static func restoreAnnouncement(for prompt: Prompt) -> String {
        "Restored \(prompt.displayTitle)"
    }

    static func pinAnnouncement(for prompt: Prompt, pinned: Bool) -> String {
        "\(pinned ? "Pinned" : "Unpinned") \(prompt.displayTitle)"
    }

    // MARK: Header

    private func header(_ list: [Prompt]) -> some View {
        HStack(spacing: 9) {
            BrandMark(state: store.overallLight, help: store.overallLightHelp)
            PanelSearchField(title: "Search prompts", text: $query, focused: $searchFocused)
                .onKeyPress(.downArrow) { move(1, in: list); return .handled }
                .onKeyPress(.upArrow) { move(-1, in: list); return .handled }
                .onKeyPress(.return) { use(active(in: list)); return .handled }
                .onKeyPress(.tab) {
                    guard TabSwitch.tabKeySwitchesPages(fullKeyboardAccess: store.fullKeyboardAccess()) else { return .ignored }
                    tab = .servers
                    return .handled
                }
                .onChange(of: query) { _, _ in
                    selection = nil
                    hoverLock = NSEvent.mouseLocation
                }
            if !query.isEmpty {
                IconButton(symbol: "xmark.circle.fill", help: "Clear search", size: 22) { query = "" }
            }
            TabSwitch(tab: $tab, fullKeyboardAccess: store.fullKeyboardAccess())
            IconButton(symbol: "gearshape", help: "Settings") { route = .settings }
        }
        .padding(.leading, 15)
        .padding(.trailing, 8)
        .frame(height: Self.headerHeight)
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ list: [Prompt]) -> some View {
        VStack(spacing: 0) {
            if !store.isDemo && store.settings.showsInstallLocationNotice {
                InstallLocationBanner(settings: store.settings, onClose: close)
            }
            if !store.devServers.isEmpty || store.promptServerID != nil {
                HStack {
                    Text("Context").foregroundStyle(.secondary)
                    Spacer()
                    Menu {
                        Button("Automatic") { store.promptServerID = nil }
                        ForEach(store.devServers) { server in
                            Button(server.contextLabel) { store.promptServerID = server.id }
                        }
                    } label: {
                        Text((store.promptServerID == nil ? "Auto · " : "") + (store.contextServer?.contextLabel ?? "Server stopped"))
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Choose prompt server")
                }
                .font(Theme.metaFont).padding(.horizontal, 14).padding(.vertical, 7)
                Divider()
            }
            if prompts.prompts.isEmpty {
                emptyState
            } else if list.isEmpty {
                VStack(spacing: 6) {
                    Text("No prompts match \"\(query)\"").font(.system(size: 13, weight: .semibold))
                    Text("Search looks in titles and text.").font(Theme.metaFont).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
            } else {
                let now = Date()
                // Scale the usage bar against unpinned prompts, since pinned prompts show a pin instead.
                let maxScore = list.lazy.filter { !$0.pinned }.map { $0.score(now: now) }.max() ?? 0
                let active = active(in: list)?.id
                let pinned = list.filter(\.pinned)
                let rest = list.filter { !$0.pinned }
                if !pinned.isEmpty && query.isEmpty {
                    SectionHeader(title: "Pinned", count: pinned.count)
                    rows(pinned, maxScore: maxScore, now: now, offset: 0, active: active)
                    if !rest.isEmpty {
                        SectionHeader(title: "Most Used", count: rest.count)
                        rows(rest, maxScore: maxScore, now: now, offset: pinned.count, active: active)
                    }
                } else {
                    SectionHeader(title: query.isEmpty ? "Most Used" : "Results", count: list.count)
                    rows(list, maxScore: maxScore, now: now, offset: 0, active: active)
                }
            }
        }
        .padding(.bottom, 6)
    }

    private func rows(_ items: [Prompt], maxScore: Double, now: Date, offset: Int, active: UUID?) -> some View {
        let willPaste = store.settings.pasteOnUse && PromptStore.canPaste
        return ForEach(Array(items.enumerated()), id: \.element.id) { index, prompt in
            PromptRow(prompt: prompt, number: offset + index + 1, heat: maxScore > 0 ? prompt.score(now: now) / maxScore : 0,
                      isSelected: active == prompt.id, wasUsed: used == prompt.id, willPaste: willPaste,
                      onHover: { hover(prompt.id) },
                      onUse: { use(prompt) },
                      onCopy: { copyOnly(prompt) },
                      onEdit: { route = .prompt(prompt.id) },
                      onPin: { togglePin(prompt) },
                      onDelete: { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { prompts.delete(prompt) } })
                .id(prompt.id)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "text.bubble")
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(Theme.violet)
                .padding(.bottom, 2)
                .accessibilityHidden(true)
            Text("Save prompts for coding agents")
                .font(.system(size: 13, weight: .semibold))
            Text("Pick a prompt to copy it, or paste it straight into the app you are in. To save text from any app, select it, right-click and choose Services › Add to Vibe Kit.")
                .font(Theme.metaFont)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 290)
            HStack(spacing: 6) {
                PillButton(title: "New Prompt", symbol: "plus") { route = .prompt(nil) }
                if clipboardText != nil {
                    PillButton(title: "From Clipboard", symbol: "doc.on.clipboard") { addFromClipboard() }
                }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
        .padding(.bottom, 18)
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.6)
            HStack(spacing: 8) {
                if let deleted = prompts.deleted {
                    Text("Deleted \"\(deleted.displayTitle)\"")
                        .font(Theme.metaFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Button {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { prompts.undoDelete() }
                        AccessibilityNotification.Announcement(Self.restoreAnnouncement(for: deleted)).post()
                    } label: {
                        Text("Undo")
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 7)
                            .frame(minHeight: 22)
                    }
                        .buttonStyle(PanelButtonStyle(ink: Theme.violetChip, hoverInk: Theme.violetChip, tint: Theme.violetChip))
                        .keyboardShortcut("z", modifiers: .command)
                        .accessibilityLabel("Undo deleting \(deleted.displayTitle)")
                } else if let problem = prompts.problem {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.warning)
                        .font(.system(size: 11.5))
                        .accessibilityHidden(true)
                    Text(problem).font(Theme.metaFont).lineLimit(1).truncationMode(.tail).help(problem)
                    Spacer(minLength: 6)
                    Button { prompts.revealFile() } label: {
                        Text("Show")
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 7)
                            .frame(minHeight: 22)
                    }
                        .buttonStyle(PanelButtonStyle(ink: Theme.violetChip, hoverInk: Theme.violetChip, tint: Theme.violetChip))
                        .help("Show prompts.json in Finder")
                        .accessibilityLabel("Show prompts.json in Finder")
                } else {
                    let items = FooterItem.prompts(toast: store.toast != nil, promptCount: prompts.prompts.count,
                                                   clipboard: clipboardText != nil,
                                                   hotspot: store.settings.hotspotJoinedAt != nil,
                                                   lidSleep: store.settings.lidStayAwake || store.settings.lidHelperPaused)
                    ForEach(items, id: \.self) { item in
                        switch item {
                        case .toast:
                            if let toast = store.toast { ToastLabel(toast: toast).transition(.opacity) }
                            Spacer(minLength: 6)
                        case .summary:
                            summary
                            Spacer(minLength: 6)
                        case .hotspot:
                            HotspotIndicator(settings: store.settings) { route = .settings }
                        case .lidSleep:
                            LidSleepIndicator(settings: store.settings) { route = .settings }
                        case .newFromClipboard:
                            IconButton(symbol: "doc.on.clipboard", help: "New prompt from the clipboard", size: 24) { addFromClipboard() }
                        case .newPrompt:
                            PillButton(title: "New", symbol: "plus") { route = .prompt(nil) }
                        case .stopAll:
                            EmptyView()
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .frame(height: Self.footerHeight - 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: store.toast)
        }
    }

    private var summary: some View {
        let count = prompts.prompts.count
        let pinned = prompts.pinnedCount
        return HStack(spacing: 6) {
            Text(count == 1 ? "1 prompt" : "\(count) prompts").foregroundStyle(.secondary)
            if pinned > 0 {
                Text("·").foregroundStyle(Theme.readout).accessibilityHidden(true)
                Text("\(pinned) pinned").foregroundStyle(Theme.readout)
            }
            if store.settings.pasteOnUse {
                Text("·").foregroundStyle(Theme.readout).accessibilityHidden(true)
                Text(PromptStore.canPaste ? "↩ pastes" : "↩ copies")
                    .foregroundStyle(Theme.readout)
                    .help(PromptStore.canPaste ? "Picking a prompt pastes it into the app in front" : "Allow Vibe Kit in Accessibility settings to paste")
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .monospacedDigit()
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }

    // MARK: Actions

    private func expandedText(for prompt: Prompt) -> String? {
        if store.promptServerID != nil, store.contextServer == nil,
           PromptVariables.tokens(in: prompt.text).contains(where: { ["url", "port", "branch", "project"].contains($0) }) {
            store.show(Toast(message: "Choose a running server for this prompt.", isError: true))
            return nil
        }
        let context = store.promptContext(clipboard: NSPasteboard.general.string(forType: .string))
        return PromptVariables.expand(prompt.text, context: context)
    }

    /// Copies, or pastes when that is on. The copy happens at once; the row flashes in place before the panel goes,
    /// so it does not jump mid-flash, and closing the panel meanwhile still records the use.
    private func use(_ prompt: Prompt?) {
        guard let prompt else { return }
        guard let expanded = expandedText(for: prompt) else { return }
        if store.settings.pasteOnUse && PromptStore.canPaste {
            prompts.copyForPaste(expanded, restore: store.settings.restoreClipboardAfterPaste)
            prompts.recordUse(prompt.id)
            onUse(prompt)
            return
        }
        prompts.clearPendingClipboardRestore()
        prompts.copyToClipboard(expanded)
        if let previous = unrecordedUse, previous != prompt.id {
            prompts.recordUse(previous)
        }
        unrecordedUse = prompt.id
        used = prompt.id
        pendingUse?.cancel()
        pendingUse = Task {
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
            if unrecordedUse == prompt.id {
                unrecordedUse = nil
                prompts.recordUse(prompt.id)
            }
            onUse(prompt)
        }
    }

    private func copyOnly(_ prompt: Prompt) {
        guard let text = expandedText(for: prompt) else { return }
        prompts.copy(prompt, expandedText: text)
        store.show(Toast(message: "Copied \"\(prompt.displayTitle)\""))
    }

    private func togglePin(_ prompt: Prompt) {
        let pinned = !prompt.pinned
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { prompts.togglePin(prompt) }
        AccessibilityNotification.Announcement(Self.pinAnnouncement(for: prompt, pinned: pinned)).post()
    }

    private func addFromClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let prompt = prompts.add(text: text)
        route = .prompt(prompt.id)
    }

    private func move(_ delta: Int, in list: [Prompt]) {
        guard !list.isEmpty else { return }
        keyboardMoved = true
        hoverLock = NSEvent.mouseLocation
        let index: Int
        if let current = active(in: list)?.id, let at = list.firstIndex(where: { $0.id == current }) {
            index = (at + delta + list.count) % list.count
        } else {
            index = delta > 0 ? 0 : list.count - 1
        }
        selection = list[index].id
        // Focus stays in the search field, so VoiceOver would otherwise say nothing as the highlight moves.
        AccessibilityNotification.Announcement(
            ListSelection.announcement(list[index].displayTitle, position: index + 1, count: list.count)
        ).post()
    }

    /// The prompt keys act on: the one you picked, or while you type, the top match.
    private func active(in list: [Prompt]) -> Prompt? {
        if let selection, let picked = list.first(where: { $0.id == selection }) { return picked }
        // While you type, the top match. Otherwise a lone prompt, so ↩ uses it without a click.
        return query.trimmingCharacters(in: .whitespaces).isEmpty && list.count > 1 ? nil : list.first
    }

    private func hover(_ id: UUID) {
        if let hoverLock, hoverLock == NSEvent.mouseLocation { return }
        hoverLock = nil
        selection = id
    }

    private var visiblePrompts: [Prompt] { PromptLibrary.search(prompts.prompts, query: query) }

    private var shortcuts: some View {
        // Only their keys reach these buttons. Each is unfocusable, or Keyboard Navigation's Tab stops on all of them.
        ZStack {
            // Page-wide rather than on the search field, so Esc still clears or closes after focus moves elsewhere.
            Button("") {
                if !query.isEmpty { query = "" } else { close() }
            }.keyboardShortcut(.cancelAction).focusable(false)
            Button("") { route = .prompt(nil) }.keyboardShortcut("n", modifiers: .command).focusable(false)
            Button("") { if let selected = active(in: visiblePrompts) { route = .prompt(selected.id) } }.keyboardShortcut("e", modifiers: .command).focusable(false)
            Button("") { if let selected = active(in: visiblePrompts) { togglePin(selected) } }.keyboardShortcut("p", modifiers: .command).focusable(false)
            Button("") { if let selected = active(in: visiblePrompts) { copyOnly(selected) } }.keyboardShortcut("c", modifiers: [.command, .shift]).focusable(false)
            // While you type, ⌘⌫ deletes to the start of the line, as in any text field. It deletes only a prompt
            // you picked, never the fallback, so pressing it once more after the search clears deletes nothing.
            Button("") { if query.isEmpty, let picked = visiblePrompts.first(where: { $0.id == selection }) { prompts.delete(picked) } }
                .keyboardShortcut(.delete, modifiers: .command).focusable(false)
                .disabled(!query.isEmpty)
            Button("") { route = .settings }.keyboardShortcut(",", modifiers: .command).focusable(false)
            // Works whether or not Tab moves focus, so Keyboard Navigation users can still switch pages.
            Button("") { tab = .servers }.keyboardShortcut(.tab, modifiers: .control).focusable(false)
            ForEach(1..<10) { number in
                Button("") {
                    let list = visiblePrompts
                    if number <= list.count { selection = list[number - 1].id; use(list[number - 1]) }
                }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command).focusable(false)
            }
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}

// MARK: - Row

struct PromptRow: View {
    let prompt: Prompt
    let number: Int
    /// This prompt's use score as a share of the most used one, for the meter.
    let heat: Double
    let isSelected: Bool
    let wasUsed: Bool
    var willPaste = false
    let onHover: () -> Void
    let onUse: () -> Void
    let onCopy: () -> Void
    let onEdit: () -> Void
    let onPin: () -> Void
    let onDelete: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func accessibilityHint(willPaste: Bool) -> String {
        willPaste ? "Pastes into the front app" : "Copies to the clipboard"
    }

    var body: some View {
        HStack(spacing: 8) {
            gauge.accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                // A one-line prompt has nothing to preview, so its title may take both lines.
                let preview = prompt.preview
                Text(prompt.displayTitle)
                    .font(Theme.titleFont)
                    .lineLimit(preview.isEmpty ? 2 : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                if !preview.isEmpty {
                    Text(preview)
                        .font(Theme.metaFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer(minLength: 4)
            trailing
        }
        .padding(.leading, 12)
        .padding(.trailing, 10)
        .frame(height: 46)
        .contentShape(Rectangle())
        .onTapGesture(perform: onUse)
        .background(
            RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
                .fill(wasUsed ? Theme.violetChip.opacity(Theme.Chip.fill(Theme.Chip.promptCopiedRowFill, highContrast: contrast == .increased))
                              : Color.primary.opacity(isSelected ? Theme.selectedRowShade : 0))
        )
        .overlay {
            if contrast == .increased && (isSelected || wasUsed) {
                RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous)
                    .strokeBorder(wasUsed ? Theme.violetChip.opacity(0.65) : Color.primary.opacity(0.45), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: wasUsed)
        .padding(.horizontal, 6)
        .onHover { if $0 { onHover() } }
        .help(usageHelp)
        .contextMenu {
            Button("Copy", action: onCopy)
            Button("Edit", action: onEdit)
            Button(prompt.pinned ? "Unpin" : "Pin", action: onPin)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(prompt.displayTitle)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityValue(prompt.pinned ? "Pinned, \(usageHelp)" : usageHelp)
        .accessibilityHint(Self.accessibilityHint(willPaste: willPaste))
        .accessibilityAction(named: "Use", onUse)
        .accessibilityAction(named: "Copy", onCopy)
        .accessibilityAction(named: prompt.pinned ? "Unpin" : "Pin", onPin)
        .accessibilityAction(named: "Edit", onEdit)
        // Delete was only in the right-click menu. Undo stays in the footer and on ⌘Z.
        .accessibilityAction(named: "Delete", onDelete)
    }

    static func gaugeTrackOpacity(highContrast: Bool) -> Double {
        highContrast ? 0.24 : 0.08
    }

    static func gaugeFillOpacity(heat: Double, highContrast: Bool) -> Double {
        let clamped = min(max(heat, 0), 1)
        return highContrast ? 0.65 + 0.35 * clamped : 0.35 + 0.65 * clamped
    }

    /// A pin for pinned prompts. Otherwise a small level meter: how much you use this prompt next to your favorite.
    @ViewBuilder
    private var gauge: some View {
        if prompt.pinned {
            Image(systemName: "pin.fill")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Theme.violet)
                .rotationEffect(.degrees(25))
                .frame(width: 12, height: 26)
        } else {
            let highContrast = contrast == .increased
            ZStack(alignment: .bottom) {
                Capsule().fill(Color.primary.opacity(Self.gaugeTrackOpacity(highContrast: highContrast)))
                Capsule().fill(Theme.violet.opacity(Self.gaugeFillOpacity(heat: heat, highContrast: highContrast)))
                    .frame(height: heat > 0 ? max(4, 26 * heat) : 0)
            }
            .frame(width: 3, height: 26)
            .frame(width: 12)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        if wasUsed {
            let highContrast = contrast == .increased
            Label("Copied", systemImage: "checkmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.violetChip)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Capsule().fill(Theme.violetChip.opacity(Theme.Chip.fill(Theme.Chip.promptCopiedBadgeFill, highContrast: highContrast))))
                .overlay {
                    if highContrast {
                        Capsule().strokeBorder(Theme.violetChip.opacity(0.55), lineWidth: 0.75).allowsHitTesting(false)
                    }
                }
                .transition(.opacity)
        } else if isSelected {
            HStack(spacing: 2) {
                IconButton(symbol: "doc.on.doc", help: "Copy without closing", action: onCopy)
                IconButton(symbol: prompt.pinned ? "pin.slash" : "pin", help: prompt.pinned ? "Unpin" : "Pin to the top", action: onPin)
                IconButton(symbol: "pencil", help: "Edit", action: onEdit)
            }
            .transition(.opacity)
        } else {
            VStack(alignment: .trailing, spacing: 2) {
                if number <= 9 {
                    Text("⌘\(number)").font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(Theme.readout)
                }
                Text(usage)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Theme.readout)
            }
            .monospacedDigit()
            .lineLimit(1)
            .fixedSize()
        }
    }

    private var usage: String {
        guard prompt.uses > 0, let last = prompt.lastUsed else { return "new" }
        return "\(prompt.uses)× · \(Format.short(since: last))"
    }

    private var usageHelp: String {
        let tokens = Format.tokens(prompt.text)
        guard prompt.uses > 0, let last = prompt.lastUsed else { return "Never used. \(tokens)." }
        return "Used \(prompt.uses == 1 ? "once" : "\(prompt.uses) times"), last \(Format.ago(last)). \(tokens)."
    }
}

// MARK: - Editor

struct PromptEditor: View {
    let prompts: PromptStore
    let id: UUID?
    let back: () -> Void
    let onHeightChange: (CGFloat) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @State private var title = ""
    @State private var text = ""
    @State private var savedID: UUID?
    /// The title and text as last loaded or saved, so only what you changed is written.
    @State private var saved = PromptStore.Fields(title: "", text: "")
    @State private var pendingSave: Task<Void, Never>?
    @FocusState private var focus: Field?

    private enum Field { case title, text }

    /// What VoiceOver calls the prompt's body, so it is not an unnamed text area next to the title field.
    static let textLabel = "Prompt text"
    static let textPlaceholder = "Write or paste the prompt…"

    var body: some View {
        let highContrast = contrast == .increased
        VStack(spacing: 0) {
            PageHeader(title: id == nil ? "New Prompt" : "Edit Prompt",
                       subtitle: prompts.problem == nil ? "Saved as you type" : "Not saved", back: done) {
                PillButton(title: "Done", symbol: "checkmark") { done() }
                    .keyboardShortcut(.return, modifiers: .command)
            }
            Divider().opacity(0.6)
            VStack(alignment: .leading, spacing: 10) {
                // Draw the placeholder ourselves so AppKit does not dim it below WCAG AA in a non-activating panel.
                TextField("Title (optional)", text: $title, prompt: Text(""))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14, weight: .semibold))
                    .overlay(alignment: .leading) {
                        if title.isEmpty {
                            Text("Title (optional)")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.readout)
                                .lineLimit(1)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .focused($focus, equals: .title)
                    .onSubmit { focus = .text }
                    .padding(.vertical, 3)
                    .overlay(alignment: .bottom) {
                        if focus == .title {
                            Rectangle().fill(Theme.violet).frame(height: highContrast ? 1.5 : 1)
                        } else if highContrast {
                            Rectangle().fill(Color.primary.opacity(0.35)).frame(height: 0.75)
                        }
                    }
                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(Self.textPlaceholder)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.readout)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                            // The editor's own label and hint say this. VoiceOver read it as a separate line of text.
                            .accessibilityHidden(true)
                    }
                    // The editor gets focus first, and VoiceOver announced it only as "text entry area".
                    TextEditor(text: $text)
                        .font(.system(size: 12.5))
                        .scrollContentBackground(.hidden)
                        .focused($focus, equals: .text)
                        .accessibilityLabel(Self.textLabel)
                        .accessibilityHint(Self.textPlaceholder)
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.045)))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(
                    focus == .text ? Theme.violet.opacity(highContrast ? 1 : 0.78)
                                   : Color.primary.opacity(highContrast ? 0.45 : 0.16),
                    lineWidth: focus == .text ? (highContrast ? 1.5 : 1.25) : 0.75
                ))
                let usedTokens = PromptVariables.tokens(in: text)
                if !usedTokens.isEmpty {
                    let names = usedTokens.map { "{{\($0)}}" }.joined(separator: ", ")
                    HStack(spacing: 4) {
                        Image(systemName: "curlybraces")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Theme.violet)
                            .accessibilityHidden(true)
                        Text("Fills \(names) when used")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    Text("Supports {{clipboard}}, {{url}}, {{port}}, {{branch}}, {{project}}")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.readout)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(14)
            Divider().opacity(0.6)
            HStack(spacing: 8) {
                if let problem = prompts.problem {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.warning)
                        .font(.system(size: 11))
                        .accessibilityHidden(true)
                    Text(problem).font(Theme.metaFont).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail).help(problem)
                } else {
                    Text("\(text.count.formatted()) characters · \(Format.tokens(text))")
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Theme.readout)
                }
                Spacer()
                if let current = savedID.flatMap(prompts.prompt) {
                    Button(role: .destructive) {
                        pendingSave?.cancel()
                        pendingSave = nil
                        prompts.delete(current)
                        savedID = nil
                        text = ""
                        back()
                    } label: {
                        Text("Delete").font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8).frame(height: 24)
                    }
                    .buttonStyle(PanelButtonStyle(ink: Theme.dangerChip, hoverInk: Theme.dangerChip, tint: Theme.dangerChip))
                    .accessibilityLabel("Delete prompt")
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 37)
        }
        .onAppear {
            savedID = id
            var naming = false
            if let id, let prompt = prompts.prompt(id) {
                title = prompt.title
                text = prompt.text
                saved = .init(title: prompt.title, text: prompt.text)
                // Just saved from Services or the clipboard: it needs a name more than an edit.
                naming = prompt.title.isEmpty && Date().timeIntervalSince(prompt.created) < 10
            }
            onHeightChange(440)
            // Like the search fields: focus asked for before the panel is key can be ignored.
            DispatchQueue.main.async { focus = naming ? .title : .text }
        }
        .onDisappear {
            flush()
            removeIfEmptied()
        }
        .onChange(of: title) { _, _ in scheduleSave() }
        .onChange(of: text) { _, _ in scheduleSave() }
    }

    /// Saves shortly after you stop typing, not on every key, so a large library or a synced file stays quick.
    private func scheduleSave() {
        pendingSave?.cancel()
        pendingSave = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            pendingSave = nil
            commit()
        }
    }

    private func flush() {
        guard pendingSave != nil else { return }
        pendingSave?.cancel()
        pendingSave = nil
        commit()
    }

    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Saves as you type. A new prompt is created on its first character, and never saved while empty.
    private func commit() {
        let current = PromptStore.Fields(title: title, text: text)
        // Nothing typed since the last save: leave the file alone, so an edit made there is not written over.
        guard !isEmpty, savedID == nil || current != saved else { return }
        defer { saved = current }
        if let savedID, prompts.update(savedID, title: title, text: text, before: saved) { return }
        // New, or deleted from the file while open: save it as a prompt of its own.
        savedID = prompts.add(text: text, title: title).id
    }

    /// A prompt emptied and left is deleted, with Undo in the list, rather than keeping its old text.
    private func removeIfEmptied() {
        guard isEmpty, let id = savedID, let prompt = prompts.prompt(id) else { return }
        savedID = nil
        prompts.delete(prompt)
    }

    private func done() {
        pendingSave?.cancel()
        pendingSave = nil
        commit()
        removeIfEmptied()
        back()
    }
}
