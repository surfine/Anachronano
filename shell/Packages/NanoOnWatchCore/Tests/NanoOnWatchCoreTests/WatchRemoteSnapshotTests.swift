import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Watch remote snapshot and transcript")
struct WatchRemoteSnapshotTests {
    @Test("New ClioPod commands round-trip through the dictionary")
    func newCommands() throws {
        let commands: [WatchRemoteCommand] = [
            .requestCatalog,
            .searchAppleMusic(query: "lofi"),
            .subscribePodcast(feedURL: "https://example.com/feed.rss", subscribe: true),
            .requestPhotos,
            .requestPhotoPreview(id: "photo-1"),
            .photoFavorite(id: "photo-1", on: true),
            .photoMark(id: "photo-2", marked: true),
            .requestVideos,
            .playVideo(id: "video:abc"),
            .requestVideoTransfer(id: "video:abc"),
        ]
        for command in commands {
            let wire = try WatchRemoteCodec.dictionary(for: .command(command))
            #expect(try WatchRemoteCodec.message(from: wire) == .command(command))
        }
    }

    @Test("The application-context snapshot is JSON and its light copy drops large payloads")
    func snapshot() throws {
        let transcript = WatchRemoteTranscript(episodeID: "ep1",
                                               cues: [PodcastCue(start: 0, end: 2, text: "Hello"),
                                                      PodcastCue(start: 2, end: 4, text: "World")],
                                               translations: [0: "你好"])
        let state = WatchRemoteState(title: "Episode", artist: "Show", album: "",
                                     duration: 60, elapsed: 12, isPlaying: true, volume: 0.5,
                                     artworkJPEG: Data([1, 2, 3]), lyrics: TimedLyrics(lines: [.init(time: 1, text: "la")]),
                                     isPodcast: true, upNext: [WatchUpNextItem(id: "1", title: "Next", artist: "")],
                                     transcript: transcript)
        let snapshot = WatchRemoteSnapshot(state: state, capturedAt: Date(timeIntervalSince1970: 1000))
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(WatchRemoteSnapshot.self, from: data)
        #expect(decoded == snapshot)
        #expect(decoded.sourceKind == .podcast)

        let light = WatchRemoteSnapshot.light(state)
        #expect(light.transcript == nil)
        #expect(light.lyrics == nil)
        #expect(light.upNext == nil)
        #expect(light.artworkJPEG == Data([1, 2, 3]))
        #expect(light.title == "Episode")
        #expect(WatchRemoteSnapshot(state: light).sourceKind == .podcast)
    }

    @Test("A state encoded before transcripts existed still decodes")
    func legacyState() throws {
        let state = WatchRemoteState(title: "Song", artist: "Artist", album: "Album",
                                     duration: 100, elapsed: 3, isPlaying: false, volume: 1)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        object["transcript"] = nil
        let old = try JSONDecoder().decode(WatchRemoteState.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.transcript == nil)
        #expect(old.title == "Song")
    }

    @Test("Transcript timed lines line up with the cue starts")
    func transcriptLines() {
        let cues = [PodcastCue(start: 0, end: 2, text: "One"), PodcastCue(start: 2.5, end: 5, text: "Two")]
        let transcript = WatchRemoteTranscript(cues: cues)
        let lyrics = transcript.timedLyrics
        #expect(lyrics.isSynced)
        #expect(lyrics.lines.map(\.text) == ["One", "Two"])
        #expect(lyrics.lines.map(\.time) == [0, 2.5])
    }

    @Test("Apple Music catalog carries grouping fields and derives genres and composers")
    func catalogGrouping() {
        let entry = MusicEntry(id: "s1", kind: .song, title: "T", artist: "A", album: "L",
                               durationMs: 1000, trackNumber: 2, isLibrary: true,
                               genre: "Jazz", composer: "C", discNumber: 1)
        let catalog = AppleMusicCatalog.make(account: .device, library: [entry], playlists: [])
        #expect(catalog.songs.first?.genre == "Jazz")
        #expect(catalog.songs.first?.composer == "C")
        let track = catalog.musicLibrary().tracks.first
        #expect(track?.genre == "Jazz")
        #expect(track?.composer == "C")
        #expect(track?.trackNumber == 2)
    }
}
