import Foundation
import Testing
@testable import NanoOnWatchCore

enum RadioFixtures {
    static func station(_ n: Int, votes: Int = 0) -> RadioStation {
        RadioStation(id: "uuid-\(n)", name: "Station \(n)", streamURL: "https://example.invalid/\(n)", votes: votes)
    }

    static let stations = (0..<12).map { station($0, votes: 100 - $0) }

    static func radio(_ stations: [RadioStation] = stations, region: RadioRegion = .asia) -> RadioState {
        var r = RadioState()
        r.region = region
        r.setLocalStations(stations)
        return r
    }

    static func entry(_ uuid: String, name: String? = nil, url: String? = nil, codec: String = "MP3",
                      hls: Int = 0, ok: Int = 1, votes: Int = 0, clicks: Int = 0) -> RadioBrowser.Entry {
        RadioBrowser.Entry(stationuuid: uuid, name: name ?? "Name \(uuid)", url_resolved: url ?? "https://s.invalid/\(uuid)",
                           codec: codec, bitrate: 128, hls: hls, lastcheckok: ok, countrycode: "tw",
                           votes: votes, clickcount: clicks)
    }
}

@Suite("Radio dial mapping")
struct RadioDialTests {
    @Test("Each region's band has the firmware's channel count and spacing")
    func slots() {
        #expect(RadioDial.slotCount(.asia) == 206)       // 87.5–108.0 / 0.1
        #expect(RadioDial.slotCount(.europe) == 206)
        #expect(RadioDial.slotCount(.americas) == 103)   // 87.5–107.9 / 0.2
        #expect(RadioDial.slotCount(.australia) == 103)
        #expect(RadioDial.slotCount(.japan) == 141)      // 76.0–90.0 / 0.1
        for region in RadioRegion.allCases {
            #expect(RadioDial.frequency(slot: 0, region: region) == region.minFreq)
            #expect(RadioDial.frequency(slot: RadioDial.slotCount(region) - 1, region: region) == region.maxFreq)
        }
        #expect(RadioDial.frequency(slot: 1, region: .americas) == 87.7)
        #expect(RadioDial.slot(nearest: 200, region: .asia) == 205)
        #expect(RadioDial.slot(nearest: 10, region: .asia) == 0)
    }

    @Test("FNV-1a matches the published test vectors")
    func fnv() {
        #expect(RadioDial.fnv1a64("") == 0xcbf2_9ce4_8422_2325)
        #expect(RadioDial.fnv1a64("a") == 0xaf63_dc4c_8601_ec8c)
        #expect(RadioDial.fnv1a64("foobar") == 0x8594_4171_f739_67e8)
    }

    @Test("Mapping is deterministic, injective, inside the band and on a channel", arguments: 0..<40)
    func mappingProperties(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let region = rng.pick(RadioRegion.allCases)
        let ids = (0..<rng.int(0...260)).map { _ in "id-\(rng.int(0...400))" }
        let a = RadioDial.assign(ids, region: region)
        let b = RadioDial.assign(ids, region: region)
        #expect(a == b)
        let distinct = Set(ids)
        #expect(a.count == min(distinct.count, RadioDial.slotCount(region)))
        #expect(Set(a.values).count == a.count, "two stations never share a frequency")
        for f in a.values {
            #expect(f >= region.minFreq - 1e-9 && f <= region.maxFreq + 1e-9)
            let slot = RadioDial.slot(nearest: f, region: region)
            #expect(abs(RadioDial.frequency(slot: slot, region: region) - f) < 1e-9)
        }
    }

    @Test("A station without a collision sits on its home slot whatever else is on the dial", arguments: 0..<20)
    func stableHome(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let first = "station-\(seed)"
        let others = (0..<rng.int(0...30)).map { _ in "other-\(rng.int(0...10_000))" }
        let map = RadioDial.assign([first] + others, region: .asia)
        #expect(map[first] == RadioDial.frequency(slot: RadioDial.homeSlot(stationID: first, region: .asia), region: .asia))
    }

