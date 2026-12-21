import AppKit
import SwiftUI
import VibeKitCore

/// `VibeKit --snapshot out.png [--dark] [--select] [--expand] [--select-port N] [--expand-port N] [--settings]
/// [--prompts] [--edit-prompt] [--scroll-end] [--query text] [--demo] [--stress] [--transparent]` renders the panel to a PNG, for design review and the README.
/// `--demo` shows sample servers instead of yours, and `--stress` shows ones with long names, tags and readouts. Glass cannot be captured offscreen, so the panel sits on the
/// window background color, or on nothing with `--transparent` for compositing.
@MainActor
enum Snapshot {
    static func render(to path: String) throws {
        // Pin standard contrast so README snapshots stay deterministic even on Macs with Increase Contrast enabled.
        Theme.setHighContrastOverride(false)
        defer { Theme.setHighContrastOverride(nil) }
        let args = ProcessInfo.processInfo.arguments
        let store = ServerStore(settings: Settings())
        let demo = args.contains("--demo") || args.contains("--stress")
        let prompts = PromptStore(persists: !demo)
        if demo {
            if args.contains("--stress") { DemoData.loadStress(into: store) } else { DemoData.load(into: store) }
            DemoData.load(into: prompts)
        } else {
            store.isPanelOpen = true
            pump(seconds: 5)
        }
        func port(after flag: String) -> UInt16? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? UInt16(args[$0 + 1]) : nil }
        }

        var initial = PanelRootView.InitialState()
        initial.selectFirst = args.contains("--select")
        initial.expandFirst = args.contains("--expand")
        if args.contains("--workspaces") { initial.route = .workspaces }
        if demo && args.contains("--context-demo") { store.promptServerID = "ds-vite" }
        if args.contains("--settings") { initial.route = .settings }
        if args.contains("--prompts") { initial.tab = .prompts }
        if args.contains("--edit-prompt") { initial.route = .prompt(prompts.prompts.first?.id) }
        if let index = args.firstIndex(of: "--query"), index + 1 < args.count { initial.query = args[index + 1] }
        initial.selectPort = port(after: "--select-port")
        initial.expandPort = port(after: "--expand-port")

        var height: CGFloat = 400
        let root = PanelRootView(store: store, prompts: prompts,
                                 onHeightChange: { height = min(max($0, 120), PanelMetrics.maxHeight) },
                                 onUsePrompt: { _ in }, close: {}, initial: initial)
        let background = args.contains("--transparent") ? Color.clear : Color(nsColor: .windowBackgroundColor)
        let hosting = NSHostingView(rootView: root.background(background))
        let window = SnapshotWindow(contentRect: NSRect(x: -4000, y: 0, width: PanelMetrics.width, height: height),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.appearance = NSAppearance(named: args.contains("--dark") ? .darkAqua : .aqua)
        window.contentView = hosting
        // Key, like the real panel, so controls draw the way they look when it is open.
        window.makeKeyAndOrderFront(nil)
        pump(seconds: 0.6)
        window.setContentSize(NSSize(width: PanelMetrics.width, height: height))
        pump(seconds: 0.6)

        if args.contains("--scroll-end") {
            func firstScroll(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                return view.subviews.lazy.compactMap(firstScroll).first
            }
            if let document = firstScroll(in: hosting)?.documentView {
                document.scroll(NSPoint(x: 0, y: document.isFlipped ? document.bounds.height : 0))
                pump(seconds: 0.2)
            }
        }

        let scale: CGFloat = 2
        let bounds = hosting.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * scale), pixelsHigh: Int(bounds.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw CLIError("Could not draw the panel.")
        }
        rep.size = bounds.size
        hosting.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CLIError("Could not encode the PNG.") }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            throw CLIError("Could not write \(path): \(error.localizedDescription)")
        }
        print("Wrote \(path) (\(Int(bounds.width))x\(Int(bounds.height)))")
    }

    private static func pump(seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
    }
}

/// The real panel becomes key without activating the app. Matching that makes switches and pickers draw the same.
private final class SnapshotWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}
