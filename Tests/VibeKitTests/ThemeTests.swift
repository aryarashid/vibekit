import XCTest
@testable import VibeKit
import VibeKitCore

/// Colored text on a capsule tinted with the same color (tags, the HTTP status chip, the crash pill, Force Quit)
/// must still reach WCAG AA, on the exact fills and row shades the views draw.
final class ThemeTests: XCTestCase {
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
}
