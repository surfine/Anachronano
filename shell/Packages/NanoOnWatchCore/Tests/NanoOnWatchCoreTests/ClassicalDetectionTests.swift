import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Classical detection (serif face)")
struct ClassicalDetectionTests {
    @Test("A pop song stays in the sans face")
    func popSong() {
        let info = NowPlayingInfo(title: "Open Door", artist: "Maple Avenue", composer: "Ada Lin",
                                  genreNames: ["Indie", "Music"])
        #expect(!info.isClassical)
    }

    @Test("A film score is not classical, even with a composer")
    func filmScore() {
        let info = NowPlayingInfo(title: "Hedwig's Theme", artist: "John Williams", composer: "John Williams",
                                  genreNames: ["Soundtrack", "Music"])
        #expect(!info.isClassical)
    }

    @Test("Classical Crossover alone is not classical")
    func crossover() {
        let info = NowPlayingInfo(title: "Thunderstruck", artist: "2CELLOS",
                                  genreNames: ["Classical Crossover", "Music"])
        #expect(!info.isClassical)
    }

    @Test("A crossover recording of a work MusicKit names is classical")
    func crossoverWithWork() {
        let info = NowPlayingInfo(title: "Cello Suite No. 1 in G Major, BWV 1007: I. Prélude", artist: "2CELLOS",
                                  workName: "Cello Suite No. 1 in G Major, BWV 1007",
                                  genreNames: ["Classical Crossover"])
        #expect(info.isClassical)
    }

    @Test("MusicKit's work name alone is enough")
    func workName() {
        let info = NowPlayingInfo(title: "Allegretto", workName: "Symphony No. 7 in A Major, Op. 92")
        #expect(info.isClassical)
    }

    @Test("The title parser needs a composer as well")
    func titleParser() {
        let title = "Symphony No. 5 in C Minor, Op. 67: I. Allegro con brio"
        #expect(NowPlayingInfo(title: title, composer: "Ludwig van Beethoven").isClassical)
        #expect(!NowPlayingInfo(title: title).isClassical)
        #expect(!NowPlayingInfo(title: "Intro: Hello", composer: "Ada Lin").isClassical)
    }

    @Test("The Classical genre in any shipped language, any case")
    func genres() {
        for genre in ["Classical", "classical", "Opera", "古典音樂", "古典音乐", "クラシック", "Klassik", "Clásica"] {
            #expect(NowPlayingInfo(title: "Track 1", genreNames: [genre]).isClassical, "\(genre)")
        }
        #expect(MusicEntry(id: "1", kind: .song, title: "Nessun dorma", isLibrary: true, genre: "Opera").isClassical)
        #expect(!MusicEntry(id: "2", kind: .song, title: "Halo", isLibrary: true, genre: "Pop").isClassical)
    }

    @Test("Rewriting for small surfaces keeps a parsed work classical")
    func compactKeepsClassical() {
        let info = NowPlayingInfo(title: "Symphony No. 5 in C Minor, Op. 67: I. Allegro con brio",
                                  composer: "Ludwig van Beethoven")
        let compact = info.compactClassical
        #expect(compact.title == "Symphony No. 5 in C Minor, Op. 67")
        #expect(compact.isClassical)
    }

    @Test("Widget and watch payloads carry it; older payloads read as not classical")
    func payloads() throws {
        let info = NowPlayingInfo(title: "Allegretto", workName: "Symphony No. 7 in A Major, Op. 92")
        let snap = Nano7NowPlayingSnapshot(nowPlaying: info, hasEmbeddedArtwork: false, at: Date(timeIntervalSince1970: 0))
        #expect(snap.isClassical == true)
        let pop = Nano7NowPlayingSnapshot(nowPlaying: NowPlayingInfo(title: "Halo"), hasEmbeddedArtwork: false,
                                          at: Date(timeIntervalSince1970: 0))
        #expect(pop.isClassical == nil)
        #expect(!snap.sameDisplay(as: Nano7NowPlayingSnapshot(title: snap.title, artist: snap.artist, album: snap.album,
                                                              updatedAt: snap.updatedAt)))

        let old = #"{"title":"A","artist":"","album":"","isPlaying":true,"hasEmbeddedArtwork":false,"updatedAt":"1970-01-01T00:00:00Z"}"#
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        #expect(try d.decode(Nano7NowPlayingSnapshot.self, from: Data(old.utf8)).isClassical == nil)

        let state = WatchRemoteState(title: "Op. 92", isClassical: true)
        let back = try JSONDecoder().decode(WatchRemoteState.self, from: JSONEncoder().encode(state))
        #expect(back.isClassical)
        let oldState = #"{"title":"A","artist":"","album":"","duration":1,"elapsed":0,"isPlaying":false,"volume":1}"#
        #expect(try !JSONDecoder().decode(WatchRemoteState.self, from: Data(oldState.utf8)).isClassical)
    }
}
