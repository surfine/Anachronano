import NanoOnWatchCore
import Observation
import SwiftUI
import UIKit

/// The nano 7 Home screen: the wallpaper (Core `Nano7Wallpaper`), the dark status bar,
/// pages of 112-pixel icons, page dots. Layout from `PlayerHomeLayout`; each shown app
/// keeps its slot in the firmware order (`Nano7HomeOrder`), so Music is alone on page
/// 1 and Clock and Settings start page 2, as on the original.
///
/// Feel (emulator, docs/NANO7-PHONE-SKIN.md "階段 B"): the pages follow the finger one to
/// one and settle back unless dragged past half a page or flicked; a held icon does not
/// darken; holding it long enough starts jiggle mode (icons move around, the Home button
/// ends it).
struct Nano7HomeScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let canvasHeight: Double
    @State private var drag: CGFloat = 0
    @State private var paging = false
    @AppStorage("nano7.body.color") private var bodyColorID = Nano7BodyColor.defaultID
    @AppStorage(Nano7Wallpaper.defaultsKey) private var wallpaper = 0

    private var shown: Set<PlayerHomeApp> {
        #if DEBUG
        // `-nano7AllHomeApps YES`: every icon, for side-by-side screenshots with the emulator.
        if UserDefaults.standard.bool(forKey: "nano7AllHomeApps") {
            return [.music, .videos, .fitness, .podcasts, .photos, .radio, .clock, .settings]
        }
        #endif
        return PlayerHomeApp.onHomeScreen(hasBooks: !PlayerPodcastModel.shared.library.books.isEmpty)
    }

    var body: some View {
        let layout = PlayerHomeLayout(canvasHeight: canvasHeight)
        let shown = shown
        let perPage = layout.iconsPerPage
        let placements = router.homeOrder.placements(visible: shown)
        let pages = router.homeOrder.pageCount(visible: shown, iconsPerPage: perPage)
        let page = min(router.homePage, pages - 1)
        ZStack(alignment: .topLeading) {
            N7Image(index: Nano7Wallpaper.image(wallpaper, bodyID: bodyColorID))
                .scaledToFill()
                .frame(width: 240, height: canvasHeight, alignment: .top)
                .clipped()
                .accessibilityHidden(true)
            ZStack(alignment: .topLeading) {
                ForEach(placements, id: \.app) { item in
                    let o = layout.iconOrigin(item.slot)
                    let p = item.slot / perPage
                    Nano7HomeIcon(app: item.app, router: router, layout: layout, slot: item.slot) {
                        switch item.app {
                        case .music: router.open(.music)
                        case .settings: router.open(.settings)
                        case .clock: router.open(.clock)
                        case .radio: router.open(.radio)
                        case .fitness: router.open(.fitness)
                        case .videos: router.open(.videos)
                        case .podcasts: router.open(.podcasts)
                        case .photos: router.open(.photos)
                        case .audiobooks: router.open(.audiobooks)
                        case .voiceMemos: router.open(.voiceMemos)
                        default: break
                        }
                    }
                    .offset(x: o.x + 240 * CGFloat(p), y: o.y)
                }
            }
            .offset(x: -240 * CGFloat(page) + drag)
            if pages > 1 {
                HStack(spacing: PlayerHomeLayout.dotPitch - PlayerHomeLayout.dotSize) {
                    // `n7_0193` white dot; the other pages' dots measure 166 on the 59 wallpaper,
                    // i.e. the same dot at about 55 % opacity.
                    ForEach(0..<pages, id: \.self) { p in N7Image(index: 193).opacity(p == page ? 1 : 0.55) }
                }
                .offset(x: layout.firstDotX(pages: pages), y: layout.dotsY)
                .accessibilityHidden(true)
            }
            Nano7DarkStatusBar(playback: playback)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .contentShape(.rect)
        .simultaneousGesture(
            DragGesture(minimumDistance: 10)
                .onChanged { v in
                    if !paging {
                        guard abs(v.translation.width) > abs(v.translation.height) else { return }
                        paging = true
                    }
                    drag = Nano7HomePaging.dragOffset(translation: v.translation.width, page: page, pages: pages)
                }
                .onEnded { v in
                    guard paging else { return }
                    paging = false
                    let target = Nano7HomePaging.settle(page: page, pages: pages, translation: v.translation.width,
                                                        predicted: v.predictedEndTranslation.width)
                    withAnimation(.nano7(Nano7Transitions.homePageSettle)) {
                        router.homePage = target
                        drag = 0
                    }
                },
            including: router.homeEditing ? .subviews : .all
        )
    }
}

