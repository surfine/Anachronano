import Foundation

// The ambient playback light behind Now Playing and the home screen: pure
// timing and colour rules, so the comfort limits can be tested without drawing.
//
// Comfort limits (docs/cliopod/ambient-light.html, 舒服的規則):
// - nothing moves faster than 2% of the screen width per second (classical: 1%);
// - one brightness change is at most 6%;
// - white text over the light keeps a contrast of at least 4.5:1.

// MARK: - Clock

/// The light's own time. Pausing does not stop it dead: its rate eases from
/// 1 to 0 over `freezeDuration`, and back to 1 over `resumeDuration` on
/// resume, so the light slows to a stop like something with weight. A change
/// in the middle of an ease starts from the rate of that moment, so the time
/// never jumps and its rate never jumps.
public struct AmbientClock: Equatable, Sendable {
    public static let freezeDuration: TimeInterval = 0.9
    public static let resumeDuration: TimeInterval = 0.6

    private var anchorDate: Date
    private var anchorTime: TimeInterval
    private var fromRate: Double
    private var toRate: Double
    private var duration: TimeInterval

    public init(start: Date, running: Bool = true) {
        anchorDate = start
        anchorTime = 0
        fromRate = running ? 1 : 0
        toRate = fromRate
        duration = 0
    }

    /// Seconds of light time at `date`.
    public func time(at date: Date) -> TimeInterval {
        let dt = max(0, date.timeIntervalSince(anchorDate))
        guard duration > 0 else { return anchorTime + toRate * dt }
        if dt <= duration {
            let x = dt / duration
            // ∫ fromRate + (toRate − fromRate)·smoothstep, smoothstep = 3x² − 2x³.
            return anchorTime + duration * (fromRate * x + (toRate - fromRate) * (x * x * x - x * x * x * x / 2))
        }
        return anchorTime + duration * (fromRate + toRate) / 2 + toRate * (dt - duration)
    }

    /// How fast light time runs at `date`: 0 stopped, 1 normal.
    public func rate(at date: Date) -> Double {
        let dt = max(0, date.timeIntervalSince(anchorDate))
        guard duration > 0, dt < duration else { return toRate }
        let x = dt / duration
        return fromRate + (toRate - fromRate) * (x * x * (3 - 2 * x))
    }

    /// True once the light has come to a stop and stays there.
    public func isStill(at date: Date) -> Bool {
        toRate == 0 && rate(at: date) == 0
    }

    /// Eases towards running (`true`) or stopped, from wherever it is at `date`.
    public mutating func set(running: Bool, at date: Date) {
        let target: Double = running ? 1 : 0
        guard target != toRate else { return }
        let time = time(at: date)
        let rate = rate(at: date)
        anchorDate = date
        anchorTime = time
        fromRate = rate
        toRate = target
        // A shorter ease when only part of the way is left.
        duration = (running ? Self.resumeDuration : Self.freezeDuration) * abs(target - rate)
    }
}

// MARK: - Breath

/// A synced lyric line's breath: the light brightens by `peak` over `inhale`
/// seconds as the line begins, then settles over `exhale`. One breath a line,
/// never more than `peak` in all; a line that comes before the last breath
/// has settled picks up from where that breath is, so nothing jumps.
public enum AmbientBreath {
    public static let peak = 0.06
    public static let inhale: TimeInterval = 1.6
    public static let exhale: TimeInterval = 2.4

    /// The breath `dt` seconds after a line began.
    public static func level(since dt: TimeInterval) -> Double {
        guard dt >= 0 else { return 0 }
        if dt < inhale { return peak * smooth(dt / inhale) }
        if dt < inhale + exhale { return peak * (1 - smooth((dt - inhale) / exhale)) }
        return 0
    }

    /// The breath at song time `t`, for lines beginning at `starts` (ascending).
    /// Empty `starts` (no synced lyrics) is no breath.
    public static func level(lineStarts starts: [TimeInterval], at t: TimeInterval) -> Double {
        var level = 0.0
        var i = starts.lastIndex(where: { $0 <= t })
        while let index = i {
            let dt = t - starts[index]
            if dt >= inhale + exhale { break }
            level = max(level, Self.level(since: dt))
            i = index > 0 ? index - 1 : nil
        }
        return level
    }

    private static func smooth(_ x: Double) -> Double {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }
}

// MARK: - Drift

