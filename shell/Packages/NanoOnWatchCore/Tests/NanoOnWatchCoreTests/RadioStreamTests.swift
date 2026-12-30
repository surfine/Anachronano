import Foundation
import Testing
@testable import NanoOnWatchCore

enum StreamFixtures {
    /// MPEG-1 layer III, 128 kbit/s, 44.1 kHz, no padding: 417 bytes, 1152 samples.
    static func mp3Frame(fill: UInt8 = 0x11, padding: Bool = false) -> [UInt8] {
        let len = 417 + (padding ? 1 : 0)
        return [0xFF, 0xFB, padding ? 0x92 : 0x90, 0x64] + [UInt8](repeating: fill, count: len - 4)
    }

    /// AAC LC ADTS, 44.1 kHz stereo, `length` bytes including the 7-byte header.
    static func adtsFrame(length: Int = 300, fill: UInt8 = 0x22) -> [UInt8] {
        [0xFF, 0xF1, 0x50, UInt8(0x80 | ((length >> 11) & 0x03)), UInt8((length >> 3) & 0xFF),
         UInt8(((length & 0x07) << 5) | 0x1F), 0xFC] + [UInt8](repeating: fill, count: length - 7)
    }

    static func mp3Stream(frames n: Int) -> [UInt8] { (0..<n).flatMap { _ in mp3Frame() } }

    static func splitFrames(_ bytes: [UInt8]) -> [AudioFrameSplitter.Frame] {
        var s = AudioFrameSplitter()
        return s.append(bytes)
    }
}

@Suite("FM frequency from the directory")
struct RadioFMFrequencyTests {
    @Test("Names and tags that carry a frequency", arguments: [
        ("ICRT 100.7", "", 100.7),
        ("KQED 88.5 FM", "", 88.5),
        ("Hit FM 107,7", "", 107.7),
        ("Kiss 100 FM", "", 100.0),
        ("FM100 Classic", "", 100.0),
        ("Radio Nova", "fm 98.7,news", 98.7),
        ("J-WAVE", "81.3 mhz,tokyo", 81.3),
    ])
    func found(name: String, tags: String, expected: Double) {
        #expect(RadioFMFrequency.parse(name: name, tags: tags) == expected)
    }

    @Test("Numbers that are not a frequency", arguments: [
        "Top 100 Hits", "Radio 1", "1LIVE", "Antenne Bayern 2.0", "181.FM The Beat", "Classic 70s 80s 90s",
        "Version 98.7.1", "Station 120.5", "Jazz 24/7",
    ])
    func notFound(name: String) {
        #expect(RadioFMFrequency.parse(name: name) == nil)
    }

    @Test("Country → radio region (guide p.33 bands)")
    func regions() {
        #expect(RadioRegion.forCountry("tw") == .asia)
        #expect(RadioRegion.forCountry("US") == .americas)
        #expect(RadioRegion.forCountry("JP") == .japan)
        #expect(RadioRegion.forCountry("AU") == .australia)
        #expect(RadioRegion.forCountry("DE") == .europe)
        #expect(RadioRegion.forCountry(nil) == .asia)
    }
}

@Suite("Simulcast stations on their FM frequency")
struct RadioDialKnownTests {
    @Test("A station with a known frequency sits on it; a clash falls back to the hash")
    func known() {
        let a = RadioStation(id: "a", name: "A 98.7", streamURL: "https://a", fmFrequency: 98.7)
        let b = RadioStation(id: "b", name: "B 98.7", streamURL: "https://b", fmFrequency: 98.7)
        let c = RadioStation(id: "c", name: "C", streamURL: "https://c")
        let r = RadioFixtures.radio([a, b, c])
        #expect(r.frequency(of: a) == 98.7)
        #expect(r.frequency(of: b) != 98.7)
        #expect(r.frequency(of: b) != nil)
        #expect(Set([a, b, c].compactMap { r.frequency(of: $0) }).count == 3)
    }

    @Test("Off-band and off-grid frequencies are not used")
    func grid() {
        #expect(RadioDial.channel(for: 88.1, region: .americas) != nil)
        #expect(RadioDial.channel(for: 88.0, region: .americas) == nil)
        #expect(RadioDial.channel(for: 88.0, region: .asia) != nil)
        #expect(RadioDial.channel(for: 95.0, region: .japan) == nil)
        let tokyo = RadioStation(id: "t", name: "T", streamURL: "https://t", fmFrequency: 95.1)
        let r = RadioFixtures.radio([tokyo], region: .japan)
        let f = r.frequency(of: tokyo)
        #expect(f != nil && f! <= 90.0)
    }