    @Test("Favourites keep their frequency when the local list changes")
    func favouritesStable() {
        var r = RadioFixtures.radio()
        r.tune(to: r.frequency(of: RadioFixtures.stations[3])!)
        let v1 = r.togglePreset()
        #expect(v1)
        let before = r.frequency(of: RadioFixtures.stations[3])
        r.setLocalStations(Array(RadioFixtures.stations.prefix(2)) + (20..<40).map { RadioFixtures.station($0) })
        #expect(r.frequency(of: RadioFixtures.stations[3]) == before)
        #expect(r.station(at: before!)?.id == "uuid-3", "a favourite stays on the dial after it leaves the directory")
    }
}

@Suite("Radio tuning, favourites, recent and tagged songs")
struct RadioStateTests {
    @Test("Tuning snaps to the region's channels and clamps to the band")
    func tuning() {
        var r = RadioFixtures.radio(region: .americas)
        r.tune(to: 80)
        #expect(r.frequencyMHz == 87.5)
        r.tune(to: 120)
        #expect(r.frequencyMHz == 107.9)
        r.tune(to: 98.6)
        #expect(r.frequencyMHz == 98.5 || r.frequencyMHz == 98.7)
        r.region = .japan
        #expect(r.frequencyMHz <= 90.0)
    }

    @Test("Seek visits every station once around the dial, in frequency order")
    func seekCycle() {
        var r = RadioFixtures.radio()
        let freqs = r.dialStations.compactMap { r.frequency(of: $0) }
        #expect(freqs == freqs.sorted())
        r.tune(to: 87.5)
        var visited: [Double] = []
        for _ in freqs { r.seek(forward: true); visited.append(r.frequencyMHz) }
        #expect(visited.sorted() == freqs)
        r.seek(forward: true)
        #expect(r.frequencyMHz == visited[0], "wraps")
        r.seek(forward: false)
        #expect(r.frequencyMHz == visited.last)
    }

    @Test("With favourites saved, seek cycles favourites only (user guide p.28)")
    func seekFavourites() {
        var r = RadioFixtures.radio()
        for i in [2, 7] {
            r.tune(to: r.frequency(of: RadioFixtures.stations[i])!)
            r.togglePreset()
        }
        let favs = Set(r.presetFrequencies)
        for _ in 0..<5 {
            r.seek(forward: true)
            #expect(favs.contains(r.frequencyMHz))
        }
    }

    @Test("Toggling a favourite twice restores the list; an empty frequency cannot be saved")
    func togglePreset() {
        var r = RadioFixtures.radio()
        r.tune(to: r.frequency(of: RadioFixtures.stations[0])!)
        let v2 = r.togglePreset()
        #expect(v2)
        #expect(r.isCurrentPreset)
        let v3 = r.togglePreset()
        #expect(v3)
        #expect(!r.isCurrentPreset)
        #expect(r.presets.isEmpty)
        let empty = (0..<206).map { RadioDial.frequency(slot: $0, region: .asia) }.first { r.station(at: $0) == nil }!
        r.tune(to: empty)
        #expect(r.currentStation == nil)
        let v4 = r.togglePreset()
        #expect(!v4)
    }

    @Test("Random favourite edits never duplicate a station and the triangles match the favourites", arguments: 0..<30)
    func presetProperty(seed: UInt64) {
        var rng = PropertyRNG(seed)
        var r = RadioFixtures.radio()
        for _ in 0..<60 {
            switch rng.int(0...5) {
            case 0: r.clearPresets()
            case 1: r.seek(forward: rng.int(0...1) == 0)
            case 2: r.step(by: rng.int(-5...5))
            default:
                r.tune(to: r.frequency(of: rng.pick(RadioFixtures.stations))!)
                r.togglePreset()
            }
            #expect(Set(r.presets.map(\.id)).count == r.presets.count)
            #expect(r.presetFrequencies.count == r.presets.count)
            #expect(Set(r.presetFrequencies).count == r.presetFrequencies.count)
        }
    }

    @Test("ICY titles split into artist and title")
    func streamTitle() {
        #expect(StreamTitle.parse("Miles Davis - So What")! == ("So What", "Miles Davis"))
        #expect(StreamTitle.parse("StreamTitle='M83 - Midnight City';")! == ("Midnight City", "M83"))
        #expect(StreamTitle.parse("A - B - C")! == ("B - C", "A"))
        #expect(StreamTitle.parse("Just a Title")! == ("Just a Title", ""))
        #expect(StreamTitle.parse("   ") == nil)
        #expect(StreamTitle.parse("StreamTitle='';") == nil)
        #expect(StreamTitle.parse("Groove Salad", stationName: "groove salad") == nil)
    }