/// The blurred cover's slow movement: a scale between 1.00 and 1.06 and a
/// small sideways pan, each on a period of a minute or more.
public enum AmbientDrift {
    /// Base period of the cover's breathing scale.
    public static let period: TimeInterval = 72
    /// Sideways pan, as a fraction of the screen width either way.
    public static let pan = 0.02
    /// The fastest anything may move, as a fraction of the screen width per second.
    public static let speedLimit = 0.02

    /// Period for a song: classical twice as long, the home screen half as long again.
    public static func period(classical: Bool, home: Bool) -> TimeInterval {
        period * (classical ? 2 : 1) * (home ? 1.5 : 1)
    }

    /// Cover scale at light time `t`: starts at 1.00, peaks at 1.06, and is
    /// never less than the pan needs, so the cover always reaches both edges.
    public static func scale(at t: TimeInterval, period: TimeInterval) -> Double {
        max(1.03 - 0.03 * cos(2 * .pi * t / period), 1 + 2 * abs(panX(at: t, period: period)))
    }

    /// Cover pan at light time `t`, as a fraction of the width. Its own
    /// period, so the movement does not repeat with the scale's.
    public static func panX(at t: TimeInterval, period: TimeInterval) -> Double {
        pan * sin(2 * .pi * t / (period * 1.37))
    }

    /// The fastest the light's dots move, in screen widths per second, at time
    /// rate 1, on a screen `aspect` (height ÷ width) tall.
    public static func fastestDot(_ specs: [ClioBokeh], aspect: Double) -> Double {
        specs.map { b in
            let w = 2 * .pi / b.driftPeriodSeconds
            let x = abs(b.driftXPercent) / 100 * w
            let y = abs(b.driftYPercent) / 100 * aspect * w
            return (x * x + y * y).squareRoot()
        }.max() ?? 0
    }

    /// The time rate for the dots that keeps them inside `limit` (screen
    /// widths per second): 1 when they are already slow enough.
    public static func dotTimeScale(_ specs: [ClioBokeh], aspect: Double, limit: Double = speedLimit) -> Double {
        let fastest = fastestDot(specs, aspect: aspect)
        guard fastest > limit else { return 1 }
        return limit / fastest
    }
}

// MARK: - Contrast

/// How dark the wash over the light must be for white text on it.
public enum AmbientContrast {
    /// The text's contrast target, a little over WCAG's 4.5:1 so rounding
    /// never drops a pixel below it.
    public static let target = 4.6

    /// The strongest a light dot is drawn (`ClioBokeh.opacity` at most 0.32).
    public static let dotOpacity = 0.32

    /// Opacity of `shade` laid over a background whose brightest part has
    /// relative luminance `brightest`, with white dots on it up to `dots`
    /// opacity, brightened by `boost` (a breath), so white text on top keeps
    /// `target`. Never less than `minimum`. Text drawn as translucent white
    /// (`textAlpha` below 1, the home screen's unselected words) is mixed with
    /// the background it sits on, and needs a darker background to keep it.
    public static func washOpacity(brightest: Double, shade: ClioRGB, dots: Double = 0,
                                   boost: Double = AmbientBreath.peak, textAlpha: Double = 1,
                                   minimum: Double = 0, target: Double = target) -> Double {
        let grey = brightestGrey(brightest: brightest, dots: dots, boost: boost)
        func ratio(_ a: Double) -> Double {
            let mixed = ClioRGB(red: grey * (1 - a) + shade.red * a,
                                green: grey * (1 - a) + shade.green * a,
                                blue: grey * (1 - a) + shade.blue * a)
            let text = ClioRGB(red: textAlpha + mixed.red * (1 - textAlpha),
                               green: textAlpha + mixed.green * (1 - textAlpha),
                               blue: textAlpha + mixed.blue * (1 - textAlpha))
            return (text.relativeLuminance + 0.05) / (mixed.relativeLuminance + 0.05)
        }
        guard ratio(minimum) < target else { return minimum }
        guard ratio(1) >= target else { return 1 }
        var low = minimum, high = 1.0
        for _ in 0..<24 {
            let mid = (low + high) / 2
            if ratio(mid) >= target { high = mid } else { low = mid }
        }
        return high
    }

    /// The brightest the light can get under the wash, as an sRGB grey:
    /// the cover, a white dot over it, then the breath.
    public static func brightestGrey(brightest: Double, dots: Double = 0, boost: Double = AmbientBreath.peak) -> Double {
        func encode(_ linear: Double) -> Double {
            linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
        }
        let cover = encode(min(1, max(0, brightest)))
        let dotted = cover + (1 - cover) * min(1, max(0, dots))
        return min(1, dotted + boost)
    }
}
