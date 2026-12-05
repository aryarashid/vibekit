import AppKit
import os
import SwiftUI
import VibeKitCore

enum Theme {
    /// Brand palette: neon in dark mode, deeper shades in light mode so text stays readable.
    struct Hue {
        let dark: UInt32
        let light: UInt32

        static let mint = Hue(dark: 0x34D399, light: 0x059669)
        static let amber = Hue(dark: 0xFBBF24, light: 0xD97706)
        static let red = Hue(dark: 0xFF5C7A, light: 0xDC2626)
        static let violet = Hue(dark: 0xA78BFA, light: 0x7C3AED)
        static let cyan = Hue(dark: 0x22D3EE, light: 0x0E7490)
        static let all = [mint, amber, red, violet, cyan]
        /// Gray for counts, readouts and quiet labels. Not a brand color, so not in `all`.
        static let readout = Hue(dark: 0xAEADB5, light: 0x575961)
    }

    static let mintNS = dynamic(.mint)
    static let amberNS = dynamic(.amber)
    static let redNS = dynamic(.red)
    static let violetNS = dynamic(.violet)
    static let cyanNS = dynamic(.cyan)
    // Status lights are shapes, not text, so they keep more of their color.
    static let mintLightNS = dynamic(.mint, needed: Contrast.graphics)
    static let amberLightNS = dynamic(.amber, needed: Contrast.graphics)
    static let redLightNS = dynamic(.red, needed: Contrast.graphics)

    /// How much of the primary color a selected row, open row, or grouped card lays over the glass.
    static let selectedRowShade = 0.075
    static let openRowShade = 0.06
    static let cardShade = 0.035

    /// Backdrops used by shaded rows and cards, where text needs a touch more contrast than on bare glass.
    static let selectedRowBackdrop = Contrast.Backdrop(shade: selectedRowShade)
    static let cardBackdrop = Contrast.Backdrop(shade: cardShade)

    /// Colored text on a capsule filled with that same color: tags, the HTTP status chip, the crash pill and
    /// destructive buttons. The views draw with these fills, and the chip colors below are made readable on them.
    enum Chip {
        static let tagFill = 0.08
        static let crashFill = 0.07
        static let statusFill = 0.13
        static let stopAllConfirmFill = 0.14
        static let promptCopiedRowFill = 0.16
        static let promptCopiedBadgeFill = 0.09
        static let buttonRestingFill = 0.06
        static let buttonHoverFill = 0.12
        static let buttonPressedFill = 0.18
        /// Under macOS Increase Contrast, tinted chip fills lighten by half so dark-mode chips keep distinct
        /// hues while hitting WCAG AAA (7:1) instead of washing out to pure white.
        static let highContrastFillScale = 0.5

        static func fill(_ base: Double, highContrast: Bool) -> Double {
            highContrast ? base * highContrastFillScale : base
        }

        /// Every backdrop colored chip text is drawn on. Tags and crash pills sit in rows that may be selected;
        /// the status chip and buttons sit in an open row or on the panel footer.
        static let backdrops: [Contrast.Backdrop] =
            [tagFill, crashFill].map { Contrast.Backdrop(shade: selectedRowShade, fill: $0) }
            + [statusFill, buttonRestingFill, buttonHoverFill, buttonPressedFill].map { Contrast.Backdrop(shade: openRowShade, fill: $0) }
            + [Contrast.Backdrop(shade: 0, fill: stopAllConfirmFill), cardBackdrop]
        /// More shade or more fill only lowers contrast, so text that reads on this reads on all of them.
        static let worst = Contrast.Backdrop(shade: backdrops.map(\.shade).max()!, fill: backdrops.map(\.fill).max()!)
        static let highContrastWorst = Contrast.Backdrop(shade: worst.shade, fill: fill(worst.fill, highContrast: true))
    }

