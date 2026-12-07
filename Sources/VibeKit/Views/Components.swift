import CoreImage.CIFilterBuiltins
import SwiftUI

/// A live CPU trace. Scaled to at least 10% so an idle server reads as a calm, flat line.
/// In dark mode the line glows, brighter the busier the server is right now.
struct Sparkline: View {
    let values: [Double]
    let tint: Color
    var capacity = 36

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let samples = Array(values.suffix(capacity))
        let current = samples.last ?? 0
        let glow = colorScheme == .dark && current >= 2 ? min(3.5, 1 + current / 20) : 0
        Canvas { context, size in
            let inset: CGFloat = 2
            let width = max(1, size.width - inset * 2)
            let height = max(1, size.height - inset * 2)
            let peak = max(samples.max() ?? 0, 10)
            let step = width / CGFloat(max(capacity - 1, 1))
            let offset = inset + CGFloat(capacity - samples.count) * step
            func point(_ index: Int, _ value: Double) -> CGPoint {
                CGPoint(x: offset + CGFloat(index) * step,
                        y: size.height - inset - CGFloat(min(value / peak, 1)) * height)
            }

            // A faint track across the full width, so a young trace still reads as a meter.
            var track = Path()
            track.move(to: CGPoint(x: inset, y: size.height - inset))
            track.addLine(to: CGPoint(x: samples.count > 1 ? offset : size.width - inset, y: size.height - inset))
            context.stroke(track, with: .color(tint.opacity(0.3)), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1.5, 2.5]))
            guard samples.count > 1 else { return }

            var line = Path()
            for (index, value) in samples.enumerated() {
                let p = point(index, value)
                if index == 0 { line.move(to: p) } else { line.addLine(to: p) }
            }
            var fill = line
            fill.addLine(to: CGPoint(x: point(samples.count - 1, 0).x, y: size.height))
            fill.addLine(to: CGPoint(x: offset, y: size.height))
            fill.closeSubpath()
            context.fill(fill, with: .linearGradient(Gradient(colors: [tint.opacity(0.28), tint.opacity(0)]),
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            if glow > 0 { context.addFilter(.shadow(color: tint.opacity(0.9), radius: glow)) }
            context.stroke(line, with: .color(tint), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))

            let last = point(samples.count - 1, samples[samples.count - 1])
            context.fill(Path(ellipseIn: CGRect(x: last.x - 2, y: last.y - 2, width: 4, height: 4)), with: .color(tint))
        }
        .accessibilityHidden(true)
    }
}

/// AppKit dims the built-in placeholder again when the menu bar app is inactive.
struct PanelSearchField: View {
    let title: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    @Environment(\.colorSchemeContrast) private var contrast

    static func borderOpacity(highContrast: Bool) -> Double {
        highContrast ? 0.45 : 0
    }

    static func borderWidth(highContrast: Bool) -> CGFloat {
        highContrast ? 0.75 : 0
    }

    var body: some View {
        let highContrast = contrast == .increased
        TextField(title, text: $text, prompt: Text(""))
            .textFieldStyle(.plain)
            .focused(focused)
            .overlay(alignment: .leading) {
                if text.isEmpty {
                    Text(title)
                        .foregroundStyle(Theme.readout)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .font(.system(size: 13.5))
            .padding(.horizontal, highContrast ? 6 : 0)
            .padding(.vertical, highContrast ? 3 : 0)
            .contentShape(Rectangle())
            .onTapGesture { focused.wrappedValue = true }
            .overlay {
                if highContrast {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(Self.borderOpacity(highContrast: true)),
                                      lineWidth: Self.borderWidth(highContrast: true))
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Shared pointer and press feedback for the panel's custom controls.
struct PanelButtonStyle: ButtonStyle {
    var ink: Color = Theme.readout
    var hoverInk: Color = .primary
    var tint: Color = .primary
    var restingFill = 0.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let active = enabled && (hovering || configuration.isPressed)
        let highContrast = contrast == .increased
        let baseFill = configuration.isPressed ? Theme.Chip.buttonPressedFill : active ? Theme.Chip.buttonHoverFill : restingFill
        let fillOpacity = Theme.Chip.fill(baseFill, highContrast: highContrast)
        configuration.label
            .foregroundStyle(active ? hoverInk : ink)
            .background(Capsule().fill(tint.opacity(fillOpacity)))
            .overlay {
                if highContrast && baseFill > 0 {
                    Capsule().strokeBorder(tint.opacity(0.45), lineWidth: 0.75).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: hovering)
            .onHover { hovering = $0 }
    }
}

/// A small square button that only shows a background on hover, like toolbar buttons in menus.
struct IconButton: View {
    let symbol: String
    let help: String
    var role: ButtonRole?
    var size: CGFloat = 26
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .semibold))
                .frame(width: size, height: size)
        }
        .buttonStyle(PanelButtonStyle(hoverInk: role == .destructive ? Theme.dangerChip : .primary,
                                     tint: role == .destructive ? Theme.dangerChip : .primary))
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A text button with a quiet pill background, for the detail action bar.
struct PillButton: View {
    let title: String
    var symbol: String?
    var image: NSImage?
    var role: ButtonRole?
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 5) {
                if let image {
                    Image(nsImage: image).resizable().frame(width: 14, height: 14).accessibilityHidden(true)
                } else if let symbol {
                    Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold)).accessibilityHidden(true)
                }
                Text(title).font(.system(size: 11.5, weight: .medium))
            }
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 9)
            .frame(height: 24)
        }
        .buttonStyle(PanelButtonStyle(ink: role == .destructive ? Theme.dangerChip : .primary,
                                     hoverInk: role == .destructive ? Theme.dangerChip : .primary,
                                     tint: role == .destructive ? Theme.dangerChip : .primary,
                                     restingFill: Theme.Chip.buttonRestingFill))
    }
}