    @Test("Stream metadata fills Recent Songs, newest first, without repeats in a row")
    func history() {
        var r = RadioFixtures.radio()
        let s0 = RadioFixtures.stations[0]
        r.tune(to: r.frequency(of: s0)!)
        r.isPlaying = true
        let t0 = Date(timeIntervalSince1970: 1000)
        let v5 = r.applyStreamMetadata("A - One", at: t0)
        #expect(v5?.title == "One")
        let v6 = r.applyStreamMetadata("A - One", at: t0.addingTimeInterval(10))
        #expect(v6 == nil)
        let v7 = r.applyStreamMetadata("B - Two", at: t0.addingTimeInterval(200))
        #expect(v7 != nil)
        #expect(r.history.map(\.title) == ["Two", "One"])
        #expect(r.history[0].station == s0.name && r.history[0].stationID == s0.id)
        #expect(r.nowPlayingSong?.title == "Two")
        r.isPlaying = false
        #expect(r.nowPlayingSong == nil, "turning the radio off clears the RDS line")
    }

    @Test("Recent Songs never exceeds its limit and has no two equal songs in a row", arguments: 0..<10)
    func historyProperty(seed: UInt64) {
        var rng = PropertyRNG(seed)
        var r = RadioFixtures.radio()
        r.isPlaying = true
        for i in 0..<300 {
            if rng.int(0...9) == 0 { r.tune(to: r.frequency(of: rng.pick(RadioFixtures.stations))!) }
            r.applyStreamMetadata("Artist \(rng.int(0...3)) - Song \(rng.int(0...3))", at: Date(timeIntervalSince1970: Double(i)))
            #expect(r.history.count <= RadioState.historyLimit)
            for (a, b) in zip(r.history, r.history.dropFirst()) {
                #expect(!(a.sameSong(as: b) && a.stationID == b.stationID))
            }
        }
    }

    @Test("Tagging adds once, newest first, capped")
    func tagging() {
        var r = RadioState()
        let song = RadioSong(title: "So What", artist: "Miles Davis", station: "Jazz", source: .shazam)
        let v8 = r.tag(song)
        #expect(v8)
        let v9 = r.tag(RadioSong(title: "so what", artist: "MILES DAVIS", station: "Other"))
        #expect(!v9, "same song from another station")
        let v10 = r.tag(RadioSong(title: "", artist: "x", station: "y"))
        #expect(!v10)
        for i in 0..<150 { r.tag(RadioSong(title: "T\(i)", artist: "A", station: "S")) }
        #expect(r.taggedSongs.count == RadioState.tagLimit)
        #expect(r.taggedSongs.first?.title == "T149")
        r.clearTaggedSongs()
        #expect(r.taggedSongs.isEmpty)
    }

    @Test("Removing a tagged song leaves the others, and it can be tagged again")
    func untagging() {
        var r = RadioState()
        let keep = RadioSong(title: "Cold Rain", artist: "AniFace", station: "Rain")
        let drop = RadioSong(title: "So What", artist: "Miles Davis", station: "Jazz")
        r.tag(keep)
        r.tag(drop)
        r.untag(drop)
        #expect(r.taggedSongs.map(\.title) == ["Cold Rain"])
        let again = r.tag(drop)
        #expect(again)
        #expect(r.taggedSongs.first?.title == "So What")
    }

    @Test("Changing station clears Live Pause and the RDS song")
    func stationChangeClears() {
        var r = RadioFixtures.radio()
        r.tune(to: r.frequency(of: RadioFixtures.stations[0])!)
        r.isPlaying = true
        r.applyStreamMetadata("A - B", at: Date())
        r.livePause.pause(at: Date())
        r.seek(forward: true)
        #expect(!r.isLivePaused)
        #expect(r.nowPlayingSong == nil)
    }

