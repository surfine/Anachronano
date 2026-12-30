import CoreGraphics
import Foundation
import Testing
@testable import NanoOnWatchCore

// One property test (or more) per bug in docs/NANO6-BUG-LEDGER.md. Every random case
// comes from a fixed seed (`PropertySeeds`), so a failure replays exactly. The ledger
// records, for each test, the mutation that reintroduced the bug and the failure seen.

/// Every case size in the measured mask table, plus odd sizes that borrow a mask.
private enum Sizes {
    static let measured: [CGSize] = ScreenMaskTable.bundled.sizes.map {
        CGSize(width: $0.widthPt, height: $0.heightPt)
    }

    static func unmeasured(_ rng: inout SeededRandom, count: Int) -> [CGSize] {
        (0..<count).map { _ in
            let w = rng.int(150...230)
            return CGSize(width: Double(w), height: Double(w) * rng.double(1.15...1.30))
        }
    }
}

@Suite("Bug ledger: canvas geometry")
struct GeometryBugTests {
    // B01: rounding the square to whole points pushed the 41mm 1:1 square into the corners.
    @Test("1:1 square needs no inset on any canvas row, measured or borrowed mask", arguments: PropertySeeds.all)
    func squareFullyVisible(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for size in Sizes.measured + Sizes.unmeasured(&rng, count: 6) {
            let g = NanoCanvasGeometry(screenSize: size, mode: .square)
            #expect(g.canvasHeight == 240)
            // The square was measured per pixel and can start on a half point; the
            // inset table is per point and takes the worse of a point's two pixel rows.
            // So the two outermost canvas rows may read up to 1 pt in; every other row 0.
            for y in 0..<240 {
                let i = g.safeInsets(canvasY0: Double(y), canvasY1: Double(y + 1))
                let allowed = (2..<238).contains(y) ? 0 : 1 / g.scale
                #expect(i.left <= allowed && i.right <= allowed, "\(size) row \(y): \(i)")
            }
        }
    }

    // B02: a size that was not measured had no system-time area (nil), so nothing
    // moved out of the way of the watchOS time.
    @Test("Every fill-mode size has a system-time area inside the canvas", arguments: PropertySeeds.all)
    func systemTimeAlwaysKnown(seed: UInt64) throws {
        var rng = SeededRandom(seed: seed)
        for size in Sizes.measured + Sizes.unmeasured(&rng, count: 8) {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            let t = try #require(g.systemTimeRect(), "no time area for \(size)")
            #expect(t.minX >= 0 && t.maxX <= 240 + 1e-9 && t.minY >= 0 && t.maxY < g.canvasHeight)
            #expect(t.width > 20, "a 4-digit time is wider than \(t.width)")
        }
    }

    // B03: the status bar's title was squeezed to "7:12…" (padding computed for the wrong
    // side / units). Padding must keep content inside the mask, clear of the system
    // time, and leave the title the middle of the bar.
    @Test("Status-bar padding: inside the mask, clear of the time, title keeps the middle", arguments: PropertySeeds.all)
    func statusBarPadding(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for size in Sizes.measured + Sizes.unmeasured(&rng, count: 4) {
            for mode in NanoDisplayMode.allCases {
                let g = NanoCanvasGeometry(screenSize: size, mode: mode)
                let o = g.statusBarTopOffset
                // The status bar as the screens place it, then a few frames lower down
                // (sheets and lists put a bar under other content).
                var frames = [CGRect(x: 0, y: 0, width: 240, height: o + 22)]
                for _ in 0..<3 {
                    frames.append(CGRect(x: 0, y: rng.double(0...40), width: 240, height: 22))
                }
                for f in frames {
                    let top = f == frames[0] ? o : 0
                    for avoids in [false, true] {
                        let p = g.statusBarPadding(frameInCanvas: f, topOffset: top, avoidsSystemTime: avoids)
                        #expect(p.leading >= 8 && p.trailing >= 8)
                        #expect(p.leading <= 120 && p.trailing <= 120)
                        let band = (Double(f.minY) + top, Double(f.maxY))
                        let span = g.safeSpan(canvasY0: band.0, canvasY1: band.1)
                        #expect(p.leading >= span.lowerBound + 2 - 1e-9 || p.leading == 120)
                        #expect(240 - p.trailing <= span.upperBound - 2 + 1e-9 || p.trailing == 120)
                        if avoids, let t = g.systemTimeRect(), Double(t.minY) < band.1, Double(t.maxY) > band.0 {
                            #expect(240 - p.trailing <= Double(t.minX) - 2 + 1e-9, "\(size) \(mode): content under the time")
                        }
                        // What the 46mm/41mm status bar really shows: at least 96 units
                        // for the title ("12:59 PM" at 15 pt bold is about 70).
                        if f == frames[0], g.maskIsMeasured {
                            #expect(240 - p.leading - p.trailing >= 96, "\(size) \(mode) avoids=\(avoids): \(p)")
                        }
                    }
                }
            }
        }
    }