    /// The hex a hue draws for text in one appearance, over `backdrop`.
    static func hex(_ hue: Hue, dark: Bool, highContrast: Bool = false, needed: Double = Contrast.minimum, backdrop: Contrast.Backdrop = .panel) -> UInt32 {
        let target = highContrast ? enhancedTarget(for: needed) : needed
        return Contrast.readable(dark ? hue.dark : hue.light, dark: dark, needed: target, backdrop: backdrop)
    }

    private static func enhancedTarget(for needed: Double) -> Double {
        needed <= Contrast.graphics ? max(needed, Contrast.enhancedGraphics) : max(needed, Contrast.enhanced)
    }

    /// Up and healthy.
    static let live = Color(nsColor: mintNS)
    /// Listening but not answering yet, or running hot.
    static let warning = Color(nsColor: amberNS)
    /// Server errors, crashes and destructive actions.
    static let danger = Color(nsColor: redNS)
    static let violet = Color(nsColor: violetNS)
    static let cyan = Color(nsColor: cyanNS)
    // The same hues for text on their own tinted chip, a little deeper (or lighter) so they still pass AA there,
    // and AAA with distinct hues under Increase Contrast.
    static let liveChipNS = dynamic(.mint, backdrop: Chip.worst, highContrastBackdrop: Chip.highContrastWorst)
    static let warningChipNS = dynamic(.amber, backdrop: Chip.worst, highContrastBackdrop: Chip.highContrastWorst)
    static let dangerChipNS = dynamic(.red, backdrop: Chip.worst, highContrastBackdrop: Chip.highContrastWorst)
    static let violetChipNS = dynamic(.violet, backdrop: Chip.worst, highContrastBackdrop: Chip.highContrastWorst)
    static let cyanChipNS = dynamic(.cyan, backdrop: Chip.worst, highContrastBackdrop: Chip.highContrastWorst)
    static let liveChip = Color(nsColor: liveChipNS)
    static let warningChip = Color(nsColor: warningChipNS)
    static let dangerChip = Color(nsColor: dangerChipNS)
    static let violetChip = Color(nsColor: violetChipNS)
    static let cyanChip = Color(nsColor: cyanChipNS)

    static let rowRadius: CGFloat = 10
    // Room for a 7-point light, its gap and all five SF Mono digits.
    static let portColumn: CGFloat = 72
    static let rowGap: CGFloat = 8
    /// The least space between a row's text and the readout or buttons at its trailing edge.
    static let readoutGap: CGFloat = 12
    static let readoutNS = dynamic(.readout, backdrop: selectedRowBackdrop)
    static let readout = Color(nsColor: readoutNS)

    static let portFont = Font.system(size: 17, weight: .semibold, design: .monospaced)
    static let titleFont = Font.system(size: 13, weight: .semibold)
    static let metaFont = Font.system(size: 11)
    static let monoSmall = Font.system(size: 10.5, design: .monospaced)
    static let sectionFont = Font.system(size: 10.5, weight: .semibold)

    /// CPU above this counts as busy: compiling, reloading or serving load.
    static let busyCPU = 10.0

    /// Color for a CPU reading: none while calm, amber when warm, red when it is eating cores.
    static func heat(_ cpu: Double) -> Color? {
        if cpu >= 80 { return danger }
        if cpu >= 30 { return warning }
        return nil
    }

    static func dynamic(_ hue: Hue, needed: Double = Contrast.minimum, backdrop: Contrast.Backdrop = .panel,
                        highContrastBackdrop: Contrast.Backdrop? = nil) -> NSColor {
        dynamic(dark: hue.dark, light: hue.light, needed: needed, backdrop: backdrop, highContrastBackdrop: highContrastBackdrop)
    }

    /// Test hook for simulating macOS Increase Contrast without toggling the host system setting.
    private static let highContrastOverrideLock = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    static func setHighContrastOverride(_ value: Bool?) {
        highContrastOverrideLock.withLock { $0 = value }
    }

