import Testing
@testable import NanoOnWatchCore

@Suite("Nano7PlayQueue.upcoming")
struct Nano7PlayQueueUpcomingTests {
    let items = ["a", "b", "c", "d"]

    @Test func listsWhatFollowsAndStopsAtTheEnd() {
        let q = Nano7PlayQueue(items: items, startAt: 1)
        #expect(q.upcoming(2) == [2, 3])
        #expect(q.upcoming(5) == [2, 3])
    }

    @Test func lastSongHasNothingNextWithoutRepeat() {
        let q = Nano7PlayQueue(items: items, startAt: 3)
        #expect(q.upcoming(3).isEmpty)
    }

    @Test func repeatAllWrapsButNeverListsTheCurrentSong() {
        var q = Nano7PlayQueue(items: items, startAt: 2)
        q.repeatMode = .all
        #expect(q.upcoming(3) == [3, 0, 1])
        #expect(q.upcoming(10) == [3, 0, 1])
    }

    @Test func repeatOneStillShowsWhatSkipWouldPlay() {
        var q = Nano7PlayQueue(items: items, startAt: 0)
        q.repeatMode = .one
        #expect(q.upcoming(2) == [1, 2])
    }

    @Test func followsShuffledOrder() {
        var q = Nano7PlayQueue(items: items, startAt: 0)
        var rng = UpcomingTestRNG(seed: 7)
        q.setShuffle(true, using: &rng)
        #expect(q.upcoming(3) == Array(q.order.dropFirst()))
    }

    @Test func emptyAndZeroLimit() {
        #expect(Nano7PlayQueue(items: [], startAt: 0).upcoming(3).isEmpty)
        #expect(Nano7PlayQueue(items: items, startAt: 0).upcoming(0).isEmpty)
    }
}

private struct UpcomingTestRNG: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