struct SectionHeader: View {
    let title: String
    let count: Int
    var collapsed: Bool?
    var trailing: AnyView?

    /// "Recently Stopped, 3". The title is read as written, not in the capitals it is drawn in.
    static func accessibilityLabel(title: String, count: Int) -> String {
        "\(title), \(count)"
    }

    var body: some View {
        HStack(spacing: 6) {
            // VoiceOver read the title and the count as two stops, the second a bare number.
            HStack(spacing: 6) {
                Text(title.uppercased())
                    .font(Theme.sectionFont)
                    .kerning(0.7)
                    .foregroundStyle(.secondary)
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Theme.readout)
                if let collapsed {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Theme.readout)
                        .rotationEffect(.degrees(collapsed ? 0 : 90))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.accessibilityLabel(title: title, count: count))
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

struct QRCodeView: View {
    let text: String

    @State private var code: CGImage?
    private static let context = CIContext()

    var body: some View {
        ZStack {
            if let code {
                // Draw whole modules and leave a four-module quiet zone, including on a 1x display.
                let module = CGFloat(max(1, 112 / code.width))
                Image(code, scale: 1, label: Text("QR code for \(text)"))
                    .interpolation(.none)
                    .resizable()
                    .frame(width: CGFloat(code.width) * module, height: CGFloat(code.height) * module)
                    .padding(module * 4)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.white))
            }
        }
        .onChange(of: text, initial: true) { _, url in
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(url.utf8)
            filter.correctionLevel = "M"
            code = filter.outputImage.flatMap { Self.context.createCGImage($0, from: $0.extent) }
        }
    }
}

/// The Vibe Kit mark drawn in SwiftUI.
struct VibeMark: View {
    var live = false
    var size: CGFloat = 30
    var showsDot = true

    var body: some View {
        Canvas { context, canvas in
            let s = canvas.width / 19
            var v = Path()
            v.move(to: CGPoint(x: 2 * s, y: 3.4 * s))
            v.addLine(to: CGPoint(x: 7.4 * s, y: 12.9 * s))
            v.addLine(to: CGPoint(x: 12.8 * s, y: 3.4 * s))
            context.stroke(v, with: .style(.secondary), style: StrokeStyle(lineWidth: 2.2 * s, lineCap: .round, lineJoin: .round))
            guard showsDot else { return }
            let dot = Path(ellipseIn: CGRect(x: 14.2 * s, y: 1.2 * s, width: 4.4 * s, height: 4.4 * s))
            context.fill(dot, with: live ? .color(Theme.live) : .style(.tertiary))
        }
        .frame(width: size, height: size * 16 / 19)
        .accessibilityHidden(true)
    }
}

/// The mark in the panel header. Its dot is a status light for all dev servers together.
struct BrandMark: View {
    let state: LightState
    var help: String?
    var size: CGFloat = 18

    var body: some View {
        let s = size / 19
        let diameter = 4.6 * s
        VibeMark(size: size, showsDot: false)
            .overlay(alignment: .topLeading) {
                StatusLight(state: state, diameter: diameter, announcesReady: false).sized()
                    .offset(x: 16.4 * s - diameter / 2, y: 3.4 * s - diameter / 2)
            }
            .help(help ?? "")
            // Both shapes inside are decorative, so expose the overall status light in words for VoiceOver.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(help ?? "")
            .accessibilityHidden(help == nil)
    }
}

