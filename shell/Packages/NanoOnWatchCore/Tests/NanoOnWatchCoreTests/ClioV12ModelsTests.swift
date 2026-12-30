import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Clio 1.2 Mother's Day models")
struct ClioV12ModelsTests {
    @Test("Dedicated clip enforces sequential playback and never expires")
    func dedicatedClipSeparation() {
        let vocalOnly = ClioDedicatedClip(
            vocalFilename: "v1.m4a",
            durationSeconds: 8.5,
            lyricLine: "晚風輕輕吹",
            sender: "Aaron",
            note: "  給你聽這句  "
        )
        #expect(vocalOnly.playbackSequence == [.vocalFirst])
        #expect(vocalOnly.expires == false)
        #expect(vocalOnly.note == "給你聽這句")

        let withOriginal = ClioDedicatedClip(
            vocalFilename: "v2.m4a",
            durationSeconds: 10.0,
            lyricLine: "晚風輕輕吹",
            originalSongID: "123456",
            originalSongTitle: "Evening",
            originalStartSeconds: -3.0
        )
        #expect(withOriginal.playbackSequence == [.vocalFirst, .thenOriginal])
        #expect(withOriginal.originalStartSeconds == 0)
    }

    @Test("Booklet dedication trims whitespace and clamps length")
    func dedicationValidation() {
        let empty = ClioDedication(albumKey: "a1", message: "   ")
        #expect(empty.isEmpty)

        let long = String(repeating: "心", count: 120)
        let d = ClioDedication(albumKey: "a1", message: long, sender: "  Mom ")
        #expect(d.message.count == ClioDedication.messageLimit)
        #expect(d.sender == "Mom")
    }
}
