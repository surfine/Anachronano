import Foundation
import Testing
@testable import NanoOnWatchCore

private func allow(_ t: inout WatchRemoteThrottle, _ state: WatchRemoteState?, at now: TimeInterval, force: Bool = false) -> Bool {
    t.allow(state, at: now, force: force)
}

@Suite("Watch remote protocol")
struct WatchRemoteCodecTests {
    @Test("Every command, state and active message round-trips through a dictionary")
    func roundTrip() throws {
        let state = WatchRemoteState(title: "Song", artist: "Artist", album: "Album",
                                     duration: 200, elapsed: 42.5, isPlaying: true, volume: 0.75,
                                     artworkJPEG: Data([0xFF, 0xD8, 0x01, 0x02]))
        let messages: [WatchRemoteMessage] = [
            .command(.play), .command(.pause), .command(.togglePlayPause),
            .command(.nextTrack), .command(.previousTrack),
            .command(.setVolume(0.25)), .command(.requestState),
            .state(state), .state(WatchRemoteState()),
            .active(true), .active(false),
        ]
        for message in messages {
            let dict = try WatchRemoteCodec.dictionary(for: message)
            #expect(dict[WatchRemoteProtocol.key] is Data)
            let decoded = try WatchRemoteCodec.message(from: dict)
            #expect(decoded == message)
        }
    }

    @Test("A sync dictionary is not a remote payload, and a remote dictionary is not a sync message")
    func keysDoNotCollide() throws {
        let sync = try SyncMessage.requestInventory.dictionary()
        do {
            _ = try WatchRemoteCodec.message(from: sync)
            Issue.record("sync payload was read as remote")
        } catch let error as WatchRemoteDecodeError {
            #expect(error == .notARemotePayload)
        }
        let remote = try WatchRemoteCodec.dictionary(for: .command(.play))
        do {
            _ = try SyncMessage(dictionary: remote)
            Issue.record("remote payload was read as sync")
        } catch let error as SyncDecodeError {
            #expect(error == .notASyncPayload)
        }
    }

    @Test("Malformed data and a newer protocol version are refused, not guessed")
    func badPayloads() throws {
        do {
            _ = try WatchRemoteCodec.message(from: [WatchRemoteProtocol.key: Data("not json".utf8)])
            Issue.record("malformed JSON accepted")
        } catch let error as WatchRemoteDecodeError {
            #expect(error == .malformed)
        }
        do {
            _ = try WatchRemoteCodec.message(from: [WatchRemoteProtocol.key: "text"])
            Issue.record("non-Data payload accepted")
        } catch let error as WatchRemoteDecodeError {
            #expect(error == .notARemotePayload)
        }
        let data = try WatchRemoteCodec.encode(.command(.nextTrack))
        let json = String(decoding: data, as: UTF8.self)
        #expect(json.contains("\"v\":1"))
        let newer = Data(json.replacingOccurrences(of: "\"v\":1", with: "\"v\":2").utf8)
        do {
            _ = try WatchRemoteCodec.decode(newer)
            Issue.record("newer version accepted")
        } catch let error as WatchRemoteDecodeError {
            #expect(error == .unsupportedVersion(2))
        }
    }

    @Test("Empty state means connected with nothing playing")
    func hasTrack() {
        #expect(!WatchRemoteState().hasTrack)
        #expect(!WatchRemoteState(title: "   ").hasTrack)
        #expect(WatchRemoteState(title: "Song").hasTrack)
    }
}

@Suite("Watch remote command mapping")
struct WatchRemoteMappingTests {
    @Test("Transport commands map onto the existing lock-screen commands")
    func commands() {
        #expect(WatchRemoteMapping.remoteCommand(for: .play) == .play)
        #expect(WatchRemoteMapping.remoteCommand(for: .pause) == .pause)
        #expect(WatchRemoteMapping.remoteCommand(for: .togglePlayPause) == .togglePlayPause)
        #expect(WatchRemoteMapping.remoteCommand(for: .nextTrack) == .nextTrack)
        #expect(WatchRemoteMapping.remoteCommand(for: .previousTrack) == .previousTrack)
        #expect(WatchRemoteMapping.remoteCommand(for: .setVolume(0.5)) == nil)
        #expect(WatchRemoteMapping.remoteCommand(for: .requestState) == nil)
    }

    @Test("Volume is clamped to 0...1; one step is 1/16")
    func volume() {
        #expect(WatchRemoteMapping.clampVolume(-1) == 0)
        #expect(WatchRemoteMapping.clampVolume(2) == 1)
        #expect(WatchRemoteMapping.clampVolume(.nan) == 0)
        #expect(WatchRemoteMapping.steppedVolume(from: 0.5, steps: 1) == 0.5625)
        #expect(WatchRemoteMapping.steppedVolume(from: 0.5, steps: -2) == 0.375)
        #expect(WatchRemoteMapping.steppedVolume(from: 1, steps: 3) == 1)
        #expect(WatchRemoteMapping.steppedVolume(from: 0, steps: -3) == 0)
    }
}

