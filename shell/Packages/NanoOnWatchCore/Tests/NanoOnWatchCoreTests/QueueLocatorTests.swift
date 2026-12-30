import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite struct QueueLocatorTests {
    func key(_ id: String, _ title: String, artist: String = "a-ha", _ duration: TimeInterval? = 200) -> QueueSongKey {
        QueueSongKey(ids: [id], title: title, artist: artist, duration: duration)
    }

    /// Queued under library IDs, reported under a catalog ID: still our queue.
    @Test func aSongReportedUnderAnotherIDIsStillFound() {
        let order = [key("i.1", "Take On Me", 225), key("i.2", "The Living Daylights", 254)]
        #expect(QueueLocator.index(of: key("1440", "Take on Me", 225.4), in: order) == 0)
        #expect(QueueLocator.index(of: key("1441", "The Living Daylights", 254), in: order) == 1)
        // Another recording, or another artist, is another song.
        #expect(QueueLocator.index(of: key("9", "Take On Me", 180), in: order) == nil)
        #expect(QueueLocator.index(of: key("9", "Take On Me", artist: "Weezer", 225), in: order) == nil)
    }

    @Test func aSongQueuedTwiceIsTheOneReached() {
        let order = [key("1", "A"), key("2", "B"), key("1", "A"), key("3", "C")]
        #expect(QueueLocator.index(of: key("1", "A"), in: order, systemIndex: 2) == 2)
        #expect(QueueLocator.index(of: key("1", "A"), in: order, last: 1) == 2)
        #expect(QueueLocator.index(of: key("1", "A"), in: order) == 0)
        // A place that does not fit is not believed.
        #expect(QueueLocator.index(of: key("3", "C"), in: order, systemIndex: 0) == 3)
    }

    @Test func emptyIDsMatchNothing() {
        let a = QueueSongKey(ids: ["", "0"], title: "A", artist: "x"), b = QueueSongKey(ids: ["0"], title: "B", artist: "x")
        #expect(!a.matches(b))
    }

    @Test func songsAreQueuedNextOrLastAndReached() {
        var q = Nano7PlayQueue(items: ["a", "b", "c"], startAt: 0)
        q.enqueue(["x", "y"], next: true)
        q.enqueue(["z"], next: false)
        #expect(q.upcoming(9).map { q.items[$0] } == ["x", "y", "b", "c", "z"])
        let reached = q.jump(toUpcoming: 2)
        #expect(reached && q.current == "b")
        let past = q.jump(toUpcoming: 5)
        #expect(!past)
        // Shuffled, the order is still ours to edit.
        q.setShuffle(true)
        let before = q.upcoming(9)
        q.moveUpcoming(from: [0], to: 2)
        #expect(q.upcoming(9)[1] == before[0])
    }

    @Test func editsUseThePlaceOfTheCopyPlaying() {
        let order = ["a", "b", "a", "c", "d"]
        #expect(UpNextEdit.move(order, at: 2, from: [1], to: 0) == ["a", "b", "a", "d", "c"])
        #expect(UpNextEdit.remove(order, at: 2, offsets: [0]) == ["a", "b", "a", "d"])
        #expect(UpNextEdit.remove(order, at: 2, offsets: [2]) == nil)
    }

    // MARK: A song that changes while an edit is on its way

    @Test func aSongReachedBeforeTheEditArrivesKeepsTheRest() {
        // The next song (b) was removed, and still played.
        #expect(UpNextEdit.follow(["a", "c", "d"], at: 0, reached: "b") == (["a", "b", "c", "d"], 1))
        // The next song was moved to the end: the ones before it are not skipped.
        #expect(UpNextEdit.follow(["a", "c", "d", "b"], at: 0, reached: "b") == (["a", "b", "c", "d"], 1))
        // A step back, and no step.
        #expect(UpNextEdit.follow(["a", "b", "c"], at: 1, reached: "a") == (["a", "b", "c"], 0))
        #expect(UpNextEdit.follow(["a", "b"], at: 0, reached: "a") == (["a", "b"], 0))
    }
}