/// A switch drawn in the system accent color. The system switch turns gray whenever Vibe Kit is not the active
/// app, which is always: the panel takes the keyboard without activating Vibe Kit. Gray made on and off hard to tell apart.
struct PanelSwitch: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    static func trackOpacity(isOn: Bool, isEnabled: Bool, highContrast: Bool) -> Double {
        if isOn { return isEnabled ? 1 : 0.45 }
        if highContrast { return isEnabled ? 0.22 : 0.14 }
        return isEnabled ? 0.14 : 0.10
    }

    static func borderOpacity(isOn: Bool, isEnabled: Bool, highContrast: Bool) -> Double {
        if highContrast {
            return isOn ? (isEnabled ? 0.45 : 0.30) : (isEnabled ? 0.55 : 0.35)
        }
        return isOn ? 0 : (isEnabled ? 0.06 : 0.09)
    }

    static func borderWidth(highContrast: Bool) -> CGFloat {
        highContrast ? 1 : 0.5
    }

    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        let highContrast = contrast == .increased
        let track: AnyShapeStyle = if on {
            AnyShapeStyle(Color.accentColor.opacity(Self.trackOpacity(isOn: true, isEnabled: isEnabled, highContrast: highContrast)))
        } else {
            AnyShapeStyle(Color.primary.opacity(Self.trackOpacity(isOn: false, isEnabled: isEnabled, highContrast: highContrast)))
        }
        Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) { configuration.isOn.toggle() }
        } label: {
            Capsule()
                .fill(track)
                .overlay(Capsule().strokeBorder(
                    Color.primary.opacity(Self.borderOpacity(isOn: on, isEnabled: isEnabled, highContrast: highContrast)),
                    lineWidth: Self.borderWidth(highContrast: highContrast)
                ))
                .frame(width: 30, height: 17)
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle()
                        .fill(Color.white.opacity(isEnabled ? 1 : 0.78))
                        .shadow(color: .black.opacity(isEnabled ? 0.22 : 0.14), radius: 0.8, y: 0.5)
                        .frame(width: 13, height: 13)
                        .padding(2)
                }
                .frame(minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
        }
    }
}

/// One key combination, like ⌘R, drawn as a small key cap.
struct KeyCap: View {
    let keys: String
    @Environment(\.colorSchemeContrast) private var contrast
    init(_ keys: String) { self.keys = keys }

    var body: some View {
        let highContrast = contrast == .increased
        Text(keys)
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .foregroundStyle(highContrast ? .primary : .secondary)
            .padding(.horizontal, 5)
            .frame(minWidth: 20, minHeight: 18)
            .background(RoundedRectangle(cornerRadius: 4.5, style: .continuous).fill(Color.primary.opacity(highContrast ? 0.09 : 0.06)))
            .overlay(RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                .strokeBorder(Color.primary.opacity(highContrast ? 0.45 : 0.1), lineWidth: highContrast ? 0.75 : 0.5))
    }
}

/// Footer icon shown while the Mac is on the iPhone hotspot Vibe Kit joined with the lid closed,
/// so a Mac back in range of your usual Wi-Fi is not left on cellular unnoticed.
struct HotspotIndicator: View {
    let settings: Settings
    let openSettings: () -> Void

    var body: some View {
        Button(action: openSettings) {
            Image(systemName: "personalhotspot")
                .font(.system(size: 10.5, weight: .medium))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(PanelButtonStyle(ink: Theme.warningChip, hoverInk: Theme.warningChip, tint: Theme.warningChip))
        .help("On your iPhone's hotspot, joined by Vibe Kit while the lid was closed. Click to open Settings.")
        .accessibilityLabel("On your iPhone's hotspot")
        .accessibilityHint("Opens Settings")
    }
}

/// Quiet footer icon shown only while lid stay-awake is active or paused.
struct LidSleepIndicator: View {
    let settings: Settings
    let openSettings: () -> Void

    static func accessibilityLabel(paused: Bool, minutes: Int, outdated: Bool) -> String {
        if paused { return "Lid sleep helper paused" }
        let base = "Staying awake for \(minutes) minutes after lid close"
        return outdated ? "\(base), helper update available" : base
    }

