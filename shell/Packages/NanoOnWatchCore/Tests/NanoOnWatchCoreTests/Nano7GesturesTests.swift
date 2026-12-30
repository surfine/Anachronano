import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("nano 7 previous button")
struct Nano7PreviousButtonTests {
    @Test("Guide: one tap restarts a song that has played; a tap right after goes to the previous song")
    func restartThenPrevious() {
        #expect(Nano7PreviousButton.action(elapsed: 42) == .restart)
        #expect(Nano7PreviousButton.action(elapsed: 3.5) == .restart)
        // After the restart the song is near 0: the second tap is "previous".
        #expect(Nano7PreviousButton.action(elapsed: 0.4) == .previous)
        #expect(Nano7PreviousButton.action(elapsed: 3) == .previous)
    }
}

@Suite("nano 7 hold to scan")
struct Nano7ScanTests {
    @Test("A quick release is a tap and never seeks")
    func tap() {
        let s = Nano7Scan(direction: .forward, startPosition: 30, duration: 200, pressedAt: 10)
        #expect(s.position(at: 10.3) == nil)
        #expect(s.releaseIsTap(at: 10.4))
        #expect(!s.releaseIsTap(at: 10.6))
    }

    @Test("Forward scan moves ahead, slow first then fast, and stops at the end")
    func forward() {
        let s = Nano7Scan(direction: .forward, startPosition: 30, duration: 200, pressedAt: 0)
        #expect(s.position(at: 0.5) == 30)
        #expect(s.position(at: 1.5) == 34)            // 1 s × 4
        #expect(s.position(at: 4.5) == 54)            // 30 + 3 s × 4 + 1 s × 12
        #expect(s.position(at: 100) == 200)
    }

    @Test("Rewind moves back and stops at 0")
    func backward() {
        let s = Nano7Scan(direction: .backward, startPosition: 10, duration: 200, pressedAt: 0)
        #expect(s.position(at: 1.5) == 6)
        #expect(s.position(at: 4) == 0)
    }
}

@Suite("nano 7 track position scrubbing")
struct Nano7ScrubberTests {
    @Test("Touching the control does not jump: the playhead moves with the finger")
    func relative() {
        var s = Nano7Scrubber(value: 60, duration: 140, trackWidth: 140, startX: 120)
        #expect(s.value == 60)
        #expect(s.move(x: 130, below: 0) == 70)   // 10 px of 140 on a 140 s song
        #expect(s.move(x: 120, below: 0) == 60)
    }

    @Test("Farther below the control, smaller increments")
    func slower() {
        #expect(Nano7Scrubber.rate(below: -10) == 1)
        #expect(Nano7Scrubber.rate(below: 10) == 1)
        #expect(Nano7Scrubber.rate(below: 60) == 0.5)
        #expect(Nano7Scrubber.rate(below: 120) == 0.25)
        #expect(Nano7Scrubber.rate(below: 400) == 0.1)
        var s = Nano7Scrubber(value: 60, duration: 140, trackWidth: 140, startX: 100)
        #expect(s.move(x: 110, below: 60) == 65)
        // Back up to the control: full rate again, from where it is (no jump).
        #expect(s.move(x: 120, below: 0) == 75)
    }

    @Test("Clamped to the song")
    func clamp() {
        var s = Nano7Scrubber(value: 5, duration: 100, trackWidth: 140, startX: 100)
        #expect(s.move(x: 0, below: 0) == 0)
        #expect(s.move(x: 400, below: 0) == 100)
    }
}

@Suite("nano 7 index list")
struct Nano7SectionIndexTests {
    @Test("Letters A–Z then #; accents fold; digits and other scripts are #")
    func keys() {
        #expect(Nano7SectionIndex.letters.count == 27)
        #expect(Nano7SectionIndex.letters.first == "A")
        #expect(Nano7SectionIndex.letters.last == "#")
        #expect(Nano7SectionIndex.key(for: "abba") == "A")
        #expect(Nano7SectionIndex.key(for: "Édith") == "E")
        #expect(Nano7SectionIndex.key(for: "99 Problems") == "#")
        #expect(Nano7SectionIndex.key(for: "周杰倫") == "#")
        #expect(Nano7SectionIndex.key(for: "") == "#")
    }

    @Test("Finger position maps to letters across the whole index")
    func letterAtY() {
        #expect(Nano7SectionIndex.letter(atY: 0, height: 270) == "A")
        #expect(Nano7SectionIndex.letter(atY: 15, height: 270) == "B")
        #expect(Nano7SectionIndex.letter(atY: 269, height: 270) == "#")
        #expect(Nano7SectionIndex.letter(atY: -40, height: 270) == "A")
        #expect(Nano7SectionIndex.letter(atY: 900, height: 270) == "#")
    }

    @Test("Jumps to the letter's first row, else the next letter's, else the last before it")
    func rows() {
        let titles = ["1999", "Abba", "Adele", "Coldplay", "Muse", "Muse 2", "周杰倫"]
        #expect(Nano7SectionIndex.row(for: "A", titles: titles) == 1)
        #expect(Nano7SectionIndex.row(for: "M", titles: titles) == 4)
        #expect(Nano7SectionIndex.row(for: "B", titles: titles) == 3)   // no B: Coldplay
        #expect(Nano7SectionIndex.row(for: "#", titles: titles) == 0)
        #expect(Nano7SectionIndex.row(for: "Z", titles: ["Abba", "Muse"]) == 1)
        #expect(Nano7SectionIndex.row(for: "A", titles: []) == nil)
    }

    @Test("Short lists have no index")
    func minimum() {
        #expect(!Nano7SectionIndex.shows(rowCount: 19))
        #expect(Nano7SectionIndex.shows(rowCount: 20))
    }
}

@Suite("nano 7 title scroll")
struct Nano7MarqueeTests {
    @Test("A light leftward swipe scrolls; rightward (swipe back) and vertical do not")
    func swipe() {
        #expect(Nano7Marquee.isLightSwipe(dx: -20, dy: 3))
        #expect(!Nano7Marquee.isLightSwipe(dx: -8, dy: 0))
        #expect(!Nano7Marquee.isLightSwipe(dx: 40, dy: 0))
        #expect(!Nano7Marquee.isLightSwipe(dx: -20, dy: 30))
    }

    @Test("Only text wider than its box moves, by its width plus the gap")
    func travel() {
        #expect(Nano7Marquee.travel(textWidth: 150, boxWidth: 200, gap: 24) == 0)
        #expect(Nano7Marquee.travel(textWidth: 280, boxWidth: 200, gap: 24) == 304)
        // 1 px per frame at 60 Hz.
        #expect(Nano7Marquee.speed == 60)
        #expect(Nano7Marquee.duration(travel: 120) == 2)
        #expect(Nano7Marquee.startDelay == 0.017)
    }
}