    @Test("Archive round trip keeps stations, dial, favourites and songs")
    func archive() throws {
        var r = RadioFixtures.radio()
        r.tune(to: r.frequency(of: RadioFixtures.stations[4])!)
        r.togglePreset()
        r.isPlaying = true
        r.applyStreamMetadata("A - B", at: Date(timeIntervalSince1970: 5))
        r.tag(r.nowPlayingSong!)
        r.directoryStatus = .loaded(Date(timeIntervalSince1970: 9))
        let data = try JSONEncoder().encode(r.archive(countryCode: "TW"))
        let a = try JSONDecoder().decode(RadioState.Archive.self, from: data)
        var back = RadioState()
        back.restore(a)
        #expect(back.dial == r.dial)
        #expect(back.presets == r.presets)
        #expect(back.history == r.history)
        #expect(back.taggedSongs == r.taggedSongs)
        #expect(back.frequencyMHz == r.frequencyMHz)
        #expect(back.directoryStatus == .loaded(Date(timeIntervalSince1970: 9)))
        #expect(a.countryCode == "TW")
    }
}

@Suite("Live Pause")
struct LivePauseTests {
    let t0 = Date(timeIntervalSince1970: 10_000)

    @Test("Pause and resume leave playback behind live by the paused time")
    func pauseResume() {
        var lp = LivePauseState()
        lp.pause(at: t0)
        #expect(lp.behindLive(at: t0.addingTimeInterval(42)) == 42)
        lp.resume(at: t0.addingTimeInterval(42))
        #expect(!lp.isPaused)
        #expect(lp.behindLive(at: t0.addingTimeInterval(500)) == 42, "stays behind while playing")
        lp.skipForward(at: t0.addingTimeInterval(500))
        #expect(lp.behindLive(at: t0.addingTimeInterval(500)) == 12)
        lp.skipForward(at: t0.addingTimeInterval(500))
        #expect(lp.behindLive(at: t0.addingTimeInterval(500)) == 0)
    }

    @Test("Fifteen minutes paused clears the buffer (user guide p.30)")
    func expiry() {
        var lp = LivePauseState()
        lp.pause(at: t0)
        #expect(!lp.isExpired(at: t0.addingTimeInterval(899)))
        #expect(lp.isExpired(at: t0.addingTimeInterval(900)))
        #expect(lp.behindLive(at: t0.addingTimeInterval(5000)) == LivePauseState.window)
        lp.resume(at: t0.addingTimeInterval(900))
        #expect(lp == LivePauseState(), "resuming after expiry goes live")
    }

    @Test("Skip back is limited by what the stream still holds")
    func skipBack() {
        var lp = LivePauseState()
        lp.skipBack(at: t0, available: 20)
        #expect(lp.behindLive(at: t0) == 20)
        lp.skipBack(at: t0, available: 600)
        #expect(lp.behindLive(at: t0) == 50)
        lp.pause(at: t0)
        lp.skipBack(at: t0.addingTimeInterval(10), available: 600)
        #expect(lp.behindLive(at: t0.addingTimeInterval(10)) == 90)
    }

    @Test("Random operations keep 0 ≤ behind ≤ window", arguments: 0..<30)
    func bounds(seed: UInt64) {
        var rng = PropertyRNG(seed)
        var lp = LivePauseState()
        var now = t0
        for _ in 0..<80 {
            now = now.addingTimeInterval(Double(rng.int(0...400)))
            switch rng.int(0...4) {
            case 0: lp.pause(at: now)
            case 1: lp.resume(at: now)
            case 2: lp.skipBack(at: now, available: Double(rng.int(0...1200)))
            case 3: lp.skipForward(at: now)
            default: lp.clear()
            }
            let b = lp.behindLive(at: now)
            #expect(b >= 0 && b <= LivePauseState.window)
        }
    }
}

@Suite("Radio Browser directory")
struct RadioBrowserTests {
    @Test("Search URL asks for working https stations in the country, most voted first")
    func url() {
        let u = RadioBrowser.searchURL(server: "de1.api.radio-browser.info", countryCode: "tw", limit: 50)
        #expect(u.absoluteString == "https://de1.api.radio-browser.info/json/stations/search?countrycode=TW&hidebroken=true&is_https=true&order=votes&reverse=true&limit=50")
        #expect(!RadioBrowser.searchURL(server: "x", countryCode: nil).absoluteString.contains("countrycode"))
    }