    var body: some View {
        let paused = settings.lidHelperPaused && !settings.lidStayAwake
        Button(action: openSettings) {
            Image(systemName: paused ? "moon.zzz" : "moon.fill")
                .font(.system(size: 10.5, weight: .medium))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(PanelButtonStyle(ink: paused ? Theme.warningChip : Theme.readout,
                                     hoverInk: paused ? Theme.warningChip : .primary,
                                     tint: paused ? Theme.warningChip : .primary))
        .help(paused ? "Lid sleep helper is paused. Click to open Settings."
                     : settings.lidHelperOutdatedActive
                     ? "Staying awake for \(settings.lidSleepMinutes)m after lid close (helper update available)"
                     : "Staying awake for \(settings.lidSleepMinutes)m after lid close")
        .accessibilityLabel(Self.accessibilityLabel(paused: paused, minutes: settings.lidSleepMinutes,
                                                    outdated: settings.lidHelperOutdatedActive))
        .accessibilityHint("Opens Settings")
    }
}

extension Toast {
    /// Speaks the toast. Errors interrupt other speech, because they vanish after a few seconds.
    @MainActor func announce() {
        var text = AttributedString(announcement)
        text.accessibilitySpeechAnnouncementPriority = isError ? .high : .default
        AccessibilityNotification.Announcement(text).post()
    }
}

/// A toast in a page footer: one line, with the full message on hover when it does not fit.
struct ToastLabel: View {
    let toast: Toast

    var body: some View {
        HStack(spacing: 8) {
            // The icon only repeats what the announcement and the text say.
            Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(toast.isError ? Theme.warning : Theme.live)
                .font(.system(size: 11.5))
                .accessibilityHidden(true)
            Text(toast.message)
                .font(Theme.metaFont)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(toast.message)
                .accessibilityLabel(toast.announcement)
        }
    }
}

/// What a list page's footer shows, left to right. A toast takes the place of the summary text only. The buttons stay,
/// so a "Copied" message never pulls Stop All or New out from under the pointer or keyboard focus for a few seconds.
enum FooterItem: Equatable {
    case toast, summary, hotspot, lidSleep, stopAll, newFromClipboard, newPrompt

    static func servers(toast: Bool, devCount: Int, hotspot: Bool, lidSleep: Bool) -> [FooterItem] {
        var items: [FooterItem] = [toast ? .toast : .summary]
        if hotspot { items.append(.hotspot) }
        if lidSleep { items.append(.lidSleep) }
        if devCount > 0 { items.append(.stopAll) }
        return items
    }

    static func prompts(toast: Bool, promptCount: Int, clipboard: Bool, hotspot: Bool, lidSleep: Bool) -> [FooterItem] {
        var items: [FooterItem] = [toast ? .toast : .summary]
        if hotspot { items.append(.hotspot) }
        if lidSleep { items.append(.lidSleep) }
        if clipboard && promptCount > 0 { items.append(.newFromClipboard) }
        if promptCount > 0 { items.append(.newPrompt) }
        return items
    }
}

/// Shown inside the panel when a release `.app` bundle was opened directly from a disk image or Downloads
/// (AppTranslocation), where automatic updates, launch at login, lid sleep, and the CLI symlink are disabled.
struct InstallLocationBanner: View {
    let settings: Settings
    let onClose: () -> Void
    var openApplications: () -> Void = {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
    }
    @Environment(\.colorSchemeContrast) private var contrast

    static func detail(for bundlePath: String) -> String {
        if bundlePath.hasPrefix("/Volumes/") {
            return "Running from the disk image disables updates, launch at login, and the CLI."
        }
        return "Running from a temporary folder disables updates, launch at login, and the CLI."
    }

    var body: some View {
        let highContrast = contrast == .increased
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.warningChip)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Move Vibe Kit to Applications")
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(Self.detail(for: settings.bundlePath))
                        .font(Theme.metaFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                IconButton(symbol: "xmark", help: "Dismiss for now", size: 22) {
                    settings.dismissedInstallLocationNotice = true
                }
            }
            HStack(spacing: 6) {
                PillButton(title: "Open Applications", symbol: "folder") {
                    openApplications()
                    onClose()
                }
                .help("Open the Applications folder in Finder")
                .accessibilityLabel("Open Applications folder in Finder")
            }
            .padding(.leading, 18)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(Theme.cardShade)))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Theme.warningChip.opacity(highContrast ? 0.72 : 0.34), lineWidth: highContrast ? 1 : 0.75)
                .allowsHitTesting(false)
        )
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 2)
    }
}

/// The arrow keys move a highlight through a list while focus stays in the search field. VoiceOver follows focus,
/// so it hears nothing about the move unless the list says where the highlight went.
enum ListSelection {
    /// "storefront, Next.js, port 3000, 2 of 5".
    static func announcement(_ label: String, position: Int, count: Int) -> String {
        "\(label), \(position) of \(count)"
    }
}