    @Test("A favourite pinned on a channel keeps it over a station that names that frequency")
    func pinnedWins() {
        let s0 = RadioFixtures.station(0)
        var r = RadioFixtures.radio([s0])
        r.tune(to: s0)
        let pinned = r.frequencyMHz
        r.togglePreset()
        let rival = RadioStation(id: "rival", name: "R", streamURL: "https://r", fmFrequency: pinned)
        r.setLocalStations([s0, rival])
        #expect(r.frequency(of: s0) == pinned)
        #expect(r.frequency(of: rival) != pinned)
    }

    @Test("FM simulcasts are chosen first and carry their frequency")
    func selection() {
        let e = [
            RadioFixtures.entry("pop", name: "Pop Hits", votes: 900),
            RadioBrowser.Entry(stationuuid: "fm", name: "City FM", url_resolved: "https://s.invalid/fm", codec: "MP3",
                               bitrate: 128, hls: 0, lastcheckok: 1, countrycode: "TW", votes: 10, clickcount: 0,
                               tags: "fm 99.7,pop"),
            RadioFixtures.entry("far", name: "Far 120.5", votes: 50),
        ]
        let picked = RadioBrowser.selectStations(e, preferFMIn: .asia)
        #expect(picked.map(\.id) == ["fm", "pop", "far"])
        #expect(picked.first?.fmFrequency == 99.7)
        #expect(RadioBrowser.selectStations(e).map(\.id) == ["pop", "far", "fm"]) // watch: unchanged
    }

    @Test("Archives written before fmFrequency still load")
    func oldArchive() throws {
        let json = #"{"id":"x","name":"X","streamURL":"https://x","codec":"MP3","bitrate":128,"isHLS":false,"countryCode":"TW","votes":1,"clickCount":2}"#
        let s = try JSONDecoder().decode(RadioStation.self, from: Data(json.utf8))
        #expect(s.fmFrequency == nil)
    }

    @Test("nano 7 seek goes to the next station on the dial, favourites or not, skipping dead ones")
    func seekStation() {
        var r = RadioFixtures.radio()
        let order = r.dialStations
        r.tune(to: order[0])
        r.togglePreset() // one favourite must not restrict seek
        r.seekStation(forward: true)
        #expect(r.currentStation?.id == order[1].id)
        r.seekStation(forward: true, skipping: [order[2].id])
        #expect(r.currentStation?.id == order[3].id)
        r.tune(to: order[0])
        r.seekStation(forward: false)
        #expect(r.currentStation?.id == order.last?.id)
    }
}

@Suite("Audio frames, ICY metadata")
struct AudioFrameTests {
    @Test("MP3 and ADTS headers: length and duration")
    func headers() {
        let mp3 = StreamFixtures.mp3Frame()
        let h = mp3.withUnsafeBufferPointer { AudioFrameHeader.parse($0, at: 0) }
        #expect(h == AudioFrameHeader(kind: .mp3, length: 417, samples: 1152, sampleRate: 44100))
        let padded = StreamFixtures.mp3Frame(padding: true)
        #expect(padded.withUnsafeBufferPointer { AudioFrameHeader.parse($0, at: 0) }?.length == 418)
        let adts = StreamFixtures.adtsFrame(length: 371)
        let a = adts.withUnsafeBufferPointer { AudioFrameHeader.parse($0, at: 0) }
        #expect(a == AudioFrameHeader(kind: .adts, length: 371, samples: 1024, sampleRate: 44100))
    }

    @Test("Frames split across chunks, junk before the first frame skipped")
    func splitter() {
        let stream = [UInt8](repeating: 0x00, count: 33) + [0xFF, 0xFB, 0x00] + StreamFixtures.mp3Stream(frames: 6)
        var s = AudioFrameSplitter()
        var frames: [AudioFrameSplitter.Frame] = []
        var i = 0
        for size in [1, 50, 7, 400, 1000, 3000] where i < stream.count {
            frames += s.append(stream[i..<min(stream.count, i + size)])
            i += size
        }
        // The last frame waits for a following header to confirm it.
        #expect(frames.count == 5)
        #expect(frames.allSatisfy { $0.bytes.count == 417 && $0.bytes[0] == 0xFF })
        #expect(s.kind == .mp3)
    }