struct Nano7HomeIcon: View {
    let app: PlayerHomeApp
    let router: Nano7Router
    let layout: PlayerHomeLayout
    let slot: Int
    let open: () -> Void
    @State private var moved: CGSize = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: app.iconIndex, width: PlayerHomeLayout.iconSize, height: PlayerHomeLayout.iconSize)
            Text(Nano7Assets.shared.string(app.labelKey, app.englishLabel))
                .nano7Text(bold: true, size: 17, color: .white, shadow: Color(white: 0.1))
                .lineLimit(1)
                .fixedSize()
                .frame(width: PlayerHomeLayout.iconSize)
                .offset(y: PlayerHomeLayout.labelCapTopOffset + Nano7TextMetrics.capTopToBoxTop(size: 17))
        }
        .frame(width: PlayerHomeLayout.iconSize, height: PlayerHomeLayout.iconWithLabelHeight, alignment: .topLeading)
        .contentShape(.rect)
        .modifier(Nano7Jiggle(active: router.homeEditing))
        .offset(moved)
        .zIndex(moved == .zero ? 0 : 1)
        .onTapGesture { if !router.homeEditing { open() } }
        .onLongPressGesture(minimumDuration: PlayerHomeLayout.jiggleHold) {
            // The icons start to jiggle: one light tap, like the iPhone's own Home Screen.
            if !router.homeEditing { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
            // No transition: the OS starts the swing at once (Core `PixoJiggle`).
            router.homeEditing = true
        }
        .gesture(router.homeEditing ? moveGesture : nil)
        .accessibilityElement()
        .accessibilityLabel(Nano7Assets.shared.string(app.labelKey, app.englishLabel))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }

    /// Jiggle mode: drag the icon; dropped over another slot of this page, the two swap.
    private var moveGesture: some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { v in moved = v.translation }
            .onEnded { v in
                let origin = layout.iconOrigin(slot)
                let centre = CGPoint(x: origin.x + PlayerHomeLayout.iconSize / 2 + v.translation.width,
                                     y: origin.y + PlayerHomeLayout.iconSize / 2 + v.translation.height)
                let target = layout.slot(at: centre, page: slot / layout.iconsPerPage)
                withAnimation(.nano7(Nano7Transitions.homeIconDrop)) {
                    if let target { router.moveIcon(app, toSlot: target) }
                    moved = .zero
                }
            }
    }
}

/// The firmware's icon jiggle (Core `PixoJiggle`): ±2.02° every 125 ms and a whole-pixel
/// x/y shake every 62 ms, both linear and looping, from a random start offset per icon.
/// On and off at once, with no transition.
struct Nano7Jiggle: ViewModifier {
    let active: Bool
    @State private var startMS = 0
    @State private var dx: [Double] = []
    @State private var dy: [Double] = []
    @State private var epoch = Date()

    func body(content: Content) -> some View {
        TimelineView(.animation(paused: !active)) { context in
            let ms = context.date.timeIntervalSince(epoch) * 1000
            let on = active && dx.count == PixoJiggle.offsetKeyframeCount
            content
                .rotationEffect(.degrees(on ? PixoJiggle.rotation(startMS: startMS, atMS: ms) : 0))
                .offset(x: on ? PixoJiggle.value(dx, stepMS: PixoJiggle.offsetStepMS, startMS: startMS, atMS: ms) : 0,
                        y: on ? PixoJiggle.value(dy, stepMS: PixoJiggle.offsetStepMS, startMS: startMS, atMS: ms) : 0)
        }
        .onChange(of: active, initial: true) { _, on in
            guard on else { return }
            epoch = Date()
            startMS = PixoJiggle.startOffsetMS(random: Int.random(in: 0..<1000))
            let n = PixoJiggle.offsetKeyframeCount
            dx = (0..<n).map { _ in Double(PixoJiggle.offsetComponent(random: Int.random(in: 0..<1000))) }
            dy = (0..<n).map { _ in Double(PixoJiggle.offsetComponent(random: Int.random(in: 0..<1000))) }
        }
    }
}

