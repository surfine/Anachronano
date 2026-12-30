import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite struct ClioMomentPickTests {
    private func day(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 21) -> Date {
        var c = DateComponents()
        (c.year, c.month, c.day, c.hour) = (y, m, d, h)
        c.timeZone = ClioSolarTerm.taiwanTimeZone
        return Calendar(identifier: .gregorian).date(from: c)!
    }

    private func moment(_ id: String, _ date: Date) -> ClioMomentDigest {
        ClioMomentDigest(id: id, created: date, line: nil, title: id, artist: "", artwork: nil, light: [])
    }

    /// Every day of the year agrees with the calendar's own term days.
    @Test func seasonFollowsTheCalendar() {
        var expected = ClioMomentPick.season(of: day(2025, 12, 31))
        #expect(expected == .dongzhi)
        for offset in 0..<365 {
            let date = day(2026, 1, 1, 0).addingTimeInterval(Double(offset) * 86_400)
            if let term = ClioSolarTerm.term(on: date) { expected = term }
            #expect(ClioMomentPick.season(of: date) == expected, "\(date)")
        }
    }

    @Test func sameTermLastYearComesFirst() {
        let list = [moment("yesterday", day(2026, 12, 21)), moment("summer", day(2026, 7, 1)),
                    moment("last", day(2025, 12, 23)), moment("older", day(2024, 12, 22))]
        #expect(ClioMomentPick.pick(from: list, on: day(2026, 12, 22), limit: 3).map(\.id) == ["last", "older", "yesterday"])
        #expect(ClioMomentPick.pick(from: list, on: day(2026, 10, 1)).map(\.id) == ["summer"])
    }

    @Test func thisYearIsNotAnAnniversaryAndNothingComesFromTheFuture() {
        let list = [moment("now", day(2026, 12, 22, 9)), moment("later", day(2026, 12, 25))]
        #expect(!ClioMomentPick.isAnniversary(list[0].created, on: day(2026, 12, 22)))
        #expect(ClioMomentPick.pick(from: list, on: day(2026, 12, 22), limit: 3).map(\.id) == ["now"])
        #expect(ClioMomentPick.pick(from: [], on: day(2026, 12, 22)).isEmpty)
    }

    @Test func movementSegments() {
        #expect(Nano7Movement(number: 2, count: 4).segments?.playing == 1)
        #expect(Nano7Movement(number: 2, count: 1).segments == nil)
        #expect(Nano7Movement(number: 5, count: 4).segments == nil)
        #expect(Nano7Movement(number: 2).segments == nil)
    }
}
