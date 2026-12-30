import Foundation
import Testing
@testable import NanoOnWatchCore

/// Deterministic generator for shuffle tests.
private struct SeededRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite("nano 7 repeat and shuffle buttons")
struct Nano7RepeatShuffleTests {
    @Test("Guide: tap repeat, tap again for more options; a third tap turns it off")
    func repeatCycle() {
        #expect(Nano7RepeatMode.off.next == .all)
        #expect(Nano7RepeatMode.all.next == .one)
        #expect(Nano7RepeatMode.one.next == .off)
    }

    @Test("Firmware bitmaps and VoiceOver strings per state")
    func repeatAssets() {
        #expect(Nano7RepeatMode.off.imageIndex == 1339)
        #expect(Nano7RepeatMode.all.imageIndex == 1341)
        #expect(Nano7RepeatMode.one.imageIndex == 1340)
        #expect(Nano7RepeatMode.one.accessibilityKey == 0x0dad_0cfc)
        #expect(Nano7ShuffleButton.imageIndex(on: true) == 1344)
        #expect(Nano7ShuffleButton.imageIndex(on: false) == 1343)
    }
}

@Suite("nano 7 play queue")
struct Nano7PlayQueueTests {
    let songs = (0..<10).map { "s\($0)" }

    @Test("Shuffle keeps the playing song and plays every other song once")
    func shuffleKeepsCurrent() {
        var q = Nano7PlayQueue(items: songs, startAt: 4)
        var g = SeededRNG(state: 1)
        q.setShuffle(true, using: &g)
        #expect(q.current == "s4")
        #expect(q.trackNumber?.index == 1)
        #expect(Set(q.order) == Set(songs.indices))
        #expect(q.order != Array(songs.indices))
        var played = [q.current!]
        while q.skipForward() { played.append(q.current!) }
        #expect(played.count == songs.count)
        #expect(Set(played) == Set(songs))
    }

    @Test("Shuffle off continues in list order from the current song")
    func unshuffle() {
        var q = Nano7PlayQueue(items: songs, startAt: 0)
        var g = SeededRNG(state: 7)
        q.setShuffle(true, using: &g)
        q.skipForward()
        let now = q.current!
        q.setShuffle(false, using: &g)
        #expect(q.current == now)
        q.skipForward()
        #expect(q.current == "s\(Int(now.dropFirst())! + 1)")
    }

    @Test("Repeat off stops at the end; Repeat All wraps; Repeat One replays at the end of a song")
    func repeatModes() {
        var q = Nano7PlayQueue(items: songs, startAt: 9)
        let ok2580 = q.advanceAfterEnd(); #expect(!ok2580)
        q.repeatMode = .all
        let ok2646 = q.advanceAfterEnd(); #expect(ok2646)
        #expect(q.current == "s0")
        let ok2718 = q.skipBackward(); #expect(ok2718)
        #expect(q.current == "s9")
        q.repeatMode = .one
        let ok2815 = q.advanceAfterEnd(); #expect(ok2815)
        #expect(q.current == "s9")
        // ⏭ still changes song with Repeat One.
        q.repeatMode = .one
        var r = Nano7PlayQueue(items: songs, startAt: 3)
        r.repeatMode = .one
        let ok3049 = r.skipForward(); #expect(ok3049)
        #expect(r.current == "s4")
    }

    @Test("\"3 of 14\" counts in play order")
    func trackNumber() {
        let q = Nano7PlayQueue(items: Array(songs.prefix(14 > songs.count ? songs.count : 14)), startAt: 2)
        #expect(q.trackNumber?.index == 3)
        #expect(q.trackNumber?.count == 10)
        #expect(Nano7PlayQueue(items: [], startAt: 0).trackNumber == nil)
    }

    @Test("Shake skips to another song and turns shuffle on")
    func shake() {
        var q = Nano7PlayQueue(items: songs, startAt: 5)
        var g = SeededRNG(state: 3)
        q.shakeToRandom(using: &g)
        #expect(q.shuffled)
        #expect(q.current != "s5")
        var one = Nano7PlayQueue(items: ["a"], startAt: 0)
        one.shakeToRandom(using: &g)
        #expect(one.current == "a")
    }
}

