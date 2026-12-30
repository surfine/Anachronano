import Foundation
import Testing
@testable import NanoOnWatchCore

/// The invariants the performance work relies on (docs/NANO6-PERF.md,
/// docs/NANO6-INVARIANTS.md).
@MainActor
@Suite("Performance invariants")
struct PerformanceInvariantTests {
    private func store() -> NanoOSStore {
        NanoOSStore(defaults: UserDefaults(suiteName: "perf-\(UUID().uuidString)")!)
    }

    @Test("An idle tick writes nothing a view observes")
    func idleTickIsSilent() {
        let s = store()
        let changes = observedChanges({
            _ = s.stopwatch
            _ = s.timer
            _ = s.playback
            _ = s.navigationStack
            _ = s.radio
        }, steps: 50) { _ in s.tick(dt: 0.1) }
        #expect(changes == 0)
    }

    @Test("A running stopwatch notifies its readers on every tick, and only them")
    func runningStopwatchNotifies() {
        let s = store()
        s.stopwatch.toggleStartStop()
        #expect(observedChanges({ _ = s.stopwatch }, steps: 20) { _ in s.tick(dt: 0.1) } == 20)
        #expect(observedChanges({ _ = s.timer; _ = s.playback }, steps: 20) { _ in s.tick(dt: 0.1) } == 0)
    }

    @Test("Engine time reports reach only the time readers", arguments: PropertySeeds.all)
    func elapsedReportsAreIsolated(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        let s = store()
        let tracks = (0..<rng.int(1...30)).map {
            MusicTrack(id: "t\($0)", title: "T\($0)", artist: "A", album: "B", genre: "G", duration: 600, fileName: "t\($0).m4a")
        }
        s.playback.play(tracks, startAt: rng.int(0...(tracks.count - 1)))
        let steps = 40
        var times: [Double] = []
        for _ in 0..<steps { times.append(rng.double(0...599)) }
        var expected = 0
        var last = s.playbackElapsed
        for t in times where max(0, t) != last { expected += 1; last = max(0, t) }
        let structural = observedChanges({ _ = s.playback.isPlaying; _ = s.playback.currentTrack }, steps: steps) {
            s.playback.sync(elapsed: times[$0])
        }
        #expect(structural == 0)
        // Replay the same times: the time readers are told about each real change.
        s.playback.sync(elapsed: 0)
        expected = 0
        last = 0
        for t in times where max(0, t) != last { expected += 1; last = max(0, t) }
        let timeChanges = observedChanges({ _ = s.playbackElapsed }, steps: steps) {
            s.playback.sync(elapsed: times[$0])
        }
        #expect(timeChanges == expected)
        #expect(expected > 0)
        #expect(s.playbackElapsed == s.playback.elapsed)
    }

    @Test("A structural change still notifies readers of playback")
    func structuralChangeNotifies() {
        let s = store()
        let t = MusicTrack(id: "a", title: "A", artist: "", album: "", genre: "", duration: 100, fileName: "a.m4a")
        #expect(observedChanges({ _ = s.playback.currentTrack }, steps: 1) { _ in s.playback.play([t]) } == 1)
        #expect(observedChanges({ _ = s.playback.isPlaying }, steps: 1) { _ in s.playback.isPlaying.toggle() } == 1)
    }

    @Test("isEqualIgnoringElapsed is == with elapsed set aside", arguments: PropertySeeds.all)
    func equalIgnoringElapsed(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        let tracks = (0..<5).map { MusicTrack(id: "t\($0)", title: "T", artist: "", album: "", genre: "", duration: 300, fileName: "t\($0).m4a") }
        for _ in 0..<50 {
            var a = PlaybackState(seed: seed)
            a.play(tracks, startAt: rng.int(0...4))
            var b = a
            b.sync(elapsed: rng.double(0...299))
            #expect(a.isEqualIgnoringElapsed(b))
            if rng.bool() { b.isPlaying.toggle() } else { b.repeatMode = .all }
            #expect(!a.isEqualIgnoringElapsed(b) || a == b)
        }
    }

    @Test("Cached dial stations equal the list built from scratch", arguments: PropertySeeds.all)
    func dialStationsCache(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        var radio = RadioState()
        for _ in 0..<30 {
            let pool = (0..<rng.int(0...60)).map { i in
                RadioStation(id: "s\(rng.int(0...80))", name: "S\(i)", streamURL: "https://e.x/\(i)")
            }
            switch rng.int(0...3) {
            case 0: radio.setLocalStations(pool)
            case 1:
                if let s = radio.dialStations.randomElement(using: &rng) { radio.tune(to: s) }
                radio.togglePreset()
            case 2: radio.region = rng.pick(RadioRegion.allCases)
            default: radio.clearPresets()
            }
            var seen = Set<String>()
            let fresh = (radio.presets + radio.localStations)
                .filter { radio.dial[$0.id] != nil && seen.insert($0.id).inserted }
                .sorted { (radio.dial[$0.id] ?? 0) < (radio.dial[$1.id] ?? 0) }
            #expect(radio.dialStations == fresh)
        }
    }
}