@Suite("Watch remote state throttle")
struct WatchRemoteThrottleTests {
    let playing = WatchRemoteState(title: "A", artist: "B", album: "C", duration: 200,
                                   elapsed: 10, isPlaying: true, volume: 0.5)

    @Test("The first state is sent; the same state is not sent again")
    func first() {
        var t = WatchRemoteThrottle()
        #expect(allow(&t, playing, at: 100))
        #expect(!allow(&t, playing, at: 100.2))
        #expect(t.hasSent)
        t.reset()
        #expect(!t.hasSent)
        #expect(allow(&t, playing, at: 100))
    }

    @Test("Elapsed-only progress while playing is sent at most every 2 s")
    func progress() {
        var t = WatchRemoteThrottle()
        #expect(allow(&t, playing, at: 100))
        var s = playing
        s.elapsed = 10.5
        #expect(!allow(&t, s, at: 100.5))
        s.elapsed = 11.5
        #expect(!allow(&t, s, at: 101.5))
        s.elapsed = 11.9
        #expect(!allow(&t, s, at: 101.9))
        s.elapsed = 12.0
        #expect(allow(&t, s, at: 102.0))
        s.elapsed = 13.0
        #expect(!allow(&t, s, at: 103.0))
        s.elapsed = 14.0
        #expect(allow(&t, s, at: 104.0))
    }

    @Test("Track, play/pause, duration and volume changes are sent immediately")
    func structural() {
        var t = WatchRemoteThrottle()
        #expect(allow(&t, playing, at: 100))
        var s = playing; s.title = "Next"
        #expect(allow(&t, s, at: 100.1))
        s = t.lastSent!; s.artist = "Other"
        #expect(allow(&t, s, at: 100.2))
        s = t.lastSent!; s.album = "Other"
        #expect(allow(&t, s, at: 100.3))
        s = t.lastSent!; s.isPlaying = false
        #expect(allow(&t, s, at: 100.4))
        s = t.lastSent!; s.duration = 201
        #expect(allow(&t, s, at: 100.5))
        s = t.lastSent!; s.volume = 0.5625
        #expect(allow(&t, s, at: 100.6))
        s = t.lastSent!; s.duration += 0.2; s.volume += 0.002
        #expect(!allow(&t, s, at: 100.7))
    }

    @Test("A seek or stall is sent immediately; a paused track is not resent")
    func seekAndPause() {
        var t = WatchRemoteThrottle()
        #expect(allow(&t, playing, at: 100))
        var seek = playing
        seek.elapsed = 80
        #expect(allow(&t, seek, at: 101))
        var stalled = t.lastSent!
        stalled.elapsed = 80
        #expect(allow(&t, stalled, at: 103))
        var paused = t.lastSent!
        paused.isPlaying = false
        paused.elapsed = 80
        #expect(allow(&t, paused, at: 104))
        #expect(!allow(&t, paused, at: 120))
        #expect(!allow(&t, paused, at: 200))
    }

    @Test("Artwork bytes are not a state change; force sends anyway")
    func artworkAndForce() {
        var t = WatchRemoteThrottle()
        #expect(allow(&t, playing, at: 100))
        var withArt = playing
        withArt.artworkJPEG = Data([1, 2, 3])
        #expect(!allow(&t, withArt, at: 100.2))
        #expect(allow(&t, withArt, at: 100.3, force: true))
        #expect(allow(&t, withArt, at: 100.4, force: true))
    }

    @Test("Clearing the track and a first empty state are sent")
    func empty() {
        var t = WatchRemoteThrottle()
        #expect(allow(&t, nil, at: 100))
        #expect(!allow(&t, nil, at: 110))
        #expect(allow(&t, playing, at: 111))
        #expect(allow(&t, nil, at: 112))
        #expect(!allow(&t, nil, at: 113))
    }
}

@Suite("Watch remote playback state")
struct WatchRemoteStateTests {
    @Test("Elapsed time extrapolates while playing and clamps to the song")
    func elapsed() {
        var s = WatchRemoteState(title: "A", duration: 100, elapsed: 90, isPlaying: true)
        #expect(s.elapsed(at: 105, receivedAt: 100) == 95)
        #expect(s.elapsed(at: 120, receivedAt: 100) == 100)
        s.isPlaying = false
        #expect(s.elapsed(at: 120, receivedAt: 100) == 90)
        s.duration = 0
        s.isPlaying = true
        #expect(s.elapsed(at: 105, receivedAt: 100) == 95)
        s.elapsed = .nan
        #expect(s.elapsed(at: 105, receivedAt: 100) == 0)
    }