/// Text box offsets: SwiftUI places a line by its box, the nano by the cap top.
enum Nano7TextMetrics {
    /// From a text box's top to the cap top, negated (so `offset(y: capTop + this)`
    /// puts the cap top at `capTop`). Helvetica: ascent 0.77 em, cap height 0.717 em,
    /// so the cap top is (0.77 − 0.717) em below the box top.
    static func capTopToBoxTop(size: CGFloat) -> CGFloat {
        -(0.770 - 0.717) * size - 2
    }
}

// MARK: - Status bars

/// The Home screen's status bar: time centred in white, white battery on the right.
/// The time is the iPhone's; the battery level is the iPhone's.
struct Nano7DarkStatusBar: View {
    let playback: PlayerPlayback

    var body: some View {
        ZStack(alignment: .topLeading) {
            TimelineView(.everyMinute) { context in
                Text(Nano7Clock.string(context.date))
                    .nano7Text(bold: true, size: 17, color: .white, shadow: Color(white: 0.1))
                    .fixedSize()
                    .frame(width: 240)
                    .offset(y: 6 + Nano7TextMetrics.capTopToBoxTop(size: 17))
            }
            // Guide figure (Now Playing): a white ▶ beside the battery on the dark bar
            // (ipod_glyphs.ttf U+25B6 / U+F7FF), not the light bar's blue bitmap.
            if let n = playback.nowPlaying {
                Text(n.isPlaying ? "\u{25B6}" : "\u{F7FF}")
                    .font(Nano7Assets.shared.glyphFont(size: 12))
                    .foregroundStyle(.white)
                    .shadow(color: Color(white: 0.15), radius: 0, x: 0, y: 1)
                    .fixedSize()
                    .frame(width: 14, height: 26)
                    .offset(x: 190)
            }
            if Nano7WalkStatus.shared.isCounting {
                Nano7WalkStatusIcon(color: .white, shadow: Color(white: 0.15))
                    .offset(x: 156, y: 6)
            }
            Nano7WhiteBattery()
                .offset(x: 209, y: 7)
        }
        .frame(width: 240, height: 26, alignment: .topLeading)
        .allowsHitTesting(false)
        // The original's VoiceOver name for the bar (SilverDB 0x0dad0b06).
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_0b06, "status bar item")))
    }
}

/// The light title bar of the apps: `n7_0006` gradient, title on the left, the
/// green battery image on the right (`n7_0010`…`n7_0032`).
struct Nano7TitleBar: View {
    let title: String
    let playback: PlayerPlayback

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 6, width: 240, height: PlayerListMetrics.titleBarHeight)
            Text(title)
                .nano7Text(bold: true, size: 17, color: Color(white: 0.1), shadow: Color.white.opacity(0.6))
                .lineLimit(1)
                .frame(maxWidth: Nano7WalkStatus.shared.isCounting ? 132 : 160, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .offset(x: PlayerListMetrics.titleX, y: 7 + Nano7TextMetrics.capTopToBoxTop(size: 17))
            if Nano7WalkStatus.shared.isCounting {
                Nano7WalkStatusIcon(color: Color(white: 0.1), shadow: Color.white.opacity(0.6))
                    .offset(x: 156, y: 6)
            }
            Nano7PlayStateIcon(playback: playback)
                .offset(x: 184, y: -1)
            Nano7BatteryReader { level in
                N7Image(index: PlayerBattery.lightBarImageIndex(level: level))
            }
            .offset(x: PlayerListMetrics.batteryOrigin.x, y: PlayerListMetrics.batteryOrigin.y)
        }
        .frame(width: 240, height: PlayerListMetrics.titleBarHeight, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isHeader)
    }
}

/// The step-counting shoe of the status bar (guide p.6, p.35: "The Walk icon appears in
/// the status bar while steps are being counted"). The 1.1.2 firmware has no standalone
/// status bitmap for it; its white shoe inside the red Walk tile `n7_1387` has the
/// guide's silhouette (inferred: cut out at runtime from that bitmap), tinted for the
/// dark bar (white) or the light title bar (dark grey).
@MainActor
enum Nano7StepGlyph {
    static let shoe: UIImage? = makeShoe()

