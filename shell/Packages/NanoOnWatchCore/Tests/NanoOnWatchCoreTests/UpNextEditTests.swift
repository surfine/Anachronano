import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite struct UpNextEditTests {
    let order = ["a", "b", "c", "d", "e", "f", "g"]

    @Test func movesOnlyAfterTheCurrentSong() {
        // Current "b"; upcoming c d e f g. Fifth upcoming (g) to the front.
        #expect(UpNextEdit.move(order, current: "b", from: [4], to: 0) == ["a", "b", "g", "c", "d", "e", "f"])
        // First upcoming (c) to after e, as a list's move gives it (to: 3).
        #expect(UpNextEdit.move(order, current: "b", from: [0], to: 3) == ["a", "b", "d", "e", "c", "f", "g"])
        // To the end.
        #expect(UpNextEdit.move(order, current: "b", from: [1], to: 5) == ["a", "b", "c", "e", "f", "g", "d"])
    }

    @Test func removesUpcomingSongs() {
        #expect(UpNextEdit.remove(order, current: "b", at: [0]) == ["a", "b", "d", "e", "f", "g"])
        #expect(UpNextEdit.remove(order, current: "b", at: [0, 1, 2]) == ["a", "b", "f", "g"])
        #expect(UpNextEdit.upcoming(order, current: "e") == ["f", "g"])
    }

    @Test func refusesWhatItCannotPlace() {
        #expect(UpNextEdit.move(order, current: "x", from: [0], to: 1) == nil)
        #expect(UpNextEdit.remove(order, current: "f", at: [3]) == nil)
        #expect(UpNextEdit.move(order, current: "f", from: [0], to: 5) == nil)
    }

    @Test func playQueueReplacesWhatComesNext() {
        var q = Nano7PlayQueue(items: ["a", "b", "c", "d"], startAt: 1)
        q.replaceUpcoming([3, 2, 1])  // 1 is the current song: dropped
        #expect(q.upcoming(10) == [3, 2])
        #expect(q.current == "b")
        let moved = q.skipForward()
        #expect(moved)
        #expect(q.current == "d")
    }
}
