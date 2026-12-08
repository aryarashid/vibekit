import Carbon.HIToolbox
import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = Settings()
    private lazy var store = ServerStore(settings: settings)
    private let prompts = PromptStore()
    private lazy var panel = PanelController(store: store, prompts: prompts)
    private var statusItem: NSStatusItem!
    private let hotKey = HotKey()
    private let updater = Updater.shared
    private lazy var hotspotRescue = HotspotRescue(settings: settings)

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "VibeKit"
        if let button = statusItem.button {
            button.image = Glyph.statusImage(live: false)
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Vibe Kit"
            button.setAccessibilityLabel("Vibe Kit")
        }

        store.onCountChange = { [weak self] count in self?.updateStatusItem(count: count) }
        panel.onVisibilityChange = { [weak self] visible in
            self?.statusItem.button?.highlight(visible)
        }
        store.start()
        // Decide before `enableLaunchAtLoginOnFirstRun` marks the first installed launch.
        let openPanelOnLaunch = settings.consumeFirstRunPanelOpen()
        settings.enableLaunchAtLoginOnFirstRun()
        // A `vibekit` link made before the app was moved points at nothing. Point it here again.
        CLIInstaller().repairIfStale()
        settings.refreshLidStayAwakeLazily()
        applyHotKey()
        observeSettings()
        hotspotRescue.start()
        // `VibeKit --toggle` opens or closes the panel of the running copy, for scripts and launchers.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(toggleRequested), name: AppDelegate.toggleNotification, object: nil)
        // The shortcuts follow the letters V and P, so register them again when the keyboard layout changes.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(keyboardLayoutChanged),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil)
        // Services › Add to Vibe Kit, in the right-click menu of selected text in any app.
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        // Sparkle only runs in a signed, installed release; other builds stay quiet. See Updater.swift.
        updater.willShowUpdateUI = { [weak self] in self?.panel.close() }
        updater.start()
        // Open the panel on first launch (or from a disk image / Downloads) so a new user sees
        // Vibe Kit right away even if the menu bar icon hides behind a notch; otherwise prewarm silently.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if openPanelOnLaunch {
                if !self.panel.isVisible { self.panel.show(from: self.statusItem.button) }
            } else {
                self.panel.prewarm()
            }
        }
    }

    /// Launching Vibe Kit again from Spotlight or Finder opens the panel (helpful when the icon hides behind a notch).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        panel.show(from: statusItem.button)
        return false
    }

    /// The Services menu item. Saves the selected text as a prompt and opens it so you can name it.
    @objc func addPrompt(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = pasteboard.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error.pointee = "No text was selected." as NSString
            return
        }
        let prompt = prompts.add(text: text)
        settings.lastTab = .prompts
        panel.show(from: statusItem.button, tab: .prompts, route: .prompt(prompt.id))
    }

    static let toggleNotification = Notification.Name("dev.vibekit.toggle")

    @objc private func toggleRequested(_ notification: Notification) {
        let tab = (notification.userInfo?["tab"] as? String).flatMap(PanelTab.init(rawValue:))
        let query = notification.userInfo?["query"] as? String
        panel.toggle(from: statusItem.button, tab: tab, query: query)
    }

    private func observeSettings() {
        withObservationTracking {
            _ = settings.hotKeyEnabled
            _ = settings.promptsHotKeyEnabled
            _ = settings.showCountInMenuBar
            _ = settings.showOtherListeners
            _ = settings.hotspotRescue
            _ = settings.lidStayAwake
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applyHotKey()
                self.updateStatusItem(count: self.store.devServers.count)
                self.store.settingsChanged()
                self.hotspotRescue.update()
                self.observeSettings()
            }
        }
    }

    @objc private func keyboardLayoutChanged() { applyHotKey() }

    private func applyHotKey() {
        var taken: Set<String> = []
        if !hotKey.set(.panel, enabled: settings.hotKeyEnabled, action: { [weak self] in self?.togglePanel(tab: .servers) }) {
            taken.insert("⌃⌥⌘V")
        }
        if !hotKey.set(.prompts, enabled: settings.promptsHotKeyEnabled, action: { [weak self] in self?.togglePanel(tab: .prompts) }) {
            taken.insert("⌃⌥⌘P")
        }
        if settings.takenShortcuts != taken { settings.takenShortcuts = taken }
    }

    private func updateStatusItem(count: Int) {
        guard let button = statusItem.button else { return }
        button.image = Glyph.statusImage(live: count > 0)
        if settings.showCountInMenuBar && count > 0 {
            button.attributedTitle = NSAttributedString(string: "\(count)", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold),
                .baselineOffset: 0.5,
            ])
        } else {
            button.attributedTitle = NSAttributedString()
        }
        button.setAccessibilityLabel(count == 1 ? "Vibe Kit, 1 dev server running" : "Vibe Kit, \(count) dev servers running")
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true) {
            showMenu()
        } else {
            togglePanel()
        }
    }

    private func togglePanel(tab: PanelTab? = nil) {
        panel.toggle(from: statusItem.button, tab: tab)
    }

    private func showMenu() {
        panel.close()
        settings.refreshLaunchAtLogin()
        if LidSleep.isSupported { settings.refreshLidStayAwake() }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let open = NSMenuItem(title: "Open Vibe Kit", action: #selector(openPanel), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let update = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self
        update.isEnabled = updater.canCheckForUpdates
        if let note = updater.statusNote { update.toolTip = note }
        menu.addItem(update)
        menu.addItem(.separator())
        if LidSleep.isSupported {
            let lid = NSMenuItem(title: "Stay Awake on Lid Close (\(settings.lidSleepMinutes)m)",
                                 action: #selector(toggleLidStayAwake), keyEquivalent: "")
            lid.target = self
            lid.state = settings.lidStayAwake ? .on : .off
            let item = settings.lidMenuItem
            lid.isEnabled = item.enabled
            lid.toolTip = item.toolTip
            menu.addItem(lid)
        }
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        login.state = settings.launchAtLogin ? .on : .off
        login.isEnabled = !settings.isRunningFromTemporaryLocation || settings.launchAtLogin
        if settings.isRunningFromTemporaryLocation && !settings.launchAtLogin {
            login.toolTip = "Move Vibe Kit to Applications to launch at login."
        } else if settings.launchAtLoginRequiresApproval {
            login.toolTip = "Allow Vibe Kit in System Settings › \(Settings.loginItemsPane())."
        }
        menu.addItem(login)
        let logs = NSMenuItem(title: "Show Logs Folder", action: #selector(openLogs), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Vibe Kit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openPanel() { panel.show(from: statusItem.button) }
    @objc private func checkForUpdates() { updater.checkForUpdates() }
    @objc private func toggleLidStayAwake() { Task { await settings.setLidStayAwake(!settings.lidStayAwake) } }
    @objc private func toggleLaunchAtLogin() { settings.setLaunchAtLogin(!settings.launchAtLogin) }
    @objc private func openLogs() {
        try? FileManager.default.createDirectory(at: ServerStore.logsDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(ServerStore.logsDirectory)
    }
}