    // B20: the last list row was cut by the bottom corners in fill mode.
    @Test("List clearance: outside the bands every row fits the padding, and the bands are minimal",
          arguments: PropertySeeds.all)
    func listClearance(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for size in Sizes.measured + Sizes.unmeasured(&rng, count: 3) {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            let padding = rng.double(4...30)
            let c = g.edgeClearance(horizontalPadding: padding)
            let fits = { (y: Double) -> Bool in
                let i = g.safeInsets(canvasY0: y, canvasY1: y + 1)
                return max(i.left, i.right) <= max(0, padding - 2)
            }
            var y = c.top
            while y + 1 <= g.canvasHeight - c.bottom { #expect(fits(y), "\(size) pad \(padding) row \(y)"); y += 1 }
            if c.top > 0 { #expect(!fits(c.top - 1)) }
            if c.bottom > 0 { #expect(!fits(g.canvasHeight - c.bottom)) }
            #expect(NanoCanvasGeometry(screenSize: size, mode: .square).edgeClearance(horizontalPadding: padding) == (0, 0))
        }
    }

    // B19: a long passcode prompt ran into the system time in Release.
    @Test("Passcode title starts under the system time on every measured fill size")
    func passcodeUnderTime() throws {
        for size in Sizes.measured {
            let g = NanoCanvasGeometry(screenSize: size, mode: .fill)
            let t = try #require(g.systemTimeRect())
            let layout = NanoPasscodeLayout(canvas: g)
            #expect(layout.topInset >= Double(t.maxY) - 0.5, "\(size)")
            #expect(layout.keyHeight * NanoPasscodeLayout.rows + layout.topInset + NanoPasscodeLayout.headerHeight
                    == g.canvasHeight)
        }
    }
}

@Suite("Bug ledger: clock face frame")
struct ClockFrameBugTests {
    // B21: a light plate put the white system time on a light background.
    @Test("Bands fill exactly the extra height; a light plate under the time gets a black band that holds it",
          arguments: PropertySeeds.all)
    func bands(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for _ in 0..<300 {
            let h = rng.bool() ? 240 : rng.double(240...320)
            let top = rng.bool() ? nil : PlateEdge(meanLuma: rng.double(0...255), lumaSD: rng.double(0...12))
            let bottom = rng.bool() ? nil : PlateEdge(meanLuma: rng.double(0...255), lumaSD: rng.double(0...12))
            let time: Double? = rng.bool() ? nil : rng.double(0...40)
            let f = ClockFaceFrame(canvasHeight: h, top: top, bottom: bottom, systemTimeBottom: time)
            let extra = max(0, h - 240)
            #expect(abs(f.topBand + f.bottomBand - extra) < 1e-9)
            #expect(f.faceTop >= 0 && f.faceTop <= extra + 1e-9 && f.topBand == f.faceTop)
            if h == 240 { #expect(f.faceTop == 0 && f.topBand == 0 && f.bottomBand == 0) }
            if let time, let top, top.isLight, extra > 0 {
                #expect(f.topFill == .black)
                #expect(f.topBand >= min(extra, time + 2) - 1e-9, "band \(f.topBand) under time \(time)")
            }
            if top.map({ !$0.isPlain }) ?? true { #expect(f.topFill == .black) }
        }
    }
}

@Suite("Bug ledger: radio")
struct RadioBugTests {
    private static func randomRadio(_ rng: inout SeededRandom) -> RadioState {
        let stations = (0..<rng.int(5...80)).map { _ in RadioFixtures.station(rng.int(0...50_000)) }
        return RadioFixtures.radio(stations, region: rng.pick(RadioRegion.allCases))
    }

    // R3 (found this round): saving a station that sat on a probed slot moved it, and
    // the station it was saved from was no longer at the tuned frequency.
    @Test("Saving or removing a favourite moves no station", arguments: PropertySeeds.all)
    func savingMovesNothing(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for _ in 0..<40 {
            var r = Self.randomRadio(&rng)
            guard let s = r.dialStations.isEmpty ? nil : rng.pick(r.dialStations) else { continue }
            let before = r.dial
            r.tune(to: before[s.id]!)
            let saved = r.togglePreset()
            #expect(saved)
            #expect(r.dial == before, "saving \(s.id) moved a station")
            #expect(r.currentStation?.id == s.id)
            let removed = r.togglePreset()
            #expect(removed)
            #expect(r.dial == before, "removing \(s.id) moved a station")
        }
    }

    // B11 / R2: a favourite keeps its frequency across directory refreshes, other saves
    // and removals, and a relaunch (archive), until it is removed or the region changes.
    @Test("A favourite keeps its frequency through refreshes, edits and relaunch", arguments: PropertySeeds.all)
    func favouriteFrequencyStable(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        var r = Self.randomRadio(&rng)
        var saved: [String: Double] = [:]
        for _ in 0..<60 {
            switch rng.int(0...3) {
            case 0:
                let fresh = (0..<rng.int(0...80)).map { _ in RadioFixtures.station(rng.int(0...50_000)) }
                r.setLocalStations(fresh)
            case 1:
                guard !r.dialStations.isEmpty else { break }
                let s = rng.pick(r.dialStations)
                r.tune(to: s)
                let wasSaved = r.presets.contains { $0.id == s.id }
                _ = r.togglePreset()
                if wasSaved { saved[s.id] = nil } else { saved[s.id] = r.dial[s.id] }
            case 2:
                var copy = RadioState()
                copy.region = r.region
                copy.restore(r.archive(countryCode: nil))
                r = copy
            default:
                r.step(by: rng.int(-5...5))
            }
            for (id, f) in saved { #expect(r.dial[id] == f, "favourite \(id) moved") }
        }
    }

    @Test("An archive written before pins still restores, and its favourites get pinned")
    func legacyArchive() throws {
        var r = RadioFixtures.radio()
        r.tune(to: RadioFixtures.stations[4])
        _ = r.togglePreset()
        var archive = r.archive(countryCode: "tw")
        archive.presetPins = nil
        let data = try JSONEncoder().encode(archive)
        var restored = RadioState()
        restored.restore(try JSONDecoder().decode(RadioState.Archive.self, from: data))
        #expect(restored.dial == r.dial)
        #expect(restored.presetPins[RadioFixtures.stations[4].id] == r.dial[RadioFixtures.stations[4].id])
    }

    // The known clustering report: 9 of 40 stations under 90 MHz. FNV-1a home slots are
    // uniform; Pearson's chi-square over 10 equal bins stays under the 0.1% critical
    // value (27.88 for 9 degrees of freedom) for UUID-shaped ids.
    @Test("Home slots are spread evenly over the band", arguments: RadioRegion.allCases)
    func homeSlotsUniform(region: RadioRegion) {
        var rng = SeededRandom(seed: 0x7261_6469_6F)
        let n = RadioDial.slotCount(region)
        let bins = 10, draws = 20_000
        var counts = [Int](repeating: 0, count: bins)
        for _ in 0..<draws {
            let id = UUID(uuid: (0..<16).map { _ in UInt8.random(in: 0...255, using: &rng) }.withUnsafeBytes {
                $0.load(as: uuid_t.self)
            }).uuidString.lowercased()
            counts[RadioDial.homeSlot(stationID: id, region: region) * bins / n] += 1
        }
        // Bins hold whole slots, so they differ by one slot when n is not a multiple of 10.
        let slotsInBin = (0..<bins).map { b in (0..<n).filter { $0 * bins / n == b }.count }
        let chi2 = zip(counts, slotsInBin).reduce(0.0) { sum, pair in
            let expected = Double(draws) * Double(pair.1) / Double(n)
            return sum + pow(Double(pair.0) - expected, 2) / expected
        }
        #expect(chi2 < 27.88, "\(region): \(counts), chi2 \(chi2)")
    }
}

@Suite("Bug ledger: playback, health, Apple Music, settings")
struct SmallSeamBugTests {
    // B08: the scrubber drag must land on a time inside the track.
    @Test("Scrubber: knob in 0…1, drags land in 0…duration and move forward with x", arguments: PropertySeeds.all)
    func scrubber(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for _ in 0..<500 {
            let duration = rng.bool() ? 0 : rng.double(0...7200)
            let width = rng.bool() ? 0 : rng.double(1...240)
            let elapsed = rng.double(-10...8000)
            let f = ScrubberMath.fraction(elapsed: elapsed, duration: duration)
            #expect(f >= 0 && f <= 1)
            let x1 = rng.double(-50...300), x2 = x1 + rng.double(0...100)
            let t1 = ScrubberMath.seekTime(atX: x1, width: width, duration: duration)
            let t2 = ScrubberMath.seekTime(atX: x2, width: width, duration: duration)
            if duration > 0, width > 0 {
                let a = try! #require(t1), b = try! #require(t2)
                #expect(a >= 0 && a <= duration && b >= a)
            } else {
                #expect(t1 == nil && t2 == nil)
            }
        }
    }

    // B09: the simulator's synthetic 68–74 m strides were shown as step lengths.
    @Test("Stride sanity keeps exactly the human range", arguments: PropertySeeds.all)
    func stride(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        #expect(StrideSanity.accept(nil) == nil)
        #expect(StrideSanity.accept(70) == nil)
        for _ in 0..<500 {
            let m = rng.double(-5...100)
            #expect((StrideSanity.accept(m) != nil) == (0.2...3.0).contains(m))
            if let kept = StrideSanity.accept(m) { #expect(kept == m) }
        }
    }

    // B10: MusicKit's authorization never answered on the simulator; the lists waited.
    @Test("Apple Music timeout settles only a status still loading")
    func timeout() {
        let all: [AppleMusicStatus] = [.notRequested, .loading, .authorized(songCount: 0), .authorized(songCount: 12),
                                       .denied, .restricted, .failed("x")]
        for s in all {
            let t = s.timedOut()
            if s == .loading {
                if case .failed = t {} else { Issue.record("loading should give up") }
            } else {
                #expect(t == s, "\(s) must not be overwritten by a late timeout")
            }
            #expect(t.timedOut() == t, "settling twice changes nothing")
        }
    }

    // B16: a settings blob written before a key existed failed to decode and reset everything.
    @Test("Settings missing any subset of keys still load: missing ones default, the rest kept",
          arguments: PropertySeeds.all)
    func settingsMissingKeys(seed: UInt64) throws {
        var rng = SeededRandom(seed: seed)
        let defaults = try JSONSerialization.jsonObject(with: JSONEncoder().encode(NanoSettings())) as! [String: Any]
        for _ in 0..<60 {
            var s = NanoSettings()
            s.clockFace = rng.pick(ClockFaceID.allCases)
            s.is24HourTime = rng.bool()
            s.brightness = rng.double(0...1)
            s.weightKg = rng.double(30...150)
            s.language = rng.pick(NanoLanguage.allCases)
            s.displayMode = rng.pick(NanoDisplayMode.allCases)
            s.requirePasscodeLock = rng.bool()
            s.radioRegion = rng.pick(RadioRegion.allCases)
            s.volumeLimit = rng.double(0...1)
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as! [String: Any]
            let removed = Set(object.keys.filter { _ in rng.int(0...2) == 0 })
            for k in removed { object.removeValue(forKey: k) }
            let decoded = try JSONDecoder().decode(
                NanoSettings.self, from: JSONSerialization.data(withJSONObject: object))
            let back = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as! [String: Any]
            for (k, v) in back {
                let want = removed.contains(k) ? defaults[k] : object[k]
                #expect((want as? NSObject) == (v as? NSObject), "key \(k)")
            }
        }
    }

    // B07: playback time was simulated by the store's 0.1 s tick instead of coming
    // from the audio engine, so it ran on while the engine was stalled.
    @MainActor
    @Test("The store's tick never moves playback time; only engine reports do", arguments: PropertySeeds.all)
    func tickLeavesPlaybackTime(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        let store = NanoOSStore(defaults: UserDefaults(suiteName: "BugLedgerTick-\(seed)-\(UUID())")!)
        let tracks = (0..<5).map {
            MusicTrack(id: "t\($0)", title: "T", artist: "", album: "", genre: "", duration: 300, fileName: "t\($0).m4a")
        }
        _ = store.playFromList(tracks, startAt: rng.int(0...4))
        for _ in 0..<200 {
            if rng.int(0...9) == 0 {
                let t = rng.double(0...300)
                store.playback.sync(elapsed: t)
                #expect(store.playbackElapsed == t)
            }
            let before = store.playbackElapsed
            store.tick(dt: rng.double(0.01...0.5))
            #expect(store.playbackElapsed == before)
        }
    }

    // B24: the Fitness title used 健身; the firmware string is 運動.
    @Test("Home titles are the firmware's strings")
    func firmwareTitles() {
        #expect(NanoAppID.fitness.titleZhTW == "運動")
        #expect(Set(NanoAppID.allCases.map(\.titleZhTW)).count == NanoAppID.allCases.count)
    }

    // B12: Reset Settings turned the screen lock off.
    @MainActor
    @Test("Reset keeps the screen lock and display mode, whatever else was set", arguments: PropertySeeds.all)
    func resetKeepsLock(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        let store = NanoOSStore(defaults: UserDefaults(suiteName: "BugLedgerReset-\(seed)-\(UUID())")!)
        for _ in 0..<20 {
            store.settings.requirePasscodeLock = rng.bool()
            store.settings.displayMode = rng.pick(NanoDisplayMode.allCases)
            store.settings.brightness = rng.double(0...1)
            store.settings.clockFace = rng.pick(ClockFaceID.allCases)
            let lock = store.settings.requirePasscodeLock, mode = store.settings.displayMode
            let language = rng.pick(NanoLanguage.allCases)
            store.performReset(language: language)
            #expect(store.settings.requirePasscodeLock == lock)
            #expect(store.settings.displayMode == mode)
            #expect(store.settings.language == language)
            #expect(store.settings.brightness == NanoSettings().brightness)
            #expect(store.settings.clockFace == NanoSettings().clockFace)
        }
    }
}