    /// True when macOS Increase Contrast is enabled or `appearance` is a high-contrast variant.
    static func isHighContrast(_ appearance: NSAppearance) -> Bool {
        if let override = highContrastOverrideLock.withLock({ $0 }) { return override }
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast { return true }
        switch appearance.name {
        case .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
             .accessibilityHighContrastVibrantLight, .accessibilityHighContrastVibrantDark:
            return true
        default:
            return false
        }
    }

    /// A color for each appearance, each nudged until it reads as text (or, with `needed`, as a shape) on the panel's glass,
    /// or on `backdrop` when it sits on a chip. Under macOS Increase Contrast, raises contrast to WCAG AAA (7:1 for text, 4.5:1 for shapes).
    static func dynamic(dark: UInt32, light: UInt32, needed: Double = Contrast.minimum, backdrop: Contrast.Backdrop = .panel,
                        highContrastBackdrop: Contrast.Backdrop? = nil) -> NSColor {
        let enhanced = enhancedTarget(for: needed)
        let hcBackdrop = highContrastBackdrop ?? backdrop
        let darkColor = srgb(Contrast.readable(dark, dark: true, needed: needed, backdrop: backdrop))
        let lightColor = srgb(Contrast.readable(light, dark: false, needed: needed, backdrop: backdrop))
        let darkHigh = srgb(Contrast.readable(dark, dark: true, needed: enhanced, backdrop: hcBackdrop))
        let lightHigh = srgb(Contrast.readable(light, dark: false, needed: enhanced, backdrop: hcBackdrop))
        return NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if isHighContrast(appearance) { return isDark ? darkHigh : lightHigh }
            return isDark ? darkColor : lightColor
        }
    }

    static func srgb(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    /// Brand color NSColor, checked against a selected row so framework labels stay WCAG AA on bare, open, and selected rows.
    @MainActor static func tintNS(_ hex: UInt32) -> NSColor {
        if let cached = tintNSColors[hex] { return cached }
        let color = dynamic(dark: hex, light: hex, backdrop: selectedRowBackdrop)
        tintNSColors[hex] = color
        return color
    }

    /// Brand colors, darker in light mode and lighter in dark mode only when they would be hard to read.
    @MainActor static func tint(_ hex: UInt32?) -> Color {
        guard let hex else { return .primary }
        return Color(nsColor: tintNS(hex))
    }

    @MainActor private static var tintNSColors: [UInt32: NSColor] = [:]
}

extension Framework {
    @MainActor var tint: Color { Theme.tint(color) }
}

enum Format {
    static func uptime(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m" }
        let days = hours / 24
        return hours % 24 == 0 ? "\(days)d" : "\(days)d \(hours % 24)h"
    }

    static func memory(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb < 1 { return "<1 MB" }
        // Compare what will be shown, so 1023.6 MB is "1.0 GB", not "1024 MB".
        if mb.rounded() < 1024 { return "\(Int(mb.rounded())) MB" }
        return String(format: "%.1f GB", mb / 1024)
    }

    static func cpu(_ value: Double) -> String {
        if value < 0.05 { return "0%" }
        // 9.95 and up would print as "10.0%", one character wider than the "10%" just above it.
        if value < 9.95 { return String(format: "%.1f%%", value) }
        return "\(Int(value.rounded()))%"
    }

    static func ago(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        return uptime(since: date, now: now) + " ago"
    }

    /// "now", "5m", "3h", "2d", "6w": for tight columns.
    static func short(since date: Date, now: Date = Date()) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date))) / 60
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        return days < 14 ? "\(days)d" : "\(days / 7)w"
    }

    /// A rough token count, at about four characters a token, which is close for English prose and code.
    static func tokens(_ text: String) -> String {
        let count = Int((Double(text.count) / 4).rounded())
        return count == 1 ? "about 1 token" : "about \(count.formatted()) tokens"
    }

    static func path(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path == home || path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
