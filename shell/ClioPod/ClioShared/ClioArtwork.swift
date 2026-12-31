import NanoOnWatchCore
import SwiftUI

/// Stand-in covers for songs without artwork: a quiet two/three colour gradient
/// seeded by the title and artist, plus the dominant colours used to derive the
/// cover light. Real artwork is drawn by the views that have it.
nonisolated enum ClioArtwork {
    static func seed(title: String, artist: String, album: String = "") -> String {
        (title + "|" + artist + "|" + album).lowercased()
    }

    static func hash(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return h
    }

    static func color(hue: Double, sat: Double, bright: Double) -> ClioRGB {
        ClioRGB(hsv: ClioHSV(hue: hue * 360, saturation: sat, value: bright))
    }

    struct Palette: Sendable {
        var top: ClioRGB
        var bottom: ClioRGB
        var mid: ClioRGB
    }

    static func palette(seed: String) -> Palette {
        let h = hash(seed)
        let hue = Double(h % 360) / 360
        let hue2 = (hue + 0.09).truncatingRemainder(dividingBy: 1)
        let top = color(hue: hue, sat: 0.52, bright: 0.78)
        let mid = color(hue: hue2, sat: 0.48, bright: 0.56)
        let bottom = color(hue: hue2, sat: 0.42, bright: 0.34)
        return Palette(top: top, bottom: bottom, mid: mid)
    }

    /// Four dominant colours derived from the seed, used when a stand-in cover
    /// needs a cover light through the same Core algorithm as real artwork.
    static func dominants(seed: String) -> [ClioRGB] {
        let palette = palette(seed: seed)
        let h = hash(seed)
        let hue = Double(h % 360)
        return [
            palette.top,
            palette.mid,
            palette.bottom,
            ClioRGB(hsv: ClioHSV(hue: (hue + 35).truncatingRemainder(dividingBy: 360),
                                 saturation: 0.40, value: 0.62)),
        ]
    }

    static func lightPalette(seed: String) -> ClioLightPalette {
        ClioLightDesign.gradient(fromDominants: dominants(seed: seed))
    }
}

/// Square cover with only the two allowed radii: 6 pt for list covers under
/// 56 pt and 12 pt for the large Now Playing cover. Never circular, no border.
struct ClioCoverView: View {
    let seed: String
    var cornerRadius: CGFloat = ClioLayout.coverSmallRadius

    var body: some View {
        let p = ClioArtwork.palette(seed: seed)
        LinearGradient(colors: [ClioColor.color(p.top), ClioColor.color(p.mid), ClioColor.color(p.bottom)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .accessibilityHidden(true)
    }
}