    @Test("Thumbnail target is at most 120 px on the long side and never enlarges")
    func thumbnailSize() {
        let big = WatchRemoteArtwork.pixelSize(width: 600, height: 600)
        #expect(big.width == 120 && big.height == 120)
        let wide = WatchRemoteArtwork.pixelSize(width: 600, height: 300)
        #expect(wide.width == 120 && wide.height == 60)
        let tall = WatchRemoteArtwork.pixelSize(width: 50, height: 200)
        #expect(tall.width == 30 && tall.height == 120)
        let small = WatchRemoteArtwork.pixelSize(width: 64, height: 48)
        #expect(small.width == 64 && small.height == 48)
        let zero = WatchRemoteArtwork.pixelSize(width: 0, height: 100)
        #expect(zero.width == 0 && zero.height == 0)
    }
}

@Suite("ClioPod remote state (12-20)")
struct ClioRemoteStateTests {
    /// The personal app's phone sends states without the ClioPod fields; the
    /// ClioPod watch must still read them.
    @Test func decodesStateWithoutClioFields() throws {
        let old = #"{"title":"A","artist":"B","album":"C","duration":200,"elapsed":10,"isPlaying":true,"volume":0.5}"#
        let state = try JSONDecoder().decode(WatchRemoteState.self, from: Data(old.utf8))
        #expect(state.title == "A")
        #expect(state.lyrics == nil)
        #expect(state.passToken == nil)
        #expect(state.isLive == false)
        #expect(state.light == nil)
    }

    /// The iPhone's light reaches the wrist, also in the snapshot kept for later.
    @Test func lightRoundTrip() throws {
        let state = WatchRemoteState(title: "A", light: ["#80616A", "#4C2F3E"])
        let back = try JSONDecoder().decode(WatchRemoteState.self, from: JSONEncoder().encode(state))
        #expect(back.light == state.light)
        #expect(WatchRemoteSnapshot.light(state).light == state.light)
    }

    @Test func lyricsAndPassRoundTrip() throws {
        let lyrics = TimedLyrics(lines: [.init(time: 6, text: "first"), .init(time: 10, text: "")])
        let state = WatchRemoteState(title: "A", duration: 100, isPlaying: true,
                                     lyrics: lyrics, passToken: "tok", isLive: false)
        let data = try WatchRemoteCodec.encode(.state(state))
        #expect(try WatchRemoteCodec.decode(data) == .state(state))
    }

    @Test func passTokenChangeIsStructural() {
        let a = WatchRemoteState(title: "A", isPlaying: true)
        var b = a
        b.passToken = "tok"
        #expect(WatchRemoteThrottle.structuralChange(from: a, to: b))
    }
}

@Suite("Seek from the watch (12-20)")
struct WatchSeekCommandTests {
    @Test func seekRoundTripsAndHasNoLockScreenMapping() throws {
        let data = try WatchRemoteCodec.encode(.command(.seek(42.5)))
        #expect(try WatchRemoteCodec.decode(data) == .command(.seek(42.5)))
        #expect(WatchRemoteMapping.remoteCommand(for: .seek(1)) == nil)
    }
}

@Suite("ClioPod watch podcast rates")
struct WatchPodcastRateTests {
    @Test func remoteClock() throws {
        var state = WatchRemoteState(title: "Episode", duration: 90, elapsed: 10, isPlaying: true,
                                     podcastRate: 1.5, isPodcast: true)
        let data = try JSONEncoder().encode(state)
        let received = try JSONDecoder().decode(WatchRemoteState.self, from: data)
        #expect(received.elapsed(at: 14, receivedAt: 10) == 16)
        #expect(received.elapsed(at: 100, receivedAt: 10) == 90)
        state.isPlaying = false
        #expect(state.elapsed(at: 14, receivedAt: 10) == 10)
        state.isPlaying = true
        state.isPodcast = false
        #expect(state.elapsed(at: 14, receivedAt: 10) == 14)
        var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy["podcastRate"] = nil
        legacy["isPodcast"] = nil
        let old = try JSONDecoder().decode(WatchRemoteState.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(old.elapsed(at: 14, receivedAt: 10) == 14)
    }

    @Test func commands() throws {
        for rate in [0.75, 1, 1.25, 1.5, 2] {
            let request = WatchRemoteMessage.command(.setPodcastRate(rate))
            let wire = try WatchRemoteCodec.dictionary(for: request)
            #expect(try WatchRemoteCodec.message(from: wire) == request)
            #expect(WatchRemoteMapping.validPodcastRate(rate) == rate)
        }
        for rate in [Double.nan, .infinity, -1, 0.5, 3] {
            #expect(WatchRemoteMapping.validPodcastRate(rate) == nil)
        }
    }
}
