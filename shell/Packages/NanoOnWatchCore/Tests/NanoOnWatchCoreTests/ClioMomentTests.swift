import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Moments")
struct ClioMomentTests {
    let created = Date(timeIntervalSince1970: 1_797_000_000)

    @Test func fieldIsSoundscapesChart() {
        #expect(ClioField.cells.count == 7)
        #expect(ClioField.cells.allSatisfy { $0.count == 7 })
        #expect(Set(ClioField.cells.joined()).count == 49)
        // Soundscape's six presets are landmarks on the chart.
        #expect(ClioField.Cell(row: 0, col: 4).key == "pulse")
        #expect(ClioField.Cell(row: 3, col: 3).key == "standard")
        #expect(ClioField.Cell(row: 5, col: 1).key == "cold_mist")
        #expect(ClioField.Cell(row: 6, col: 0).key == "frost")
    }

    @Test func presetLightsLandOnTheirCells() {
        let named = Dictionary(uniqueKeysWithValues: ClioLightName.allCases.map {
            ($0, ClioField.cell(for: $0.palette).key)
        })
        #expect(named[.dawn] == "ice_lake")
        #expect(named[.night] == "indigo")
        #expect(named[.mist] == "slate")
        #expect(named[.noon] == "rust")
    }

    @Test func coldIsLeftWarmIsRightGreyIsMiddle() throws {
        let blue = ClioField.cell(for: try #require(ClioRGB(hex: "#2a6fd6")))
        let orange = ClioField.cell(for: try #require(ClioRGB(hex: "#ff8c1a")))
        let grey = ClioField.cell(for: try #require(ClioRGB(hex: "#808080")))
        let paper = ClioField.cell(for: try #require(ClioRGB(hex: "#f2f2f2")))
        #expect(blue.col <= 1)
        #expect(orange.col >= 5)
        #expect(grey.col == 3)
        #expect(paper.row == 6)
        #expect(grey.row > blue.row)
    }

    @Test func cellClampsToTheChart() {
        #expect(ClioField.Cell(row: -3, col: 12) == ClioField.Cell(row: 0, col: 6))
    }

    @Test func dayParts() {
        #expect(ClioDayPart(hour: 6) == .earlyMorning)
        #expect(ClioDayPart(hour: 12) == .midday)
        #expect(ClioDayPart(hour: 15) == .afternoon)
        #expect(ClioDayPart(hour: 21) == .night)
        #expect(ClioDayPart(hour: 2) == .lateNight)
        #expect(ClioDayPart(hour: 23) == .lateNight)
    }

    private func moment(_ i: Int) -> ClioMoment {
        ClioMoment(id: "m\(i)", created: created.addingTimeInterval(Double(i)),
                   pass: PassPayload(kind: .song, id: "s\(i)", title: "Song \(i)", sent: created),
                   light: ClioLightName.dawn.palette)
    }

    @Test func boxKeepsNewestFirstAndDropsTheOldestPastTheLimit() {
        var box = MomentBox()
        for i in 0..<(MomentBox.limit + 3) { box.add(moment(i)) }
        #expect(box.moments.count == MomentBox.limit)
        #expect(box.moments.first?.id == "m\(MomentBox.limit + 2)")
        #expect(!box.moments.contains { $0.id == "m0" })
    }

    @Test func sentenceIsTrimmedClippedAndClearedWhenEmpty() {
        var box = MomentBox(moments: [moment(1)])
        box.setSentence("  " + String(repeating: "冰", count: 80) + "  ", id: "m1")
        #expect(box.moments[0].sentence?.count == ClioMoment.sentenceLimit)
        box.setSentence("   ", id: "m1")
        #expect(box.moments[0].sentence == nil)
    }

    @Test func momentRoundTripsAndKeepsItsLight() throws {
        let m = ClioMoment(id: "x", created: created,
                           pass: PassPayload(kind: .song, id: "i.abc", title: "Open Door", subtitle: "Maple Avenue",
                                             start: 61, lyric: "come back different, anyway", sent: created),
                           entry: MusicEntry(id: "i.abc", kind: .song, title: "Open Door", artist: "Maple Avenue",
                                             album: "Morning Rooms", isLibrary: true),
                           light: ClioLightName.night.palette, sentence: "the bus home")
        let back = try JSONDecoder().decode(ClioMoment.self, from: JSONEncoder().encode(m))
        #expect(back == m)
        #expect(back.palette == ClioLightName.night.palette)
        #expect(back.cell.key == "indigo")
    }

    @Test func startsAtTheLineBeingSungWhenItBeganRecently() {
        let lyrics = TimedLyrics(lines: [
            .init(time: 10, text: "lines in pencil, then we go"),
            .init(time: 20, text: ""),
            .init(time: 40, text: "leave the room and let it stay"),
        ])
        let a = ClioMomentStart.start(elapsed: 45.6, lyrics: lyrics)
        #expect(a.start == 40)
        #expect(a.lyric == "leave the room and let it stay")
        // An instrumental break: no line, the second itself.
        let b = ClioMomentStart.start(elapsed: 25.4, lyrics: lyrics)
        #expect(b.start == 25)
        #expect(b.lyric == nil)
        // The line began long ago: keep the second, still name the line.
        let c = ClioMomentStart.start(elapsed: 70.2, lyrics: lyrics)
        #expect(c.start == 70)
        #expect(c.lyric == "leave the room and let it stay")
        #expect(ClioMomentStart.start(elapsed: 12.9, lyrics: nil).start == 12)
    }

    @Test func watchCommandsRoundTrip() throws {
        let request = WatchMomentRequest(title: "Open Door", artist: "Maple Avenue", album: "Morning Rooms",
                                         elapsed: 61.2, lyric: "a line", lyricTime: 60)
        for command in [WatchRemoteCommand.saveMoment, .saveWatchMoment(request)] {
            let data = try JSONEncoder().encode(WatchRemoteMessage.command(command))
            let back = try JSONDecoder().decode(WatchRemoteMessage.self, from: data)
            #expect(back == .command(command))
            #expect(WatchRemoteMapping.remoteCommand(for: command) == nil)
        }
    }
}