    @Test("Server order: discovered first, then the fallback mirrors, no duplicates")
    func servers() {
        let data = Data(#"[{"ip":"1.2.3.4","name":"de2.api.radio-browser.info"},{"ip":"::1","name":"de2.api.radio-browser.info"},{"name":"nl1.api.radio-browser.info"}]"#.utf8)
        let found = RadioBrowser.parseServers(data)
        let fallback = ["de1.api.radio-browser.info", "de2.api.radio-browser.info", "fi1.api.radio-browser.info"]
        #expect(RadioBrowser.serverOrder(discovered: found, fallback: fallback) ==
                ["de2.api.radio-browser.info", "nl1.api.radio-browser.info", "de1.api.radio-browser.info", "fi1.api.radio-browser.info"])
        #expect(RadioBrowser.serverOrder(discovered: RadioBrowser.parseServers(Data("garbage".utf8)), fallback: fallback) == fallback)
    }

    @Test("Selection keeps playable https streams, deduplicates, and sorts by votes then clicks")
    func selection() {
        typealias F = RadioFixtures
        let entries = [
            F.entry("a", votes: 5),
            F.entry("b", url: "http://insecure.invalid/b", votes: 900),
            F.entry("c", codec: "OGG", votes: 800),
            F.entry("d", ok: 0, votes: 700),
            F.entry("e", codec: "UNKNOWN", hls: 1, votes: 50),
            F.entry("f", codec: "UNKNOWN", hls: 0, votes: 60),
            F.entry("g", name: "Name a", votes: 4),            // same name as "a", fewer votes
            F.entry("h", url: "https://s.invalid/a", votes: 3), // same stream as "a"
            F.entry("i", codec: "aac+", votes: 5, clicks: 9),
        ]
        let picked = RadioBrowser.selectStations(entries)
        #expect(picked.map(\.id) == ["e", "i", "a"])
        #expect(picked[0].isHLS)
        #expect(picked[1].codec == "AAC+")
        #expect(RadioBrowser.selectStations(entries, limit: 1).map(\.id) == ["e"])
    }

    @Test("Decoding is lenient about missing and string-typed numbers")
    func decoding() throws {
        let json = #"[{"stationuuid":"u1","name":"One","url_resolved":"https://x.invalid/1","codec":"MP3","bitrate":"128","hls":0,"lastcheckok":1,"countrycode":"US","votes":7},{"name":"broken"}]"#
        let entries = try RadioBrowser.parseStations(Data(json.utf8))
        #expect(entries.count == 2)
        #expect(entries[0].bitrate == 128 && entries[0].clickcount == 0)
        #expect(RadioBrowser.selectStations(entries).map(\.id) == ["u1"])
    }
}

@Suite("One audio owner")
struct AudioOwnerTests {
    @MainActor
    @Test("Starting the radio pauses music; playing music turns the radio off")
    func handover() {
        let store = NanoOSStore(defaults: UserDefaults(suiteName: "radio-owner-\(UUID().uuidString)")!)
        store.radio.setLocalStations(RadioFixtures.stations)
        store.localLibrary = LibraryFixtures.library
        store.playFromList(LibraryFixtures.playableSongs, startAt: 0)
        #expect(store.playback.isPlaying)
        store.tuneRadio(to: RadioFixtures.stations[1])
        #expect(store.radio.isPlaying)
        #expect(!store.playback.isPlaying)
        #expect(store.navigationStack.last == .radio)
        store.playback.togglePlayPause()
        #expect(store.playback.isPlaying)
        #expect(!store.radio.isPlaying)
        store.tuneRadio(to: RadioFixtures.stations[2])
        store.voiceMemoRecordButton()
        #expect(!store.radio.isPlaying, "recording a memo stops the radio")
    }

    @MainActor
    @Test("A recent song tunes back to its station")
    func tuneToSong() {
        let store = NanoOSStore(defaults: UserDefaults(suiteName: "radio-song-\(UUID().uuidString)")!)
        store.radio.setLocalStations(RadioFixtures.stations)
        let s = RadioFixtures.stations[5]
        #expect(store.tuneRadio(toStationOf: RadioSong(title: "x", artist: "y", station: s.name, stationID: s.id)))
        #expect(store.radio.currentStation == s)
        #expect(!store.tuneRadio(toStationOf: RadioSong(title: "x", artist: "y", station: "gone", stationID: "gone")))
    }
}
