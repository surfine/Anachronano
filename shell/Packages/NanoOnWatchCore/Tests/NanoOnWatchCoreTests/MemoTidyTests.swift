import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Memo tidy")
struct MemoTidyTests {
    @Test func lightTakesOutOnlySounds() {
        #expect(MemoTidy.light("Um, I I think the the summer umbrella is, uh, fine.") == "I think the summer umbrella is, fine.")
        #expect(MemoTidy.light("嗯，我我覺得藍的那張先留著。") == "我覺得藍的那張先留著。")
        // Doubled on purpose, or only looks like a sound.
        #expect(MemoTidy.light("It was very very good, no no doubt.") == "It was very very good, no no doubt.")
        #expect(MemoTidy.light("他他媽的額度") == "他媽的額度")
        #expect(MemoTidy.light("天天看看這本書") == "天天看看這本書")
    }

    @Test func aCorrectionIsAccepted() {
        let said = "Let's meet at 3, um, actually make it 4, and bring bring the the blue cover for Lin"
        #expect(MemoTidy.accepts("Let's meet at 4, and bring the blue cover for Lin.", for: said))
        #expect(MemoTidy.accepts("記得星期五之前把封面的顏色定下來。", for: "嗯記得那個記得星期五之前把封面的顏色定下來"))
        // The other script is the same word.
        #expect(MemoTidy.accepts("记得把封面的颜色定下来。", for: "記得把封面的顏色定下來"))
    }

    @Test func whatWasNotSaidIsRefused() {
        let said = "Let's meet at 3 and bring the blue cover for Lin please"
        #expect(!MemoTidy.accepts("Let's meet at 5 and bring the blue cover for Lin please", for: said))
        #expect(!MemoTidy.accepts("Sure! Here is a summary: the speaker plans a meeting with Lin.", for: said))
        #expect(!MemoTidy.accepts("Meeting.", for: said))
        #expect(!MemoTidy.accepts("", for: said))
        #expect(!MemoTidy.accepts("Treffen wir uns um 3 und bring das blaue Cover für Lin mit", for: said))
    }

    @Test func piecesKeepEveryLine() {
        let lines = (0..<60).map { "line number \($0) of a long memo" }
        let pieces = MemoTidy.pieces(lines, limit: 300)
        #expect(pieces.count > 1)
        #expect(pieces.allSatisfy { $0.count <= 340 })
        #expect(pieces.joined(separator: " ") == lines.joined(separator: " "))
        #expect(MemoTidy.pieces(["記得星期五", "把顏色定下來"]) == ["記得星期五把顏色定下來"])
    }

    @Test func titleIsTheFirstSentence() {
        #expect(MemoTidy.title("Call Lin at 4. Bring the cover.") == "Call Lin at 4")
        #expect(MemoTidy.title("- milk\n- eggs") == "milk")
        #expect(MemoTidy.title("記得星期五定顏色。藍的先留著。") == "記得星期五定顏色")
        #expect(MemoTidy.title(String(repeating: "word ", count: 40)).count <= 61)
    }

    @Test func aNoteForTheWatchIsShort() {
        #expect(MemoNote(id: "a", date: .now, text: String(repeating: "字", count: 2_000)).text.count == MemoNote.limit + 1)
    }
}
