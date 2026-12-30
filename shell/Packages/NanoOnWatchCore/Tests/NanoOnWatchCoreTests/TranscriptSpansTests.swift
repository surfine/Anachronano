import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite struct TranscriptSpansTests {
    private func lines(_ from: Double, _ to: Double, _ word: String = "a") -> [PodcastCue] {
        stride(from: from, to: to, by: 5).map { PodcastCue(start: $0, end: $0 + 5, text: "\(word)\(Int($0))") }
    }

    @Test func goesOnFromTheLastLine() {
        var t = TranscriptSpans()
        #expect(t.resumePoint(at: 0, ahead: 300) == 0)
        t.put(lines(0, 600), from: 0, to: 600)
        #expect(t.resumePoint(at: 100, ahead: 300) == nil)
        #expect(t.resumePoint(at: 400, ahead: 300) == 595)
        // Heard again from its start, the last line is there once.
        t.put(lines(595, 900, "b"), from: 595, to: 900)
        #expect(t.spans.count == 1)
        #expect(t.cues.count == 180)
        #expect(t.cues[119].text == "b595")
        #expect(t.cues.map(\.start) == t.cues.map(\.start).sorted())
    }

    @Test func aJumpLeavesAGapThatCanBeFilled() {
        var t = TranscriptSpans()
        t.put(lines(0, 100), from: 0, to: 100)
        #expect(t.resumePoint(at: 2000, ahead: 300) == 1997)
        t.put(lines(2000, 2300), from: 1997, to: 2300)
        #expect(t.spans.count == 2)
        #expect(t.covered(from: 50) == 100)
        #expect(t.covered(from: 500) == nil)
        #expect(t.nextStart(after: 500) == 1997)
        t.put(lines(100, 1995), from: 100, to: 1997)
        #expect(t.spans.count == 1)
        #expect(t.covered(from: 0) == 2300)
        #expect(Set(t.cues.map(\.start)).count == t.cues.count)
    }

    @Test func theEndNeedsNoMore() {
        var t = TranscriptSpans()
        t.put(lines(0, 100), from: 0, to: 100, atEnd: true)
        #expect(t.resumePoint(at: 90, ahead: 300) == nil)
        #expect(TranscriptSpans(whole: lines(0, 50)).resumePoint(at: 4000, ahead: 300) == nil)
    }
}

@Suite struct MP3MapTests {
    /// 128 kbps, 44.1 kHz frames; every other one a byte longer.
    private func file(tag: Int = 0, frames: Int, rates: [UInt8] = [0x90]) -> Data {
        var d = Data()
        if tag > 0 {
            d += [0x49, 0x44, 0x33, 4, 0, 0, UInt8(tag >> 21 & 127), UInt8(tag >> 14 & 127), UInt8(tag >> 7 & 127), UInt8(tag & 127)]
            d += Data(repeating: 0xFF, count: tag)
        }
        for i in 0..<frames {
            let b = rates[i % rates.count] | (i % 2 == 0 ? 0 : 2)
            let head: [UInt8] = [0xFF, 0xFB, b, 0x44]
            d += head + Data(repeating: 0x55, count: MP3Map.frame(head, 0)!.length - 4)
        }
        return d
    }

    @Test func aTimeHasItsPlace() throws {
        let data = file(tag: 3000, frames: 400)
        let map = try #require(MP3Map(head: data))
        #expect(map.audioStart == 3010)
        #expect(map.bytesPerSecond == 16_000)
        let from = try #require(map.offset(of: 5))
        #expect(from == 3010 + 80_000)
        let frame = try #require(map.frameStart(in: data[from...]))
        #expect(frame < 418)
        #expect(MP3Map.frame([UInt8](data), from + frame) != nil)
        #expect(abs(try #require(map.seconds(at: from + frame)) - 5) < 0.03)
    }

    @Test func aChangingBitRateHasNone() throws {
        #expect(try #require(MP3Map(head: file(frames: 100, rates: [0x90, 0xA0]))).bytesPerSecond == nil)
        #expect(MP3Map(head: Data("RIFF....WAVE".utf8)) == nil)
    }
}