/// Proof by exhaustion over the 38 faces (and property-tested over time): what the
/// clock view skips between frames really does not change.
@Suite("Clock redraw invariants")
struct ClockRedrawInvariantTests {
    private static func moments(seed: UInt64, count: Int) -> [Date] {
        var rng = SeededRandom(seed: seed)
        // 2001…2040, with sub-second parts, plus the edges of a second.
        return (0..<count).map { i in
            let base = rng.double(0...1_250_000_000).rounded(.down)
            let frac: Double = switch i % 4 {
            case 0: 0
            case 1: 0.999_999
            default: rng.double(0...0.999_999)
            }
            return Date(timeIntervalSinceReferenceDate: base + frac)
        }
    }

    @Test("Fields read only the whole second, on every face", arguments: ClockFaceID.allCases)
    func fieldsFollowWholeSeconds(face: ClockFaceID) {
        let model = face.model
        for date in Self.moments(seed: 7, count: 300) {
            let exact = ClockAngles(date: date)
            let cut = ClockAngles(date: exact.wholeSecond)
            for is24 in [false, true] {
                #expect(model.glyphs(exact, is24Hour: is24, steps: 1234) == model.glyphs(cut, is24Hour: is24, steps: 1234))
                #expect(model.texts(exact, is24Hour: is24, steps: 1234) == model.texts(cut, is24Hour: is24, steps: 1234))
            }
        }
    }

    @Test("A face that does not sweep draws the same frame for the whole second", arguments: ClockFaceID.allCases)
    func nonSweepingFacesAreStillWithinASecond(face: ClockFaceID) {
        let model = face.model
        for date in Self.moments(seed: 11, count: 300) {
            let exact = ClockAngles(date: date)
            let cut = ClockAngles(date: exact.wholeSecond)
            if !model.sweeps {
                #expect(model.handAngles(exact) == model.handAngles(cut))
                #expect(model.layerAngles(exact) == model.layerAngles(cut))
            }
        }
    }

    @Test("A face that sweeps really moves within some second", arguments: ClockFaceID.allCases)
    func sweepingFacesMove(face: ClockFaceID) {
        let model = face.model
        guard model.sweeps else { return }
        let moved = Self.moments(seed: 13, count: 40).contains { date in
            let exact = ClockAngles(date: date)
            let cut = ClockAngles(date: exact.wholeSecond)
            return model.handAngles(exact) != model.handAngles(cut) || model.layerAngles(exact) != model.layerAngles(cut)
        }
        #expect(moved)
    }

    @Test("Text formatters give what a fresh DateFormatter gives", arguments: ["EEE", "HH:mm", "MMM d", "h:mm a"])
    func cachedFormatterMatchesFresh(format: String) {
        for date in Self.moments(seed: 17, count: 200) {
            let fresh = DateFormatter()
            fresh.locale = Locale(identifier: "en_US_POSIX")
            fresh.dateFormat = format
            #expect(ClockTextFormatters.string(date, format: format) == fresh.string(from: date))
        }
    }

    @Test("Between two redraws no sweeping point moves more than half a pixel", arguments: ClockFaceID.allCases)
    func sweepIntervalBoundsMotion(face: ClockFaceID) {
        let model = face.model
        // 41mm and 46mm fill, 41mm 1:1, at 2 px per point; and a rotated (scale 1) screen.
        for ppu in [176.0 / 240 * 2, 208.0 / 240 * 2, 169.0 / 240 * 2, 2.0] {
            guard let interval = model.sweepFrameInterval(pixelsPerUnit: ppu) else {
                #expect(!model.sweeps)
                continue
            }
            #expect(model.sweeps)
            #expect(interval >= 1.0 / 120 && interval <= 1)
            for date in Self.moments(seed: 19, count: 100) {
                let a = ClockAngles(date: date), b = ClockAngles(date: date.addingTimeInterval(interval))
                // Date keeps about 1e-7 s at these magnitudes, hence the 1e-5 px slack.
                // Wrapping from 59 s to 0 s turns the hand back a whole turn; skip that pair.
                guard a.minuteOfHour == b.minuteOfHour else { continue }
                let ha = model.handAngles(a), hb = model.handAngles(b)
                for (i, hand) in model.hands.enumerated() where hand.sweeps {
                    let reach = pivotReach(width: hand.width, height: hand.height, pivotX: hand.pivotX, pivotY: hand.pivotY)
                    let step = 2 * reach * sin(abs(hb[i] - ha[i]) * .pi / 360) * ppu
                    #expect(step <= 0.5 + 1e-5, "\(face) hand \(i): \(step) px")
                }
                let la = model.layerAngles(a), lb = model.layerAngles(b)
                for (i, layer) in model.layers.enumerated() where layer.sweeps {
                    let reach = pivotReach(width: layer.width, height: layer.height, pivotX: layer.pivotX, pivotY: layer.pivotY)
                    let step = 2 * reach * sin(abs(lb[i] - la[i]) * .pi / 360) * ppu
                    #expect(step <= 0.5 + 1e-5, "\(face) layer \(i): \(step) px")
                }
            }
        }
    }
}

