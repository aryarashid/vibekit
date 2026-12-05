import AppKit
import XCTest
@testable import VibeKit
import VibeKitCore

/// Colored text on a capsule tinted with the same color (tags, the HTTP status chip, the crash pill, Force Quit)
/// must still reach WCAG AA, on the exact fills and row shades the views draw.
final class ThemeTests: XCTestCase {
    private func resolvedHex(_ color: NSColor, dark: Bool, highContrast: Bool = false) throws -> UInt32 {
        Theme.setHighContrastOverride(highContrast)
        defer { Theme.setHighContrastOverride(nil) }
        let appearance = try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua))
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.sRGB)
        }
        let srgb = try XCTUnwrap(resolved)
        let r = UInt32((srgb.redComponent * 255).rounded())
        let g = UInt32((srgb.greenComponent * 255).rounded())
        let b = UInt32((srgb.blueComponent * 255).rounded())
        return (r << 16) | (g << 8) | b
    }

    func testChipTextReadsOnEveryChipBackdrop() {
        for hue in Theme.Hue.all {
            for dark in [false, true] {
                let chip = Theme.hex(hue, dark: dark, backdrop: Theme.Chip.worst)
                for backdrop in Theme.Chip.backdrops {
                    let ratio = Contrast.onPanel(chip, dark: dark, backdrop: backdrop)
                    XCTAssertGreaterThanOrEqual(ratio, Contrast.minimum,
                        "\(String(chip, radix: 16)) dark: \(dark) shade: \(backdrop.shade) fill: \(backdrop.fill)")
                }
            }
        }
    }

    /// The panel colors alone were what chips used before, and they fall short on the chips.
    func testPanelColorsAloneAreNotEnoughOnChips() {
        let red = Theme.hex(.red, dark: false)
        let pressed = Contrast.Backdrop(shade: Theme.openRowShade, fill: Theme.Chip.buttonPressedFill)
        XCTAssertLessThan(Contrast.onPanel(red, dark: false, backdrop: pressed), Contrast.minimum)
        let crash = Theme.hex(.red, dark: true)
        let crashPill = Contrast.Backdrop(shade: Theme.selectedRowShade, fill: Theme.Chip.crashFill)
        XCTAssertLessThan(Contrast.onPanel(crash, dark: true, backdrop: crashPill), Contrast.minimum)
    }

    func testPanelTextColorsAreUnchanged() {
        // Text on the bare panel (CPU readouts, Delete, the footer) keeps its color.
        XCTAssertEqual(Theme.hex(.red, dark: false), 0xCE2424) // #DC2626, already nudged for the panel
        XCTAssertEqual(Theme.hex(.mint, dark: true), 0x34D399)
        XCTAssertEqual(Theme.hex(.violet, dark: false), 0x7C3AED)
    }

    func testWorstBackdropCoversEveryChip() {
        for backdrop in Theme.Chip.backdrops {
            XCTAssertLessThanOrEqual(backdrop.shade, Theme.Chip.worst.shade)
            XCTAssertLessThanOrEqual(backdrop.fill, Theme.Chip.worst.fill)
        }
    }

    /// PromptRow's "Copied" capsule sits on a violet-tinted row plus its own capsule fill, using the exact
    /// `Theme.violetChipNS` ink and `Theme.Chip` opacities the view draws (AA normally, AAA under Increase Contrast).
    func testPromptCopiedBadgeMeetsAAInBothModes() throws {
        func mix(_ a: UInt32, _ b: UInt32, _ fraction: Double) -> UInt32 {
            func ch(_ shift: UInt32) -> UInt32 {
                let x = Double((a >> shift) & 0xFF), y = Double((b >> shift) & 0xFF)
                return UInt32((x + (y - x) * fraction).rounded()) << shift
            }
            return ch(16) | ch(8) | ch(0)
        }
        for highContrast in [false, true] {
            let needed = highContrast ? Contrast.enhanced : Contrast.minimum
            for dark in [false, true] {
                let violet = try resolvedHex(Theme.violetChipNS, dark: dark, highContrast: highContrast)
                let base: UInt32 = dark ? 0x262626 : 0xEBEBEB
                let rowBg = mix(base, violet, Theme.Chip.fill(Theme.Chip.promptCopiedRowFill, highContrast: highContrast))
                let badgeBg = mix(rowBg, violet, Theme.Chip.fill(Theme.Chip.promptCopiedBadgeFill, highContrast: highContrast))
                XCTAssertGreaterThanOrEqual(Contrast.ratio(violet, badgeBg), needed, "dark: \(dark) highContrast: \(highContrast)")
            }
        }
    }

    /// Framework labels appear on bare, open, and selected rows, so the actual resolved `Theme.tintNS` color
    /// must pass AA on selected rows too.
    @MainActor func testFrameworkTintsReadOnBareOpenAndSelectedRows() throws {
        let samples: [UInt32] = [
            0x05998B, // FastAPI / Uvicorn
            0x2496ED, // Docker
            0x00DC82, // Nuxt
            0x8DD6F9, // webpack
            0x3992FF, // Remix
            0x005EB8, // OpenSearch
            0x00ADD8, // Go
            0x44B78B, // Django
            0xFBBF24, // amber
            0xDC382D, // Redis
            0x8B7CFF, // Vite
        ]
        for raw in samples {
            let nsColor = Theme.tintNS(raw)
            for dark in [false, true] {
                let drawn = try resolvedHex(nsColor, dark: dark)
                for shade in [0, Theme.openRowShade, Theme.selectedRowShade] {
                    let ratio = Contrast.onPanel(drawn, dark: dark, backdrop: Contrast.Backdrop(shade: shade))
                    XCTAssertGreaterThanOrEqual(ratio, Contrast.minimum,
                        "raw=\(String(raw, radix: 16)) drawn=\(String(drawn, radix: 16)) dark=\(dark) shade=\(shade)")
                }
            }
        }
    }

    /// Every ANSI terminal tone in LogPage (including `.muted` / dim) resolves against the shaded log card (`Theme.cardShade`).
    @MainActor func testLogTonesReadOnTheLogCardInBothModes() throws {
        for tone in ANSI.Tone.allCases {
            for dark in [false, true] {
                let drawn = try resolvedHex(tone.color, dark: dark)
                let ratio = Contrast.onPanel(drawn, dark: dark, backdrop: Theme.cardBackdrop)
                XCTAssertGreaterThanOrEqual(ratio, Contrast.minimum, "\(tone) \(String(drawn, radix: 16)) dark: \(dark)")
            }
        }
        // Dim uncolored runs share `ANSI.Tone.mutedInk`.
        let dim = ANSI.render("\u{1B}[2mdim")
        XCTAssertEqual(dim.attributes(at: 0, effectiveRange: nil)[.foregroundColor] as? NSColor, ANSI.Tone.mutedInk)
    }

    /// Under macOS Increase Contrast, text inks (panel, readout, chips, framework tints, log tones) reach WCAG AAA (7:1)
    /// and status-light shapes reach 4.5:1 across both light and dark modes.
    @MainActor func testIncreaseContrastReachesAAAInBothModes() throws {
        let panelInks: [(String, NSColor)] = [
            ("mint", Theme.mintNS), ("amber", Theme.amberNS), ("red", Theme.redNS),
            ("violet", Theme.violetNS), ("cyan", Theme.cyanNS),
        ]
        let chipInks: [(String, NSColor)] = [
            ("mintChip", Theme.liveChipNS), ("amberChip", Theme.warningChipNS), ("redChip", Theme.dangerChipNS),
            ("violetChip", Theme.violetChipNS), ("cyanChip", Theme.cyanChipNS),
        ]
        let lightInks: [(String, NSColor)] = [
            ("mintLight", Theme.mintLightNS), ("amberLight", Theme.amberLightNS), ("redLight", Theme.redLightNS),
        ]
        for dark in [false, true] {
            for (name, color) in panelInks {
                let hex = try resolvedHex(color, dark: dark, highContrast: true)
                XCTAssertGreaterThanOrEqual(Contrast.onPanel(hex, dark: dark), Contrast.enhanced, "\(name) dark: \(dark)")
            }
            let readoutHex = try resolvedHex(Theme.readoutNS, dark: dark, highContrast: true)
            for shade in [0, Theme.openRowShade, Theme.selectedRowShade] {
                XCTAssertGreaterThanOrEqual(Contrast.onPanel(readoutHex, dark: dark, backdrop: Contrast.Backdrop(shade: shade)),
                                            Contrast.enhanced, "readout dark: \(dark) shade: \(shade)")
            }
            var chipHexes: [UInt32] = []
            for (name, color) in chipInks {
                let hex = try resolvedHex(color, dark: dark, highContrast: true)
                chipHexes.append(hex)
                // Dark Increase Contrast chips must keep distinct hues rather than washing out to pure white.
                if dark { XCTAssertLessThan(hex, 0xFFFFFF, "\(name) washed out to pure white in dark Increase Contrast") }
                XCTAssertGreaterThanOrEqual(Contrast.onPanel(hex, dark: dark, backdrop: Theme.Chip.highContrastWorst), Contrast.enhanced,
                                            "\(name) highContrastWorst dark: \(dark)")
                for backdrop in Theme.Chip.backdrops {
                    let scaled = Contrast.Backdrop(shade: backdrop.shade, fill: Theme.Chip.fill(backdrop.fill, highContrast: true))
                    XCTAssertGreaterThanOrEqual(Contrast.onPanel(hex, dark: dark, backdrop: scaled), Contrast.enhanced,
                                                "\(name) dark: \(dark) shade: \(scaled.shade) fill: \(scaled.fill)")
                }
            }
            XCTAssertEqual(Set(chipHexes).count, chipInks.count, "Increase Contrast chips must remain pairwise distinct (dark: \(dark))")
            for (name, color) in lightInks {
                let hex = try resolvedHex(color, dark: dark, highContrast: true)
                XCTAssertGreaterThanOrEqual(Contrast.onPanel(hex, dark: dark), Contrast.enhancedGraphics, "\(name) dark: \(dark)")
            }
            for tone in ANSI.Tone.allCases {
                let hex = try resolvedHex(tone.color, dark: dark, highContrast: true)
                XCTAssertGreaterThanOrEqual(Contrast.onPanel(hex, dark: dark, backdrop: Theme.cardBackdrop), Contrast.enhanced,
                                            "ANSI.\(tone) dark: \(dark)")
            }
            for raw: UInt32 in [0x05998B, 0x2496ED, 0x00DC82, 0xFBBF24, 0xDC382D, 0x8B7CFF] {
                let hex = try resolvedHex(Theme.tintNS(raw), dark: dark, highContrast: true)
                XCTAssertGreaterThanOrEqual(Contrast.onPanel(hex, dark: dark, backdrop: Theme.selectedRowBackdrop), Contrast.enhanced,
                                            "tint \(String(raw, radix: 16)) dark: \(dark)")
            }
        }
    }
}
