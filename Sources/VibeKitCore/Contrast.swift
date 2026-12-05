import Foundation

/// WCAG contrast math, so brand colors used for text stay readable on the panel's glass in both modes.
public enum Contrast {
    /// What body text needs (WCAG AA).
    public static let minimum = 4.5
    /// What body text needs when macOS Increase Contrast is on (WCAG AAA).
    public static let enhanced = 7.0
    /// What shapes and icons need, such as status lights.
    public static let graphics = 3.0
    /// What shapes and icons need when macOS Increase Contrast is on.
    public static let enhancedGraphics = 4.5
    /// The glass behind the text: about #EBEBEB in light mode and #262626 in dark mode.
    static let lightPanelHex: UInt32 = 0xEBEBEB
    static let darkPanelHex: UInt32 = 0x262626
    static let lightPanel = luminance(lightPanelHex)
    static let darkPanel = luminance(darkPanelHex)

    /// What sits between the glass and a chip's text. The views draw with these same numbers.
    public struct Backdrop: Sendable {
        /// The primary color laid over the glass by a selected or open row: black in light mode, white in dark.
        public var shade: Double
        /// The text's own color laid over that, as the chip's tinted fill.
        public var fill: Double

        public init(shade: Double = 0, fill: Double = 0) {
            self.shade = shade
            self.fill = fill
        }

        /// The bare panel.
        public static let panel = Backdrop()
    }

    /// Relative luminance of an sRGB color, from 0 (black) to 1 (white).
    public static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let value = Double((hex >> shift) & 0xFF) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }

    public static func ratio(_ a: UInt32, _ b: UInt32) -> Double {
        ratio(luminances: luminance(a), luminance(b))
    }

    static func ratio(luminances a: Double, _ b: Double) -> Double {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// Contrast of `hex` against the panel, or against a chip on it whose fill is `hex` itself at `backdrop.fill`.
    public static func onPanel(_ hex: UInt32, dark: Bool, backdrop: Backdrop = .panel) -> Double {
        guard backdrop.shade > 0 || backdrop.fill > 0 else {
            return ratio(luminances: luminance(hex), dark ? darkPanel : lightPanel)
        }
        let shaded = mix(dark ? darkPanelHex : lightPanelHex, dark ? 0xFFFFFF : 0x000000, backdrop.shade)
        return ratio(hex, mix(shaded, hex, backdrop.fill))
    }

    /// The color itself when it already reads well on the panel. Otherwise it is mixed toward black in light mode,
    /// or white in dark mode, only as far as it takes to reach `needed`, so the hue stays recognisable.
    /// A chip's fill moves with its text, so each step is checked against the fill that step would draw.
    public static func readable(_ hex: UInt32, dark: Bool, needed: Double = minimum, backdrop: Backdrop = .panel) -> UInt32 {
        guard onPanel(hex, dark: dark, backdrop: backdrop) < needed else { return hex }
        let target: UInt32 = dark ? 0xFFFFFF : 0x000000
        var low = 0.0, high = 1.0
        for _ in 0..<16 {
            let mid = (low + high) / 2
            if onPanel(mix(hex, target, mid), dark: dark, backdrop: backdrop) >= needed { high = mid } else { low = mid }
        }
        return mix(hex, target, high)
    }

    /// `a` moved `fraction` of the way to `b`, per sRGB channel.
    static func mix(_ a: UInt32, _ b: UInt32, _ fraction: Double) -> UInt32 {
        func channel(_ shift: UInt32) -> UInt32 {
            let x = Double((a >> shift) & 0xFF), y = Double((b >> shift) & 0xFF)
            return UInt32((x + (y - x) * fraction).rounded()) << shift
        }
        return channel(16) | channel(8) | channel(0)
    }
}