    @Test("A false sync inside audio is not taken as a frame")
    func falseSync() {
        var f = StreamFixtures.mp3Frame()
        f[100] = 0xFF; f[101] = 0xFB; f[102] = 0x90; f[103] = 0x64 // looks like a header mid-frame
        let frames = StreamFixtures.splitFrames(f + StreamFixtures.mp3Stream(frames: 2))
        #expect(frames.first?.bytes.count == 417)
        #expect(frames.count == 2)
    }

    @Test("ICY metadata is taken out at every interval, across chunk boundaries")
    func icy() {
        let interval = 16
        let audio = [UInt8](0..<48)
        let meta = Array("StreamTitle='A - B';".utf8)
        let padded = meta + [UInt8](repeating: 0, count: 32 - meta.count)
        let stream = Array(audio[0..<16]) + [2] + padded + Array(audio[16..<32]) + [0] + Array(audio[32..<48])
        var d = IcyDemuxer(metaInterval: interval)
        var out: [UInt8] = []
        var texts: [String] = []
        for chunk in stride(from: 0, to: stream.count, by: 5).map({ stream[$0..<min(stream.count, $0 + 5)] }) {
            let r = d.feed(chunk)
            out += r.audio
            texts += r.metadata
        }
        #expect(out == audio)
        #expect(texts == ["StreamTitle='A - B';"])
        #expect(StreamTitle.parse(texts[0])?.title == "B")
    }
}

@Suite("Live Pause buffer")
struct TimeshiftBufferTests {
    @Test("Segments of about the target, timestamps continue, sequence numbers count up")
    func segments() {
        var b = TimeshiftBuffer(window: 900, targetDuration: 1)
        b.append(StreamFixtures.splitFrames(StreamFixtures.mp3Stream(frames: 200)))
        let frameDur = 1152.0 / 44100
        #expect(b.segments.count >= 4)
        for s in b.segments {
            #expect(s.duration >= 1 - 1e-9 && s.duration < 1 + frameDur)
        }
        #expect(b.segments.map(\.sequence) == Array(0..<b.segments.count))
        // Segment 1 starts after segment 0's samples, in 90 kHz units.
        let samples0 = Int64((b.segments[0].duration / frameDur).rounded()) * 1152
        #expect(Array(b.segments[1].data.prefix(73)) == TimeshiftBuffer.timestampTag(samples: samples0, sampleRate: 44100))
    }

    @Test("Keeps the last 15 minutes: older segments are cleared as recording goes on")
    func window() {
        var b = TimeshiftBuffer(window: 20, targetDuration: 1)
        let frames = StreamFixtures.splitFrames(StreamFixtures.mp3Stream(frames: 40 * 39))
        b.append(frames)
        #expect(b.duration >= 20 - 1e-9)
        #expect(b.duration < 20 + 1.1)
        #expect(b.firstSequence > 0)
        #expect(b.segment(b.firstSequence - 1) == nil)
        #expect(b.segment(b.firstSequence) != nil)
        let p = b.playlist()
        #expect(p.contains("#EXT-X-MEDIA-SEQUENCE:\(b.firstSequence)\n"))
        #expect(!p.contains("#EXT-X-ENDLIST"))
        #expect(p.components(separatedBy: "#EXTINF:").count - 1 == b.segments.count)
        #expect(p.contains("#EXT-X-TARGETDURATION:2\n"))
    }

    @Test("ID3 timestamp: 33-bit 90 kHz count after the owner")
    func timestamp() {
        let tag = TimeshiftBuffer.timestampTag(samples: 44100 * 10, sampleRate: 44100)
        #expect(Array(tag.prefix(3)) == Array("ID3".utf8))
        #expect(tag.count == 10 + 10 + 45 + 8)
        let ts = tag.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        #expect(ts == 900_000)
        let wrapped = TimeshiftBuffer.timestampTag(samples: Int64(1) << 40, sampleRate: 90000)
        #expect(wrapped.suffix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } < (UInt64(1) << 33))
    }

