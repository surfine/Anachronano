import Foundation
import Testing
@testable import NanoOnWatchCore

struct AmbientLightTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test("Pausing eases the light to a stop in 0.9 s, without a jump")
    func pauseEases() {
        var clock = AmbientClock(start: t0)
        let pause = t0.addingTimeInterval(10)
        clock.set(running: false, at: pause)
        #expect(clock.time(at: pause) == 10)
        #expect(clock.rate(at: pause) == 1)
        #expect(abs(clock.rate(at: pause.addingTimeInterval(0.45)) - 0.5) < 1e-6)
        // Half the 0.9 s ease passes: the area under the eased rate.
        #expect(abs(clock.time(at: pause.addingTimeInterval(0.9)) - 10.45) < 1e-6)
        #expect(clock.time(at: pause.addingTimeInterval(60)) == clock.time(at: pause.addingTimeInterval(0.9)))
        #expect(clock.isStill(at: pause.addingTimeInterval(0.901)))
        #expect(!clock.isStill(at: pause.addingTimeInterval(0.5)))
    }

    @Test("Resuming mid-freeze starts from that moment's rate")
    func interruptible() {
        var clock = AmbientClock(start: t0)
        let pause = t0.addingTimeInterval(10)
        clock.set(running: false, at: pause)
        let resume = pause.addingTimeInterval(0.3)
        let before = clock.time(at: resume)
        let rateBefore = clock.rate(at: resume)
        clock.set(running: true, at: resume)
        #expect(clock.time(at: resume) == before)
        #expect(clock.rate(at: resume) == rateBefore)
        // Never runs backwards, never faster than 1.
        var last = before
        for i in 1...200 {
            let now = resume.addingTimeInterval(Double(i) * 0.01)
            let time = clock.time(at: now)
            #expect(time >= last)
            #expect(clock.rate(at: now) <= 1)
            last = time
        }
        #expect(clock.rate(at: resume.addingTimeInterval(1)) == 1)
    }

    @Test("A breath is at most 6%, in over 1.6 s and out over 2.4 s")
    func breath() {
        #expect(AmbientBreath.level(since: 0) == 0)
        #expect(abs(AmbientBreath.level(since: 1.6) - 0.06) < 1e-9)
        #expect(AmbientBreath.level(since: 4.0) == 0)
        #expect(AmbientBreath.level(lineStarts: [], at: 5) == 0)
        // Lines one second apart never add up past the peak, and the light
        // never changes by more than a sliver between frames.
        let starts = stride(from: 0.0, to: 20, by: 1).map { $0 }
        var last = 0.0
        for i in 0...2000 {
            let level = AmbientBreath.level(lineStarts: starts, at: Double(i) / 100)
            #expect(level <= 0.06 + 1e-9)
            #expect(abs(level - last) < 0.002)
            last = level
        }
    }

    @Test("Light-and-dark changes stay under 3 a second")
    func noFlashing() {
        // A breath is one rise and one fall over 4 s; the scale is one cycle
        // a minute or more.
        #expect(1 / (AmbientBreath.inhale + AmbientBreath.exhale) * 2 < 3)
        #expect(1 / AmbientDrift.period(classical: false, home: false) * 2 < 3)
    }

    @Test("The cover scales between 1.00 and 1.06 and moves slower than the limit")
    func drift() {
        for classical in [false, true] {
            let period = AmbientDrift.period(classical: classical, home: false)
            #expect(period >= 60)
            let limit = AmbientDrift.speedLimit * (classical ? 0.5 : 1)
            var lastScale = AmbientDrift.scale(at: 0, period: period)
            var lastPan = AmbientDrift.panX(at: 0, period: period)
            #expect(abs(lastScale - 1) < 1e-9)
            for i in 1...2000 {
                let t = Double(i) * 0.1
                let scale = AmbientDrift.scale(at: t, period: period)
                let pan = AmbientDrift.panX(at: t, period: period)
                #expect(scale >= 1 - 1e-9 && scale <= 1.06 + 1e-9)
                // The edge of a scaled screen moves half the width × Δscale.
                #expect(abs(scale - lastScale) / 2 / 0.1 + abs(pan - lastPan) / 0.1 <= limit)
                lastScale = scale
                lastPan = pan
            }
        }
        #expect(AmbientDrift.period(classical: true, home: false) == 2 * AmbientDrift.period(classical: false, home: false))
    }

    @Test("The panned cover always reaches both edges of the screen")
    func driftCovers() {
        for classical in [false, true] {
            for home in [false, true] {
                let period = AmbientDrift.period(classical: classical, home: home)
                for i in 0...20000 {
                    let t = Double(i) * 0.05
                    // A cover scaled by s from the centre overhangs each edge by (s - 1) / 2.
                    let overhang = (AmbientDrift.scale(at: t, period: period) - 1) / 2
                    #expect(overhang + 1e-12 >= abs(AmbientDrift.panX(at: t, period: period)))
                }
            }
        }
    }

    @Test("The dots are slowed to the speed limit, classical to half")
    func dots() {
        let specs = ClioBokehGenerator.specs(seed: "nowPlaying", count: 40)
        let aspect = 874.0 / 402
        #expect(AmbientDrift.fastestDot(specs, aspect: aspect) > AmbientDrift.speedLimit)
        let scale = AmbientDrift.dotTimeScale(specs, aspect: aspect)
        #expect(AmbientDrift.fastestDot(specs, aspect: aspect) * scale <= AmbientDrift.speedLimit + 1e-12)
        let classical = AmbientDrift.dotTimeScale(specs, aspect: aspect, limit: AmbientDrift.speedLimit / 2)
        #expect(abs(classical - scale / 2) < 1e-12)
    }

    @Test("The wash keeps white text at 4.5:1 or better, breath included")
    func contrast() {
        let shades = ["#0b0d12", "#3a1f2b", "#20303a"].compactMap { ClioRGB(hex: $0) }
        for shade in shades {
            for brightest in stride(from: 0.0, through: 1.0, by: 0.05) {
              for dots in [0.0, 0.16] {
                let a = AmbientContrast.washOpacity(brightest: brightest, shade: shade, dots: dots)
                // Recompute the brightest the text could sit on: cover, a
                // white dot over it, then the breath.
                func encode(_ l: Double) -> Double { l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055 }
                let cover = encode(brightest)
                let grey = min(1, cover + (1 - cover) * dots + AmbientBreath.peak)
                let mixed = ClioRGB(red: grey * (1 - a) + shade.red * a,
                                    green: grey * (1 - a) + shade.green * a,
                                    blue: grey * (1 - a) + shade.blue * a)
                #expect(1.05 / (mixed.relativeLuminance + 0.05) >= 4.5)
              }
            }
        }
        // A dark cover needs no more than the minimum asked for.
        let dark = ClioRGB(hex: "#0b0d12")!
        #expect(AmbientContrast.washOpacity(brightest: 0.02, shade: dark, minimum: 0.45) == 0.45)
        // A white cover needs over half: 1 − a + 0.04·a ≤ 0.46 in sRGB, a ≥ 0.56.
        #expect(AmbientContrast.washOpacity(brightest: 1, shade: dark) > 0.55)
    }

    @Test("Translucent words (62% white) keep 4.5:1 too")
    func translucentWords() {
        let shade = ClioRGB(hex: "#2a1c30")!
        func encode(_ l: Double) -> Double { l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055 }
        for brightest in stride(from: 0.0, through: 1.0, by: 0.1) {
            let a = AmbientContrast.washOpacity(brightest: brightest, shade: shade, dots: 0.1, textAlpha: 0.62)
            let cover = encode(brightest)
            let grey = min(1, cover + (1 - cover) * 0.1 + AmbientBreath.peak)
            let bg = ClioRGB(red: grey * (1 - a) + shade.red * a, green: grey * (1 - a) + shade.green * a,
                             blue: grey * (1 - a) + shade.blue * a)
            let text = ClioRGB(red: 0.62 + bg.red * 0.38, green: 0.62 + bg.green * 0.38, blue: 0.62 + bg.blue * 0.38)
            #expect((text.relativeLuminance + 0.05) / (bg.relativeLuminance + 0.05) >= 4.5)
            // Never lighter than what full-white text would need.
            #expect(a >= AmbientContrast.washOpacity(brightest: brightest, shade: shade, dots: 0.1) - 1e-6)
        }
    }
}