    private static func makeShoe() -> UIImage? {
        guard let src = Nano7Assets.shared.image(1387)?.cgImage else { return nil }
        let w = src.width, h = src.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
        var mask = [UInt8](repeating: 0, count: w * h)
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let a = Double(pixels[i + 3]) / 255
                let g = Double(pixels[i + 1]) / 255
                let b = Double(pixels[i + 2]) / 255
                // The tile's red and its pink highlight have g,b ≤ 0.6; the shoe is
                // white (g,b ≈ 1), with pink antialiasing only on its edge.
                let v = max(0, min(1, (min(g, b) - 0.75) / 0.2)) * a
                mask[y * w + x] = UInt8((v * 255).rounded())
                if v >= 0.5 {
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let cw = maxX - minX + 1, ch = maxY - minY + 1
        var out = [UInt8](repeating: 0, count: cw * ch * 4)
        for y in 0..<ch {
            for x in 0..<cw {
                let a = mask[(minY + y) * w + minX + x]
                let i = (y * cw + x) * 4
                out[i] = a; out[i + 1] = a; out[i + 2] = a; out[i + 3] = a
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let img = CGImage(width: cw, height: ch, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cw * 4,
                                space: cs, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        return UIImage(cgImage: img)
    }
}

struct Nano7WalkStatusIcon: View {
    let color: Color
    var shadow: Color = .clear

    var body: some View {
        if let img = Nano7StepGlyph.shoe {
            Image(uiImage: img)
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .foregroundStyle(color)
                .frame(width: img.size.width, height: img.size.height)
                .shadow(color: shadow, radius: 0, x: 0, y: 1)
        }
    }
}

/// ▶ while playing, ❚❚ while paused (user guide, "Status icons"); nothing otherwise.
struct Nano7PlayStateIcon: View {
    let playback: PlayerPlayback

    var body: some View {
        if playback.isRadio {
            // Radio on: the blue antenna of the 21x27 status-icon family (`n7_1510`);
            // live-paused, the pause icon.
            N7Image(index: playback.radio.isPaused ? 1231 : 1510)
        } else if let n = playback.nowPlaying {
            N7Image(index: n.isPlaying ? 1232 : 1231)
        }
    }
}

/// The Home screen battery: a white 24x12 outline with a nub, drawn as on the
/// emulator capture (no firmware bitmap matched it). Filled to the iPhone's level.
struct Nano7WhiteBattery: View {
    var body: some View {
        Nano7BatteryReader { level in
            ZStack(alignment: .topLeading) {
                Rectangle().stroke(Color.white, lineWidth: 1).frame(width: 23, height: 11).offset(x: 0.5, y: 0.5)
                Rectangle().fill(Color.white).frame(width: 20 * level, height: 8).offset(x: 2, y: 2)
                Rectangle().fill(Color.white).frame(width: 2, height: 4).offset(x: 24, y: 4)
            }
            .frame(width: 26, height: 12, alignment: .topLeading)
            .shadow(color: Color(white: 0.15), radius: 0, x: 0, y: 1)
        }
    }
}

/// Reads the iPhone battery level (1 in the Simulator, which reports none).
struct Nano7BatteryReader<Content: View>: View {
    @ViewBuilder let content: (Double) -> Content
    @State private var level: Double = Nano7BatteryReader.read()

    var body: some View {
        content(level)
            .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
                level = Self.read()
            }
    }

    static func read() -> Double {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let l = Double(UIDevice.current.batteryLevel)
        return l < 0 ? 1 : l
    }
}

enum Nano7Clock {
    /// Settings › General › Date & Time › 24-Hour Clock (set by `Nano7ClockModel`).
    @MainActor static var use24Hour = false

    /// "12:00 AM" in English, "上午12:00" in Traditional Chinese; "09:41" in 24-hour.
    @MainActor static func string(_ date: Date) -> String {
        #if DEBUG
        // `-nano7FixedTime "12:00 AM"`: the emulator captures' time, for pixel comparisons.
        if let fixed = UserDefaults.standard.string(forKey: "nano7FixedTime") { return fixed }
        #endif
        let f = DateFormatter()
        f.locale = Locale(identifier: Nano7Assets.shared.language == "zh_TW" ? "zh_TW" : "en_US")
        f.setLocalizedDateFormatFromTemplate(use24Hour ? "HHmm" : "hmm")
        // The firmware Helvetica has no narrow no-break space (U+202F) before "AM".
        return f.string(from: date).replacingOccurrences(of: "\u{202F}", with: " ")
    }

    /// "3:07" for a song position.
    static func duration(_ t: TimeInterval) -> String {
        let s = Int(max(0, t.isFinite ? t : 0))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