    @Test("ADTS streams become .aac segments")
    func adts() {
        var b = TimeshiftBuffer(targetDuration: 1)
        b.append(StreamFixtures.splitFrames((0..<60).flatMap { _ in StreamFixtures.adtsFrame() }))
        #expect(b.kind == .adts)
        #expect(b.fileExtension == "aac")
        #expect(b.playlist().contains("0.aac"))
    }

    @Test("Live Pause bar: knob, labels, skip and drag stay inside what is recorded")
    func bar() {
        let bar = LivePauseBar(recorded: 120, behind: 43)
        #expect(bar.position == 77)
        #expect(abs(bar.fraction - 77.0 / 120) < 1e-9)
        #expect(bar.skippingBack() == 73)
        #expect(LivePauseBar(recorded: 50, behind: 43).skippingBack() == 50)
        #expect(bar.skippingForward() == 13)
        #expect(LivePauseBar(recorded: 120, behind: 10).skippingForward() == 0)
        #expect(bar.behind(atFraction: 1) == 0)
        #expect(bar.behind(atFraction: 0) == 120)
        #expect(bar.behind(atFraction: 1.4) == 0)
        #expect(LivePauseBar(recorded: 10, behind: 99).behind == 10)
        #expect(LivePauseBar.label(43.9) == (0, 43))
        #expect(LivePauseBar.label(-3) == (0, 0))
        #expect(LivePauseBar(recorded: 0, behind: 0).isLive)
    }
}

@Suite("Bad streams")
struct RadioFailoverTests {
    @Test("Recorder fails → AVPlayer direct; both fail → dead, and how it was tuned decides")
    func decisions() {
        var f = RadioStreamFailover()
        #expect(f.firstPath(isHLS: false) == .timeshift)
        #expect(f.firstPath(isHLS: true) == .direct)
        f.started("a", path: .timeshift)
        #expect(f.failed("a", reason: .notAudio, how: .direct, othersAvailable: true) == .retry(.direct))
        f.started("a", path: .direct)
        #expect(f.failed("a", reason: .playerFailed, how: .direct, othersAvailable: true) == .noSignal)
        #expect(f.dead.contains("a"))

        f.started("b", path: .direct)
        #expect(f.failed("b", reason: .timeout, how: .seekBackward, othersAvailable: true) == .seek(forward: false))
        f.started("c", path: .direct)
        #expect(f.failed("c", reason: .httpError(404), how: .scan, othersAvailable: true) == .seek(forward: true))
        f.started("d", path: .direct)
        #expect(f.failed("d", reason: .timeout, how: .seekForward, othersAvailable: false) == .noSignal)
    }

    @Test("A station that plays again is alive; Refresh clears the dead list")
    func revive() {
        var f = RadioStreamFailover()
        f.started("a", path: .direct)
        _ = f.failed("a", reason: .timeout, how: .direct, othersAvailable: false)
        f.playing("a")
        #expect(!f.dead.contains("a"))
        f.started("b", path: .direct)
        _ = f.failed("b", reason: .timeout, how: .direct, othersAvailable: false)
        f.reset()
        #expect(f.dead.isEmpty)
        // After a reset the recorder is tried again first.
        f.started("b", path: .timeshift)
        #expect(f.failed("b", reason: .timeout, how: .direct, othersAvailable: false) == .retry(.direct))
    }
}

@Suite("ICY titles from iHeartRadio")
struct IHeartTitleTests {
    @Test("The text attribute is the title; the other attributes are dropped")
    func iHeart() {
        let raw = #"Fat Joe / Ashanti - text="What's Luv?" song_spot="M" MediaBaseId="123" itunesTrackId="0""#
        let p = StreamTitle.parse(raw)
        #expect(p?.title == "What's Luv?")
        #expect(p?.artist == "Fat Joe / Ashanti")
        #expect(StreamTitle.parse("Artist - Plain Title")?.title == "Plain Title")
        // Liners and ads are not songs; a missing artist leaves "- text=…".
        #expect(StreamTitle.parse(#"- text="* Roxanne Romeo VT" song_spot="T" MediaBaseId="0""#) == nil)
        #expect(StreamTitle.parse(#"- text="Song" song_spot="M""#)?.title == "Song")
    }
}