@Suite("nano 7 track time")
struct Nano7TrackTimeTests {
    @Test("Guide figure: 00:46 and -03:11")
    func figure() {
        #expect(Nano7TrackTime.elapsed(46.9) == "00:46")
        #expect(Nano7TrackTime.remaining(elapsed: 46, duration: 237) == "-03:11")
    }

    @Test("Hours, end of song, bad values")
    func edges() {
        #expect(Nano7TrackTime.elapsed(3723) == "1:02:03")
        #expect(Nano7TrackTime.remaining(elapsed: 300, duration: 200) == "-00:00")
        #expect(Nano7TrackTime.elapsed(.nan) == "00:00")
        #expect(Nano7TrackTime.elapsed(-5) == "00:00")
    }
}

@Suite("nano 7 sliders")
struct Nano7SliderTests {
    let g = Nano7SliderGeometry()

    @Test("Knob stays inside the track ends and round-trips")
    func knob() {
        #expect(g.knobX(0) == 17)
        #expect(g.knobX(1) == 223)
        #expect(g.knobX(2) == 223)
        #expect(g.knobX(.nan) == 17)
        #expect(abs(g.fraction(atX: g.knobX(0.3)) - 0.3) < 1e-9)
        #expect(g.fraction(atX: 0) == 0)
        #expect(g.fraction(atX: 500) == 1)
    }

    @Test("Guide figure: 00:46 of 3:57 puts the knob near x = 57")
    func figureKnob() {
        #expect(abs(g.knobX(46.0 / 237.0) - 57) < 2)
    }
}

@Suite("nano 7 shake to shuffle")
struct Nano7ShakeTests {
    @Test("Guide: on by default")
    func defaultOn() {
        let d = UserDefaults(suiteName: "nano7-shake-test-\(UUID().uuidString)")!
        #expect(Nano7MusicSettings.shakeToShuffle(d))
        d.set(false, forKey: Nano7MusicSettings.shakeToShuffleKey)
        #expect(!Nano7MusicSettings.shakeToShuffle(d))
    }

    /// 50 Hz samples with the phone face up (z = -1 g).
    private func run(_ xs: [Double]) -> [Int] {
        var det = Nano7ShakeDetector()
        var fired: [Int] = []
        for (i, x) in xs.enumerated() where det.add(x: x, y: 0, z: -1, at: Double(i) / 50) {
            fired.append(i)
        }
        return fired
    }

    @Test("A quick back-and-forth shake fires once")
    func shakeFires() {
        let rest = Array(repeating: 0.0, count: 50)
        let shake = (0..<30).map { i in i % 6 < 3 ? 2.2 : -2.2 }
        let fired = run(rest + shake + rest)
        #expect(fired.count == 1)
    }

    @Test("Rest, walking-sized motion and one bump do not fire")
    func noFalsePositives() {
        #expect(run(Array(repeating: 0.0, count: 200)).isEmpty)
        let walk = (0..<300).map { i in 0.4 * sin(Double(i) / 50 * 2 * .pi * 2) }
        #expect(run(walk).isEmpty)
        let bump = Array(repeating: 0.0, count: 50) + [2.5, 2.5, 2.5, 2.5] + Array(repeating: 0.0, count: 50)
        #expect(run(bump).isEmpty)
    }

    @Test("Shaking for longer fires again only after the cooldown")
    func cooldown() {
        let shake = (0..<150).map { i in i % 6 < 3 ? 2.2 : -2.2 }  // 3 s
        let fired = run(Array(repeating: 0.0, count: 20) + shake)
        #expect(fired.count >= 2)
        for (a, b) in zip(fired, fired.dropFirst()) {
            #expect(Double(b - a) / 50 >= Nano7ShakeDetector.cooldown)
        }
    }
}
