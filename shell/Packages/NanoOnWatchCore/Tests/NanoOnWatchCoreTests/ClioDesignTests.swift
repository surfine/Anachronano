import Foundation
import Testing
@testable import NanoOnWatchCore

private func circularDelta(_ a: Double, _ b: Double) -> Double {
    var d = (a - b).truncatingRemainder(dividingBy: 360)
    if d > 180 { d -= 360 }
    if d < -180 { d += 360 }
    return abs(d)
}

@Suite("Clio design light, type and snapshot")
struct ClioDesignTests {

    // MARK: White contrast and brightness inversion

    @Test("White contrast extremes")
    func whiteContrastExtremes() {
        let black = ClioRGB(red: 0, green: 0, blue: 0)
        let white = ClioRGB(red: 1, green: 1, blue: 1)
        #expect(abs(black.whiteContrast - 21) < 0.01)
        #expect(abs(white.whiteContrast - 1) < 0.01)
    }

    @Test("Preset lights meet the white contrast targets")
    func presetLightsMeetTargets() {
        let targets = ClioLightDesign.contrastTargets
        for name in [ClioLightName.dawn, .dusk, .noon, .mist, .mauve, .rose] {
            let contrasts = name.palette.presetsContrasts
            #expect(contrasts.count == 6)
            for (i, target) in targets.enumerated() {
                #expect(abs(contrasts[i] - target) <= 0.1,
                        "\(name.rawValue) stop \(i) contrast \(contrasts[i]) vs \(target)")
            }
        }
    }

    @Test("Night light is dark everywhere")
    func nightLightIsDark() {
        let contrasts = ClioLightName.night.palette.presetsContrasts
        for (i, c) in contrasts.enumerated() {
            #expect(c > 8.7, "night stop \(i) contrast \(c)")
        }
    }

    @Test("Brightness inversion reaches the requested contrast")
    func brightnessInversion() {
        for target in ClioLightDesign.contrastTargets {
            for (hue, sat) in [(20.0, 0.4), (120.0, 0.45), (200.0, 0.3), (280.0, 0.45)] {
                let v = ClioLightDesign.brightness(forWhiteContrast: target, hue: hue, saturation: sat)
                #expect(v >= 0 && v <= 1)
                let color = ClioRGB(hsv: ClioHSV(hue: hue, saturation: sat, value: v))
                #expect(abs(color.whiteContrast - target) <= 0.05,
                        "target \(target) got \(color.whiteContrast)")
            }
        }
    }

    // MARK: Cover light generation

    @Test("Dominant colours produce six stops within contrast targets")
    func gradientFromDominants() {
        let dominants = [
            ClioRGB(red: 0.62, green: 0.28, blue: 0.48),
            ClioRGB(red: 0.35, green: 0.55, blue: 0.42),
            ClioRGB(red: 0.75, green: 0.58, blue: 0.30),
            ClioRGB(red: 0.25, green: 0.30, blue: 0.65),
        ]
        let palette = ClioLightDesign.gradient(fromDominants: dominants)
        #expect(palette.stops.count == 6)
        let baseHue = ClioLightDesign.averageHue(dominants)
        for (i, stop) in palette.stops.enumerated() {
            let contrast = stop.whiteContrast
            #expect(abs(contrast - ClioLightDesign.contrastTargets[i]) <= 0.1,
                    "stop \(i) contrast \(contrast)")
            let hsv = stop.hsv
            #expect(hsv.saturation <= ClioLightDesign.maxSaturation + 0.001,
                    "stop \(i) saturation \(hsv.saturation)")
            let delta = circularDelta(hsv.hue, baseHue)
            #expect(delta >= 10 - 0.6 && delta <= 40 + 0.6,
                    "stop \(i) hue delta \(delta)")
        }
    }

    @Test("Single colour and empty input still generate six stops")
    func gradientEdgeInputs() {
        let single = ClioLightDesign.gradient(fromDominants: [ClioRGB(red: 0.5, green: 0.5, blue: 0.5)])
        #expect(single.stops.count == 6)
        for stop in single.stops {
            #expect(stop.hsv.saturation <= 0.451)
        }
        let empty = ClioLightDesign.gradient(fromDominants: [])
        #expect(empty.stops.count == 6)
    }

    @Test("Palette interpolation and freeze/contrast adjustments")
    func paletteAdjustments() {
        let palette = ClioLightName.dawn.palette
        #expect(palette.color(at: 0) == palette.stops[0])
        #expect(palette.color(at: 1) == palette.stops[5])
        let mid = palette.color(at: 0.24)
        #expect(mid == palette.stops[1])
        let darker = palette.darkening(by: 0.15)
        #expect(darker.stops[0].relativeLuminance < palette.stops[0].relativeLuminance)
        let desat = palette.desaturating(by: 0.2)
        #expect(desat.stops[0].hsv.saturation <= palette.stops[0].hsv.saturation)
        let bokeh = palette.bokehColor(at: 0.5)
        #expect(bokeh.hsv.value >= palette.color(at: 0.5).hsv.value)
    }

    // MARK: Time of day

    @Test("Clock light at the time boundaries")
    func clockTimeBoundaries() {
        let cases: [(Int, Int, ClioLightName)] = [
            (5, 59, .night), (6, 0, .dawn), (11, 59, .dawn),
            (12, 0, .noon), (17, 59, .noon), (18, 0, .night),
        ]
        for c in cases {
            #expect(ClioClockLight.clockPreset(hour: c.0, minute: c.1) == c.2,
                    "\(c.0):\(c.1)")
        }
    }

    @Test("Radio light at the time boundaries")
    func radioTimeBoundaries() {
        let cases: [(Int, Int, ClioLightName)] = [
            (5, 59, .night), (6, 0, .dusk), (11, 59, .dusk),
            (12, 0, .dusk), (17, 59, .dusk), (18, 0, .night),
        ]
        for c in cases {
            #expect(ClioClockLight.radioPreset(hour: c.0, minute: c.1) == c.2,
                    "\(c.0):\(c.1)")
        }
    }

    // MARK: Bokeh

    @Test("Bokeh parameters stay within the specified bounds")
    func bokehBounds() {
        let specs = ClioBokehGenerator.specs(seed: "track-123", count: ClioBokehGenerator.fullScreenCount)
        #expect(specs.count == 40)
        for b in specs {
            #expect(b.diameterPercent >= 10 && b.diameterPercent <= 44)
            #expect(b.opacity >= 0.16 && b.opacity <= 0.32)
            #expect(b.xPercent >= 0 && b.xPercent <= 100)
            #expect(b.yPercent >= 0 && b.yPercent <= 100)
        }
    }

    @Test("Same track ID and count produce identical bokeh")
    func bokehDeterminism() {
        let a = ClioBokehGenerator.specs(seed: "Dreams|Fleetwood Mac|Rumours", count: 10)
        let b = ClioBokehGenerator.specs(seed: "Dreams|Fleetwood Mac|Rumours", count: 10)
        #expect(a == b)
        let c = ClioBokehGenerator.specs(seed: "Another Song", count: 10)
        #expect(a != c)
        let small = ClioBokehGenerator.specs(seed: "x", count: ClioBokehGenerator.widgetSmallCount)
        #expect(small.count == 6)
        let wide = ClioBokehGenerator.specs(seed: "x", count: ClioBokehGenerator.widgetWideCount)
        #expect(wide.count == 10)
    }

    // MARK: Snapshot

    @Test("Light snapshot encodes and decodes unchanged")
    func snapshotRoundTrip() throws {
        let palette = ClioLightDesign.gradient(fromDominants: [ClioRGB(red: 0.7, green: 0.2, blue: 0.4)])
        let snapshot = ClioLightSnapshot(palette: palette, sourceID: "song-42")
        let data = try snapshot.encoded()
        let decoded = ClioLightSnapshot.decoded(from: data)
        #expect(decoded == snapshot)
        #expect(decoded?.palette?.hexStops == palette.hexStops)
        #expect(decoded?.sourceID == "song-42")
    }

    @Test("Missing or malformed snapshot falls back to the default light")
    func snapshotFallback() {
        let missing = ClioLightSnapshot.resolve(data: nil, defaultPreset: .dawn, dark: false)
        #expect(missing.preset == .dawn)
        let malformed = ClioLightSnapshot.resolve(data: Data("not json".utf8), defaultPreset: .dusk, dark: false)
        #expect(malformed.preset == .dusk)
        let wrongStops = ClioLightSnapshot(stops: ["#000000"], sourceID: "dawn")
        let data = try? wrongStops.encoded()
        let fallback = ClioLightSnapshot.resolve(data: data, defaultPreset: .noon, dark: false)
        #expect(fallback.preset == .noon)
        let darkFallback = ClioLightSnapshot.resolve(data: nil, defaultPreset: .dawn, dark: true)
        #expect(darkFallback.preset == .night)
    }

    @Test("Dark mode maps preset lights to night but keeps cover lights")
    func darkModeResolution() throws {
        let presetData = try ClioLightSnapshot(preset: .dawn).encoded()
        let night = ClioLightSnapshot.resolve(data: presetData, defaultPreset: .dawn, dark: true)
        #expect(night.preset == .night)
        let cover = ClioLightSnapshot(palette: ClioLightDesign.gradient(fromDominants: [ClioRGB(red: 0.7, green: 0.3, blue: 0.5)]),
                                      sourceID: "track-9")
        let coverData = try cover.encoded()
        let kept = ClioLightSnapshot.resolve(data: coverData, defaultPreset: .dawn, dark: true)
        #expect(kept == cover)
        #expect(kept.palette?.hexStops == cover.stops)
    }
}
