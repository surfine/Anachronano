import Foundation

// MARK: - Color

/// A colour in sRGB (0...1) used by the ClioPod light system. Pure value type so
/// the app, widgets and watch can share it without SwiftUI.
public struct ClioRGB: Hashable, Codable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = min(1, max(0, red))
        self.green = min(1, max(0, green))
        self.blue = min(1, max(0, blue))
    }

    public init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 0xFF) / 255,
                  green: Double((value >> 8) & 0xFF) / 255,
                  blue: Double(value & 0xFF) / 255)
    }

    public var hexString: String {
        let r = Int((red * 255).rounded())
        let g = Int((green * 255).rounded())
        let b = Int((blue * 255).rounded())
        return String(format: "#%02x%02x%02x", r, g, b)
    }

    /// WCAG relative luminance.
    public var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    /// Contrast ratio of white text (luminance 1) on this colour.
    public var whiteContrast: Double {
        1.05 / (relativeLuminance + 0.05)
    }

    public var hsv: ClioHSV {
        let maxC = max(red, green, blue)
        let minC = min(red, green, blue)
        let delta = maxC - minC
        var hue: Double = 0
        if delta > 0.000_001 {
            if maxC == red {
                hue = ((green - blue) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == green {
                hue = (blue - red) / delta + 2
            } else {
                hue = (red - green) / delta + 4
            }
            hue *= 60
            if hue < 0 { hue += 360 }
        }
        let saturation = maxC <= 0.000_001 ? 0 : delta / maxC
        return ClioHSV(hue: hue, saturation: saturation, value: maxC)
    }

    public init(hsv: ClioHSV) {
        let h = (hsv.hue.truncatingRemainder(dividingBy: 360) + 360)
            .truncatingRemainder(dividingBy: 360)
        let s = min(1, max(0, hsv.saturation))
        let v = min(1, max(0, hsv.value))
        let c = v * s
        let x = c * (1 - abs((h / 60).truncatingRemainder(dividingBy: 2) - 1))
        let m = v - c
        var r = 0.0, g = 0.0, b = 0.0
        switch h {
        case 0..<60: r = c; g = x
        case 60..<120: g = c; r = x
        case 120..<180: g = c; b = x
        case 180..<240: b = c; g = x
        case 240..<300: r = x; b = c
        default: r = c; b = x
        }
        self.init(red: r + m, green: g + m, blue: b + m)
    }

    public func interpolated(to other: ClioRGB, t: Double) -> ClioRGB {
        let k = min(1, max(0, t))
        return ClioRGB(red: red + (other.red - red) * k,
                       green: green + (other.green - green) * k,
                       blue: blue + (other.blue - blue) * k)
    }

    /// Brightens the colour's value by the given fraction (0.12 = +12%).
    public func brightened(by fraction: Double) -> ClioRGB {
        var c = hsv
        c.value = min(1, c.value * (1 + fraction))
        return ClioRGB(hsv: c)
    }

    /// Scales saturation (0.8 = 20% less saturated).
    public func scalingSaturation(by factor: Double) -> ClioRGB {
        var c = hsv
        c.saturation = min(1, max(0, c.saturation * factor))
        return ClioRGB(hsv: c)
    }

    /// Darkens the colour's value (0.85 = 15% darker).
    public func darkening(by fraction: Double) -> ClioRGB {
        var c = hsv
        c.value = min(1, max(0, c.value * (1 - fraction)))
        return ClioRGB(hsv: c)
    }
}

public struct ClioHSV: Hashable, Codable, Sendable {
    public var hue: Double
    public var saturation: Double
    public var value: Double

    public init(hue: Double, saturation: Double, value: Double) {
        self.hue = hue
        self.saturation = saturation
        self.value = value
    }
}

// MARK: - Light palette

public enum ClioLightName: String, CaseIterable, Codable, Sendable {
    case dawn, dusk, noon, mist, night, mauve, rose

    public var stops: [String] {
        switch self {
        case .dawn:
            ["#347095", "#3c78ab", "#4179b8", "#3b68a8", "#2c487d", "#213053"]
        case .dusk:
            ["#5e61b7", "#6d6bbc", "#736dbe", "#665cb6", "#4a3e89", "#332a57"]
        case .noon:
            ["#856442", "#946b49", "#9b6d4c", "#8a5e44", "#634131", "#422c23"]
        case .mist:
            ["#5d6c7c", "#667588", "#69788c", "#5d697b", "#414a57", "#2d313a"]
        case .night:
            ["#3b4b67", "#2f3d57", "#26324a", "#1e293c", "#141b28", "#0c0f14"]
        case .mauve:
            ["#8a5c79", "#95648b", "#986695", "#835986", "#594060", "#392c40"]
        case .rose:
            ["#88605f", "#93696b", "#996b6e", "#885c62", "#663d49", "#462834"]
        }
    }

    public var palette: ClioLightPalette {
        ClioLightPalette(hexStops: stops)!
    }

    /// The white contrast targets the light was designed around.
    public var contrastTargets: [Double] {
        self == .night
            ? [8.8, 10.9, 12.8, 14.6, 17.3, 19.2]
            : ClioLightDesign.contrastTargets
    }
}

public struct ClioLightPalette: Equatable, Sendable {
    /// The stops of every light sit at 0%, 24%, 44%, 64%, 84% and 100%.
    public static let stopPositions: [Double] = [0, 0.24, 0.44, 0.64, 0.84, 1]

    public let stops: [ClioRGB]

    public init?(stops: [ClioRGB]) {
        guard stops.count == 6 else { return nil }
        self.stops = stops
    }

    public init?(hexStops: [String]) {
        guard hexStops.count == 6 else { return nil }
        var colors: [ClioRGB] = []
        for hex in hexStops {
            guard let c = ClioRGB(hex: hex) else { return nil }
            colors.append(c)
        }
        self.stops = colors
    }

    public var hexStops: [String] { stops.map(\.hexString) }

    public func color(at fraction: Double) -> ClioRGB {
        let f = min(1, max(0, fraction))
        let p = Self.stopPositions
        for i in 0..<5 {
            if f >= p[i] && f <= p[i + 1] {
                let span = p[i + 1] - p[i]
                let t = span > 0 ? (f - p[i]) / span : 0
                return stops[i].interpolated(to: stops[i + 1], t: t)
            }
        }
        return f <= 0 ? stops[0] : stops[5]
    }

    /// Bokeh colour at a height: the background there brightened by 12%.
    public func bokehColor(at fraction: Double) -> ClioRGB {
        color(at: fraction).brightened(by: 0.12)
    }

    /// Used when the system asks for Increase Contrast: every stop 15% darker.
    public func darkening(by fraction: Double) -> ClioLightPalette {
        ClioLightPalette(stops: stops.map { $0.darkening(by: fraction) }) ?? self
    }

    /// Used when playback freezes: saturation drops by 20% everywhere.
    public func desaturating(by fraction: Double) -> ClioLightPalette {
        ClioLightPalette(stops: stops.map { $0.scalingSaturation(by: 1 - fraction) }) ?? self
    }

    public var presetsContrasts: [Double] { stops.map(\.whiteContrast) }
}

// MARK: - Light design rules

public enum ClioLightDesign {
    /// White-text contrast ratios for the six stops of a cover light
    /// (0, 24, 44, 64, 84, 100%).
    public static let contrastTargets: [Double] = [5.4, 4.7, 4.5, 5.6, 9.0, 13.0]
    public static let maxSaturation: Double = 0.45
    /// Hue offsets in degrees from the dominant hue, top to bottom.
    public static let hueOffsets: [Double] = [10, 16, 22, 28, 34, 40]
    public static let iceBlueHex = "#8CC4F5"
    public static let frostIceHex = "#D6ECFF"

    /// HSV value that makes a colour of the given hue/saturation reach the
    /// requested white-text contrast ratio.
    public static func brightness(forWhiteContrast target: Double,
                                  hue: Double, saturation: Double) -> Double {
        let clampedTarget = max(1.0, min(21, target))
        let targetL = max(0, 1.05 / clampedTarget - 0.05)
        var lo = 0.0, hi = 1.0
        for _ in 0..<48 {
            let mid = (lo + hi) / 2
            let l = ClioRGB(hsv: ClioHSV(hue: hue, saturation: saturation, value: mid)).relativeLuminance
            if l < targetL { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }

    /// Circular mean of hues weighted by weight (for dominant-colour sampling).
    public static func averageHue(_ colors: [ClioRGB]) -> Double {
        guard !colors.isEmpty else { return 200 }
        var sx = 0.0, sy = 0.0
        for c in colors {
            let hsv = c.hsv
            let weight = max(0.01, hsv.saturation * max(0.05, hsv.value))
            let radians = hsv.hue * .pi / 180
            sx += cos(radians) * weight
            sy += sin(radians) * weight
        }
        if abs(sx) < 0.000_001 && abs(sy) < 0.000_001 { return colors[0].hsv.hue }
        var degrees = atan2(sy, sx) * 180 / .pi
        if degrees < 0 { degrees += 360 }
        return degrees
    }

    /// Turns four dominant cover colours into the six-stop cover light.
    /// Saturation is capped at 45%; hues shift 10–40° down the gradient;
    /// each stop's brightness is solved from the white-text contrast targets.
    public static func gradient(fromDominants dominants: [ClioRGB]) -> ClioLightPalette {
        let colors = dominants.isEmpty ? [ClioRGB(hex: "#5d6c7c")!] : dominants
        let baseHue = averageHue(colors)
        let avgSat = colors.map(\.hsv.saturation).reduce(0, +) / Double(colors.count)
        // Leave a small margin under 45% so 8-bit quantisation never exceeds it.
        let satCap = maxSaturation - 0.01
        let baseSat = min(satCap, max(0.18, avgSat))
        var stops: [ClioRGB] = []
        for i in 0..<6 {
            let hue = (baseHue + hueOffsets[i]).truncatingRemainder(dividingBy: 360)
            let sat = min(satCap, baseSat * (1 - 0.10 * Double(i) / 5))
            let value = brightness(forWhiteContrast: contrastTargets[i], hue: hue, saturation: sat)
            let raw = ClioRGB(hsv: ClioHSV(hue: hue, saturation: sat, value: value))
            // Quantise to the hex value the app will actually draw.
            stops.append(ClioRGB(hex: raw.hexString) ?? raw)
        }
        return ClioLightPalette(stops: stops) ?? ClioLightName.dawn.palette
    }
}

// MARK: - Time of day

public enum ClioClockLight {
    /// Clock, stopwatch, timer: 06:00–11:59 dawn, 12:00–17:59 noon, else night.
    public static func clockPreset(hour: Int, minute: Int) -> ClioLightName {
        let h = normalizedHour(hour)
        if (6...11).contains(h) { return .dawn }
        if (12...17).contains(h) { return .noon }
        return .night
    }

    /// Radio and Podcast: 06:00–17:59 dusk, 18:00–05:59 night.
    public static func radioPreset(hour: Int, minute: Int) -> ClioLightName {
        let h = normalizedHour(hour)
        return (6...17).contains(h) ? .dusk : .night
    }

    public static func clockPreset(for date: Date, calendar: Calendar = .current) -> ClioLightName {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return clockPreset(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
    }

    public static func radioPreset(for date: Date, calendar: Calendar = .current) -> ClioLightName {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return radioPreset(hour: parts.hour ?? 0, minute: parts.minute ?? 0)
    }

    private static func normalizedHour(_ hour: Int) -> Int {
        ((hour % 24) + 24) % 24
    }
}

// MARK: - Bokeh

public struct ClioBokeh: Equatable, Sendable {
    /// Centre position as a percentage of the screen.
    public let xPercent: Double
    public let yPercent: Double
    /// Diameter as a percentage of the screen width (10–44%).
    public let diameterPercent: Double
    /// Opacity (0.16–0.32).
    public let opacity: Double
    /// 0...1 phase for twinkle.
    public let phase: Double
    public let fadeInSeconds: Double
    public let fadeOutSeconds: Double
    public let driftXPercent: Double
    public let driftYPercent: Double
    public let driftPeriodSeconds: Double
}

public enum ClioBokehGenerator {
    public static let fullScreenCount = 40
    public static let watchCount = 16
    public static let widgetSmallCount = 6
    public static let widgetWideCount = 10

    /// Deterministic generator matching the specification's LCG:
    /// seed = (seed * 16807) % 2147483647, value = seed / 2147483647.
    public static func specs(seed key: String, count: Int) -> [ClioBokeh] {
        let n = max(0, min(count, 80))
        var state = Int64(key.utf16.reduce(7) { $0 + Int64($1) }) * 131
        if state == 0 { state = 1 }
        func rnd() -> Double {
            state = (state * 16807) % 2147483647
            if state < 0 { state += 2147483647 }
            return Double(state) / 2147483647
        }
        var out: [ClioBokeh] = []
        out.reserveCapacity(n)
        for _ in 0..<n {
            let diameter = min(44, max(10, 10 + rnd() * 34))
            let centerX = min(100, max(0, rnd() * 100))
            let y = min(100, max(0, rnd() * 100))
            let opacity = min(0.32, max(0.16, 0.16 + rnd() * 0.16))
            let phase = rnd()
            let fadeIn = 3 + rnd() * 4
            let fadeOut = 5 + rnd() * 9
            let driftX = -6 + rnd() * 12
            let driftY = -4 + rnd() * 8
            let driftPeriod = 16 + rnd() * 24
            out.append(ClioBokeh(xPercent: centerX, yPercent: y,
                                 diameterPercent: diameter, opacity: opacity,
                                 phase: phase, fadeInSeconds: fadeIn,
                                 fadeOutSeconds: fadeOut,
                                 driftXPercent: driftX, driftYPercent: driftY,
                                 driftPeriodSeconds: driftPeriod))
        }
        return out
    }
}

// MARK: - Playback light snapshot

/// The six light stops plus the source ID (track ID or preset name) stored in
/// the App Group so widgets, Live Activities and watch widgets read one light
/// without sampling artwork again.
public struct ClioLightSnapshot: Codable, Equatable, Sendable {
    public let stops: [String]
    public let sourceID: String

    public init(stops: [String], sourceID: String) {
        self.stops = stops
        self.sourceID = sourceID
    }

    public init(palette: ClioLightPalette, sourceID: String) {
        self.stops = palette.hexStops
        self.sourceID = sourceID
    }

    public init(preset: ClioLightName) {
        self.init(stops: preset.stops, sourceID: preset.rawValue)
    }

    public var palette: ClioLightPalette? {
        ClioLightPalette(hexStops: stops)
    }

    public var preset: ClioLightName? {
        ClioLightName(rawValue: sourceID)
    }

    public func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public static func decoded(from data: Data) -> ClioLightSnapshot? {
        guard let snapshot = try? JSONDecoder().decode(ClioLightSnapshot.self, from: data),
              snapshot.palette != nil else { return nil }
        return snapshot
    }

    /// Dark mode swaps every preset light to night; a cover light stays as is.
    public func resolved(dark: Bool) -> ClioLightSnapshot {
        guard dark else { return self }
        if let preset, preset != .night, preset != .mauve {
            return ClioLightSnapshot(preset: .night)
        }
        return self
    }

    /// Decodes a stored snapshot; missing or malformed data falls back to the
    /// default preset (night in dark mode).
    public static func resolve(data: Data?, defaultPreset: ClioLightName,
                               dark: Bool) -> ClioLightSnapshot {
        if let data, let decoded = decoded(from: data) {
            return decoded.resolved(dark: dark)
        }
        let fallback = defaultPreset == .mauve ? ClioLightName.dawn : defaultPreset
        return ClioLightSnapshot(preset: dark ? .night : fallback)
    }
}
