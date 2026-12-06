import AppKit
import Foundation
import XCTest
@testable import VibeKit

final class LogTests: XCTestCase {
    func testFullCopyIncludesOutputBeforeTailAndOmitsTerminalControls() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let prefix = "first line\n" + String(repeating: "ready\n", count: 18_000)
        try Data((prefix + "\u{1B}[31mexit 1\u{1B}[0m").utf8).write(to: url)
        XCTAssertEqual(try LogPage.fullOutput(of: url), prefix + "exit 1")
        XCTAssertFalse(LogPage.tail(of: url, bytes: 96 * 1024).hasPrefix("first line"))
        try Data("\u{1B}[31mfirst\r\nsecond\r\n".utf8).write(to: url)
        XCTAssertEqual(try LogPage.fullOutput(of: url), "first\nsecond\n")
        try Data().write(to: url)
        XCTAssertEqual(try LogPage.fullOutput(of: url), "")
    }

    func testTailReadsOnlyTheBudgetAndDropsPartialLine() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("discarded prefix\nfirst complete line\nlast line\n".utf8).write(to: url)
        XCTAssertEqual(LogPage.tail(of: url, bytes: 32), "first complete line\nlast line\n")
        XCTAssertEqual(LogPage.tail(of: url, bytes: 0), "")
    }

    func testTailKeepsASingleLongLineEndingInNewline() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let longLine = String(repeating: "x", count: 80) + "\n"
        try Data(longLine.utf8).write(to: url)
        XCTAssertEqual(LogPage.tail(of: url, bytes: 20), String(repeating: "x", count: 19) + "\n")
    }

    @MainActor func testTerminalColorsDoNotLeakEscapeSequences() {
        let output = ANSI.render("\u{1B}[31mError\u{1B}[0m\nprogress 1\rprogress 2")
        XCTAssertEqual(output.string, "Error\nprogress 2\n")
    }

    @MainActor func testTwoCharacterAndNonLetterCSIEscapesDoNotSwallowTheLine() {
        // `tput sgr0` emits ESC ( B; ESC 7 saves the cursor; CSI 2 @ inserts blanks.
        let output = ANSI.render("\u{1B}(B\u{1B}[m\u{1B}[2@ready\u{1B}7 in 120 ms\n\u{1B}]0;title\u{07}next")
        XCTAssertEqual(output.string, "ready in 120 ms\nnext\n")
    }

    @MainActor func testTruecolorBackgroundIsNotReadAsDimOrRed() {
        let output = ANSI.render("\u{1B}[48;2;31;2;0mplain")
        let attrs = output.attributes(at: 0, effectiveRange: nil)
        XCTAssertEqual(attrs[.foregroundColor] as? NSColor, .labelColor)
        XCTAssertEqual(attrs[.font] as? NSFont, ANSI.font)
    }

    @MainActor func testColonFormColorsDoNotResetTheLine() {
        let output = ANSI.render("\u{1B}[1m\u{1B}[38:2:255:0:0mbold")
        XCTAssertEqual(output.attributes(at: 0, effectiveRange: nil)[.font] as? NSFont, ANSI.boldFont)
    }

    /// A redrawn line keeps the colors set before its carriage return, and takes the ones set after it.
    func testARedrawnLineKeepsTheColorsAroundItsCarriageReturn() {
        let reset = ANSI.parse("\u{1B}[31mred\n\u{1B}[0mprogress\rDone")
        XCTAssertEqual(reset, [ANSI.Run(text: "red\n", tone: .red, bold: false, dim: false),
                               ANSI.Run(text: "Done\n", tone: nil, bold: false, dim: false)])
        let colored = ANSI.parse("\u{1B}[36m⠋\u{1B}[0m Building\r\u{1B}[32m✔\u{1B}[0m Built")
        XCTAssertEqual(colored, [ANSI.Run(text: "✔", tone: .green, bold: false, dim: false),
                                 ANSI.Run(text: " Built\n", tone: nil, bold: false, dim: false)])
    }

    /// What a spinner leaves behind: a trailing return keeps the line, and erasing after one clears it.
    func testCarriageReturnsAndErasesLeaveWhatATerminalShows() {
        func text(_ input: String) -> String { ANSI.parse(input).map(\.text).joined() }
        XCTAssertEqual(text("ready\r"), "ready\n")
        XCTAssertEqual(text("a\r\rb"), "b\n")
        XCTAssertEqual(text("⠋ Loading\r\u{1B}[K✔ Done"), "✔ Done\n")
        XCTAssertEqual(text("⠋ Loading\r\u{1B}[K\nnext"), "\nnext\n")
        XCTAssertEqual(text("⠋ Loading\u{1B}[2K\u{1B}[1Gdone"), "done\n")
        // Erasing to the end of the line from where the text stopped removes nothing.
        XCTAssertEqual(text("compiled\u{1B}[K in 3 ms"), "compiled in 3 ms\n")
    }

    /// 256-color and truecolor foregrounds take the nearest ink, in both the semicolon and the colon form.
    func testExtendedForegroundColorsTakeTheNearestInk() {
        func tone(_ escape: String) -> ANSI.Tone? { ANSI.parse("\u{1B}[31mred\u{1B}[\(escape)mtext").last?.tone }
        XCTAssertEqual(tone("38;5;46"), .green)
        XCTAssertEqual(tone("38;2;0;255;0"), .green)
        XCTAssertEqual(tone("38:5:46"), .green)
        XCTAssertEqual(tone("38:2::0:255:0"), .green)
        XCTAssertEqual(tone("38:2:0:255:0"), .green)
        XCTAssertEqual(tone("38;5;9"), .red)
        XCTAssertEqual(tone("38;5;208"), .yellow)        // Orange.
        XCTAssertEqual(tone("38;2;97;175;239"), .blue)
        XCTAssertEqual(tone("38;2;198;120;221"), .purple)
        XCTAssertEqual(tone("38;2;86;182;194"), .teal)
        XCTAssertEqual(tone("38;5;240"), .muted)         // Dark grey.
        XCTAssertNil(tone("38;5;255"))                   // Near white is the default text color, not the red before it.
        XCTAssertNil(tone("38;5;15"))
        XCTAssertNil(tone("38;2;255"))                   // Cut short: the default color.
        // A background or underline color leaves the text color alone, and the code after it still applies.
        XCTAssertEqual(tone("48;5;46"), .red)
        XCTAssertEqual(tone("58:2::0:255:0"), .red)
        XCTAssertEqual(tone("48;2;0;0;0;32"), .green)
        XCTAssertEqual(tone("38;5;46;31"), .red)
    }

    /// The same characters in a new color, as when an escape cut in half by the tail window completes.
    @MainActor func testAColorOnlyChangeReachesTheTextView() throws {
        let scroll = LogTextView.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        LogTextView.show(ANSI.render("\u{1B}[31mhello"), in: scroll)
        func color() -> NSColor? { text.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor }
        XCTAssertEqual(color(), ANSI.Tone.red.color)
        text.setSelectedRange(NSRange(location: 1, length: 3))
        LogTextView.show(ANSI.render("\u{1B}[32mhello"), in: scroll)
        XCTAssertEqual(color(), ANSI.Tone.green.color)
        XCTAssertEqual(text.selectedRange(), NSRange(location: 1, length: 3), "Recoloring must not drop the selection")
    }

    /// The text view swaps in other fonts for glyphs the log font lacks. That must not read as a color change,
    /// or every refresh of a quiet log would rewrite and lay out the whole text again.
    @MainActor func testAnUnchangedLogIsLeftAlone() throws {
        let scroll = LogTextView.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 300, height: 100)
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        let storage = try XCTUnwrap(text.textStorage)
        let log = "\u{1B}[32m➜\u{1B}[0m  Local: http://localhost:5173/\n\u{1B}[32m✓\u{1B}[0m ready 🚀 ⠋ 完了\n"
        LogTextView.show(ANSI.render(log), in: scroll)
        let container = try XCTUnwrap(text.textContainer)
        text.layoutManager?.ensureLayout(for: container)
        var edits = 0
        let observer = NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) { _ in
                MainActor.assumeIsolated { edits += 1 }
            }
        defer { NotificationCenter.default.removeObserver(observer) }
        for _ in 0..<3 {
            LogTextView.show(ANSI.render(log), in: scroll)
            text.layoutManager?.ensureLayout(for: container)
        }
        XCTAssertEqual(edits, 0, "The same log, shown again, edited the text")
    }

    func testASlidingTailWindowIsAnOverlapNotANewText() {
        let old = "line 1\nline 2\nprogress 4"
        // The window moved: line 1 fell off, and the progress line was redrawn.
        let slid = LogTextView.overlap(from: old, to: "line 2\nprogress 100%\nline 3\n")
        XCTAssertEqual(slid?.dropped, 7)
        XCTAssertEqual(slid?.kept, 7)
        // Plain growth keeps everything before the last line, which may still change.
        XCTAssertEqual(LogTextView.overlap(from: "a\nb\n", to: "a\nb\nc\n")?.kept, 2)
        // A cleared log is new text.
        XCTAssertNil(LogTextView.overlap(from: old, to: "Waiting for output…"))
    }

    func testRepetitiveLogsOverlapQuickly() {
        let old = String(repeating: "polling\n", count: 12_000) + "old tail\n"
        let grown = old + String(repeating: "other line\n", count: 4_300)
        let new = String(grown.suffix(98_000))
        let start = Date()
        let result = LogTextView.overlap(from: String(old.suffix(96_000)), to: new)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        // Only what really slid off is dropped, not most of the repeated text.
        XCTAssertNotNil(result)
        XCTAssertLessThan(result?.dropped ?? .max, 49_000)
        if let result {
            let oldText = String(old.suffix(96_000)) as NSString
            XCTAssertEqual(oldText.substring(with: NSRange(location: result.dropped, length: result.kept)),
                           (new as NSString).substring(to: result.kept))
        }
    }

    func testRepeatedLinesKeepTheLongestOverlap() {
        let old = String(repeating: "polling\n", count: 3_000)
        let new = String(repeating: "polling\n", count: 2_995) + "ready\n"
        // The last old line is always redone, so of the 2,999 lines before it, 4 slid off and 2,995 are kept.
        let result = LogTextView.overlap(from: old, to: new)
        XCTAssertEqual(result?.dropped, 4 * 8)
        XCTAssertEqual(result?.kept, 2_995 * 8)
    }

    func testADistinctLineAmongRepeatsKeepsThePlaceAfterALongSlide() {
        func polling(_ n: Int) -> String { String(repeating: "GET /api/health 200\n", count: n) }
        let old = polling(100) + "compiled in 120 ms\n" + polling(500)
        let new = polling(50) + "compiled in 120 ms\n" + polling(550)  // 50 lines slid off.
        let start = Date()
        let result = LogTextView.overlap(from: old, to: new)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        XCTAssertEqual(result?.dropped, 50 * 20)
    }

    func testStartupLinesSlidingOffARepeatedStreamKeepThePlace() {
        let startup = (1...12).map { "startup step \($0)\n" }.joined()
        let health = "GET /api/health 200\n"
        let old = startup + String(repeating: health, count: 500)
        let new = String(repeating: health, count: 600)  // All startup lines left the window.
        let result = LogTextView.overlap(from: old, to: new)
        XCTAssertEqual(result?.dropped, (startup as NSString).length)
        XCTAssertEqual(result?.kept, 499 * 20)
    }

    func testLongestSuffixThatStartsAPattern() {
        func units(_ s: String) -> [UInt16] { Array(s.utf16) }
        XCTAssertEqual(LogTextView.longestSuffixThatStarts(units("abcabc"), units("abcx")), 3)
        XCTAssertEqual(LogTextView.longestSuffixThatStarts(units("xxab"), units("ab")), 2)  // The whole pattern, at the end.
        XCTAssertEqual(LogTextView.longestSuffixThatStarts(units("abxx"), units("ab")), 0)
        XCTAssertEqual(LogTextView.longestSuffixThatStarts(units("aaaa"), units("aaaaaa")), 4)
    }

    @MainActor func testOutputEndingInANewlineHasNoBlankLastLine() {
        XCTAssertEqual(ANSI.render("a\nb\n").string, "a\nb\n")
    }
}
