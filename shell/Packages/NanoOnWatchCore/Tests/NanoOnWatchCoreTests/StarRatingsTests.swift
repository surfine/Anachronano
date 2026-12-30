import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite struct StarRatingsTests {
    private func song(_ title: String, _ artist: String = "A", id: String = UUID().uuidString) -> MusicEntry {
        MusicEntry(id: id, kind: .song, title: title, artist: artist, isLibrary: true)
    }
    private func at(_ s: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(s)) }

    @Test func sameSongFromAnotherSourceHasTheSameKey() {
        #expect(StarRatings.key(song("Café del Mar", id: "i.1")) == StarRatings.key(song("cafe del mar", "a", id: "99")))
        #expect(StarRatings.key(song("One")) != StarRatings.key(song("One", "B")))
        #expect(StarRatings.key(title: "a", artist: "b").count == 16)
    }

    @Test func newestWinsBothWays() {
        var phone = StarRatings(), watch = StarRatings()
        phone.set(3, for: "k", at: at(10))
        watch.set(5, for: "k", at: at(20))
        watch.set(2, for: "w", at: at(5))
        let first = phone.merge(watch), again = phone.merge(watch), back = watch.merge(phone)
        #expect(first && !again && !back)
        #expect(phone.stars("k") == 5 && phone.stars("w") == 2)
        #expect(phone == watch)
    }

    @Test func clearedStaysCleared() {
        var a = StarRatings(), old = StarRatings()
        old.set(4, for: "k", at: at(1))
        a.merge(old)
        a.set(0, for: "k", at: at(2))
        a.merge(old)
        #expect(a.stars("k") == 0)
        #expect(a.isEmpty)
        #expect(a.stars("never") == nil)
    }

    @Test func sameSecondSettlesOnOne() {
        var a = StarRatings(), b = StarRatings()
        a.set(2, for: "k", at: at(7)); b.set(4, for: "k", at: at(7))
        let a0 = a
        a.merge(b); b.merge(a0)
        #expect(a == b && a.stars("k") == 4)
    }

    @Test func codesShortAndBack() throws {
        var a = StarRatings()
        a.set(9, for: "k", at: at(7))
        let data = try JSONEncoder().encode(a)
        #expect(String(decoding: data, as: UTF8.self) == #"{"k":[5,7]}"#)
        #expect(try JSONDecoder().decode(StarRatings.self, from: data) == a)
        #expect(try JSONDecoder().decode(StarRatings.self, from: Data(#"{"k":[5]}"#.utf8)).marks.isEmpty)
    }

    @Test func listsASongOnce() {
        let songs = [song("One"), song("ONE"), song("Two")]
        #expect(StarRatings.songs(songs, with: 5, rating: { $0.title == "Two" ? 1 : 5 }).map(\.title) == ["One"])
    }
}

@Suite struct WordArrangementTests {
    private let words = ["radio", "music", "podcasts", "settings"]

    @Test func untouchedIsTheDefaultOrder() {
        #expect(WordArrangement().shown(words, keeping: "settings") == words)
    }

    @Test func movesAndHides() {
        var a = WordArrangement()
        a.move(from: 0, to: 3, in: words)
        #expect(a.all(words) == ["music", "podcasts", "radio", "settings"])
        a.move(from: 2, to: 0, in: words)
        #expect(a.all(words) == words)
        a.setHidden("radio", true)
        a.setHidden("settings", true)
        #expect(a.shown(words, keeping: "settings") == ["music", "podcasts", "settings"])
        a.move(from: 9, to: 0, in: words)
        #expect(a.all(words) == words)
    }

    @Test func aNewWordFollowsItsNeighbour() {
        let old = WordArrangement(order: ["settings", "podcasts", "gone", "music", "radio"])
        #expect(old.all(["radio", "music", "memos", "podcasts", "settings"]) == ["settings", "podcasts", "music", "memos", "radio"])
        #expect(WordArrangement(order: ["music"]).all(["new", "music"]) == ["new", "music"])
    }
}
