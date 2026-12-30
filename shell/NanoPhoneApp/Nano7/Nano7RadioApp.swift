import NanoOnWatchCore
import SwiftUI

enum Nano7RadioRoute: Hashable {
    case menu, localStations, favourites, tagged, recent
}

/// The nano 7 Radio (user guide 2015 ch. 6, pp.29–33; firmware 1.1.2 bitmaps and
/// SilverDB strings). The root is the radio's Now Playing screen: RDS lines, the blue
/// panel with the frequency, the Live Pause controls (tap to show), the tuner and
/// ⏮ ■ ⏭. Geometry measured from the guide's p.29 figure scaled to 240×432, bitmap
/// sizes from the firmware; see docs/NANO7-PHONE-SKIN.md「日用 3：廣播」for what is inferred.
struct Nano7RadioApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let radio: PlayerRadio
    let canvasHeight: Double

    var body: some View {
        Nano7Stack(router: router, stack: router.radioStack, canvasHeight: canvasHeight) {
            Nano7RadioTuner(router: router, playback: playback, radio: radio, canvasHeight: canvasHeight)
        } screen: { route in
            Group {
                switch route {
                case .menu: Nano7RadioMenu(router: router, playback: playback)
                case .localStations: Nano7RadioLocalStations(router: router, playback: playback, radio: radio)
                case .favourites: Nano7RadioFavourites(router: router, playback: playback, radio: radio)
                case .tagged: Nano7RadioSongs(router: router, playback: playback, radio: radio, tagged: true)
                case .recent: Nano7RadioSongs(router: router, playback: playback, radio: radio, tagged: false)
                }
            }
            .frame(width: 240, height: canvasHeight, alignment: .topLeading)
            .background(Color.white)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.black)
        .onAppear {
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "nano7RadioDemo") { radio.loadDemoStations(); return }
            #endif
            radio.refreshIfStale()
        }
    }
}

private func s(_ key: UInt32, _ en: String) -> String { Nano7Assets.shared.string(key, en) }

private func clockLabel(_ t: TimeInterval, negative: Bool) -> String {
    let l = LivePauseBar.label(t)
    return String(format: negative ? s(0x0dad_1066, "-%02d:%02d") : s(0x0dad_1065, "%02d:%02d"), l.minutes, l.seconds)
}

// MARK: - Now Playing (tuner)

struct Nano7RadioTuner: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let radio: PlayerRadio
    let canvasHeight: Double
    @State private var showsControls = false
    @State private var dragBase: Double?
    @State private var dragFreq: Double?
    @State private var knob: Double?
    @State private var marquee = 0

    /// Header 0–92 (`n7_1483` opaque rows), tuner 48 and controls 79 at the bottom; the
    /// blue panel (`n7_1484`, 212 at 432) takes the rest.
    private static let blueTop: Double = 92
    private var tunerTop: Double { canvasHeight - 79 - 48 }
    private var blueHeight: Double { tunerTop - Self.blueTop }

    var body: some View {
        let state = radio.state
        ZStack(alignment: .topLeading) {
            Color.black
            N7Image(index: 1484, width: 240, height: blueHeight).offset(y: Self.blueTop)
            frequencyDigits(dragFreq ?? state.frequencyMHz)
            statusLine
            // Tap the screen: show / hide the Live Pause controls (p.29), or stop scanning.
            Color.clear
                .frame(width: 240, height: blueHeight)
                .contentShape(.rect)
                .offset(y: Self.blueTop)
                .onTapGesture {
                    if radio.isScanning { radio.stopScan(); return }
                    guard radio.isOn else { return }
                    withAnimation(.nano7(showsControls ? Nano7Transitions.radioControlsHide : Nano7Transitions.radioControlsShow)) { showsControls.toggle() }
                }
                .accessibilityLabel(s(0x0dad_1056, "Double-tap for additional controls"))
            if let station = state.currentStation, !showsControls {
                // ☆ / ★ (p.30 "Save an FM station as a favorite": the icon changes).
                Button { radio.toggleFavourite() } label: {
                    N7Image(index: state.isCurrentPreset ? 1495 : 1494).padding(8)
                }
                .buttonStyle(.plain)
                .offset(x: 201, y: 151)
                .accessibilityLabel(s(state.isCurrentPreset ? 0x0dad_105f : 0x0dad_105d, "Favourite"))
                .id(station.id)
            }
            if showsControls, radio.isOn {
                livePauseControls.transition(.opacity).offset(y: Self.blueTop)
            }
            N7Image(index: 1483).nano7Metal(.radioHeader, height: 118).allowsHitTesting(false)
            header
            tuner.offset(y: tunerTop)
            transport.offset(y: canvasHeight - 79)
            Nano7DarkStatusBar(playback: playback)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .clipped()
        .onChange(of: radio.isOn) { _, on in if !on { showsControls = false } }
    }

    // MARK: RDS lines

    private var header: some View {
        let state = radio.state
        let song = state.nowPlayingSong
        let station = state.currentStation?.name ?? ""
        return ZStack(alignment: .topLeading) {
            // Guide p.28 figure: artist regular 15 ("Sam Smith" 72 px of ink; Helvetica
            // 15: 73), song bold 16 ("Stay With Me" 101; Bold 16: 100), station regular
            // (cut off in the figure; same as the artist, inferred); baselines 44, 61, 78
            // as in Music's Now Playing band.
            VStack(spacing: 0) {
                Nano7MarqueeText(text: song?.artist ?? "", bold: false, size: 15, color: Color(white: 0.62),
                                 width: 200, alignment: .center, trigger: marquee)
                    .frame(height: 17)
                Nano7MarqueeText(text: song?.title ?? station, bold: true, size: 16, color: .white,
                                 width: 200, alignment: .center, trigger: marquee)
                    .frame(height: 17)
                Nano7MarqueeText(text: song == nil ? "" : station, bold: false, size: 15, color: Color(white: 0.8),
                                 width: 228, alignment: .center, trigger: marquee)
                    .frame(height: 17)
            }
            .lineLimit(1)
            .frame(width: 240, height: PlayerNowPlayingLayout.textBandHeight)
            .offset(y: PlayerNowPlayingLayout.textBandTop)
            // The tag icon marks a song that can be tagged (p.32); blue once tagged.
            if let song {
                Button { Task { await radio.tagCurrentSong() } } label: {
                    N7Image(index: state.isTagged(song) ? 1493 : 1492).padding(6)
                }
                .buttonStyle(.plain)
                .offset(x: -1, y: 45)
                .accessibilityLabel(s(0x0dad_1053, "Tag"))
            }
        }
        .frame(width: 240, height: Self.blueTop, alignment: .topLeading)
        .contentShape(.rect)
        .simultaneousGesture(
            DragGesture(minimumDistance: PlayerMarquee.minSwipe).onEnded { v in
                if PlayerMarquee.isLightSwipe(dx: v.translation.width, dy: v.translation.height) { marquee += 1 }
            }
        )
    }

    // MARK: Frequency

    /// "101.9" in the firmware's large digits (`n7_0252`–`0261`, point `0262`), right
    /// edge at x 189, glyph tops at y 160; "MHz" (`n7_0264`) after it (guide figure).
    private func frequencyDigits(_ f: Double) -> some View {
        let text = String(format: "%.1f", f)
        let images: [Int] = text.map { $0 == "." ? 262 : 252 + Int(String($0))! }
        let width = images.reduce(0.0) { $0 + ($1 == 262 ? 12 : 41) }
        return ZStack(alignment: .topLeading) {
            HStack(spacing: 0) { ForEach(Array(images.enumerated()), id: \.offset) { N7Image(index: $0.element) } }
                .offset(x: 189 - width, y: 159)
            N7Image(index: 264).offset(x: 198, y: 207)
        }
        .allowsHitTesting(false)
        .accessibilityElement()
        .accessibilityLabel("\(text) \(s(0x0dad_1036, "MHz"))")
    }

    /// "Scanning" while ⏮/⏭ is held, "No Radio Signal" when the station does not play.
    @ViewBuilder
    private var statusLine: some View {
        let text: String? = radio.isScanning || (radio.isRefreshing && radio.state.dialStations.isEmpty)
            ? s(0x0dad_102b, "Scanning")
            : radio.noSignal ? s(0x0dad_104b, "No Radio Signal") : nil
        if let text, !showsControls {
            Text(text)
                .nano7Text(bold: true, size: 17, color: .white, shadow: Color(white: 0, opacity: 0.6))
                .frame(width: 240)
                .offset(y: Self.blueTop + blueHeight - 52)
                .allowsHitTesting(false)
        }
    }

    // MARK: Live Pause controls (p.31)

    private var livePauseControls: some View {
        let bar = LivePauseBar(recorded: radio.recorded, behind: knob.map { radio.recorded * (1 - $0) } ?? radio.behind)
        let can = radio.canLivePause && radio.livePauseEnabled
        return ZStack(alignment: .topLeading) {
            N7Image(index: 1487).nano7Metal(.radioOverlay, height: 151)
            // Guide p.28 figure: "00:43" 37 px, "-00:00" 42 px of ink = Bold 14 (36, 41);
            // the remaining time's advance ends at x 226.
            Text(clockLabel(bar.position, negative: false))
                .nano7Text(bold: true, size: 14, color: .white)
                .offset(x: 11, y: 19)
            Text(clockLabel(bar.behind, negative: true))
                .nano7Text(bold: true, size: 14, color: .white)
                .frame(width: 80, alignment: .trailing)
                .offset(x: 146, y: 19)
            slider(bar, enabled: can).offset(y: 47)
            controlRow(bar, enabled: can).offset(y: 78)
        }
        .frame(width: 240, height: 151, alignment: .topLeading)
    }

    /// Track `n7_1346`–`1351` (dark | light, 10 high), knob `n7_1352`.
    private func slider(_ bar: LivePauseBar, enabled: Bool) -> some View {
        let x0 = 10.0, w = 220.0
        let kx = x0 + w * bar.fraction
        return ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                N7Image(index: 1349)
                N7Image(index: 1351, width: max(0, kx - x0 - 7), height: 10)
                N7Image(index: 1348, width: max(0, x0 + w - kx - 7), height: 10)
                N7Image(index: 1347)
            }
            .offset(x: x0, y: 0)
            if enabled { Nano7MetalLayer(part: .track(fill: kx - x0), size: CGSize(width: w, height: 10)).offset(x: x0) }
            Nano7MetalKnob(style: .volume).offset(x: kx - 22.5, y: 5 - 24.5)
                .transformEnvironment(\.nano7MetalVeiled) { $0 = $0 || !enabled }
        }
        .frame(width: 240, height: 30, alignment: .topLeading)
        .contentShape(.rect)
        .opacity(enabled ? 1 : 0.5)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    guard enabled, bar.recorded > 0 else { return }
                    Nano7ControlDrag.isActive = true
                    knob = min(1, max(0, (v.location.x - x0) / w))
                }
                .onEnded { _ in
                    Nano7ControlDrag.isActive = false
                    if let k = knob { radio.setBehind(bar.behind(atFraction: k)) }
                    knob = nil
                }
        )
        .accessibilityLabel(s(0x0dad_1064, "Live Pause Bar"))
    }

    private func controlRow(_ bar: LivePauseBar, enabled: Bool) -> some View {
        let canBack = enabled && bar.behind < bar.recorded - 0.5
        let canForward = enabled && !bar.isLive
        return ZStack(alignment: .topLeading) {
            Button { radio.skipBack() } label: { Nano7MetalIcon(index: canBack ? 1505 : 1506) }
                .buttonStyle(Nano7IconPressStyle()).disabled(!canBack)
                .offset(x: 28 - 18.5, y: 19 - 19.5)
                .accessibilityLabel(s(0x0dad_1063, "Skip back thirty seconds"))
            Button { radio.togglePause() } label: {
                Nano7MetalIcon(index: radio.isPaused ? 1500 : (radio.livePauseEnabled ? 1501 : 1502))
            }
            .buttonStyle(Nano7IconPressStyle())
            .offset(x: 90 - 15, y: 19 - 15.5)
            .accessibilityLabel(s(radio.isPaused ? 0x0dad_1052 : 0x0dad_1051, "Playing radio"))
            Nano7RadioHoldButton(onTap: { radio.skipForward() },
                                 onHold: { radio.skipForward(10) }, repeats: true) {
                Nano7MetalIcon(index: canForward ? 1503 : 1504)
            }
            .disabled(!canForward)
            .offset(x: 150 - 17.5, y: 19 - 15.5)
            .accessibilityLabel(s(0x0dad_1059, "Fast Forward"))
            Button { router.push(.menu) } label: { Nano7MetalIcon(index: 1509) }
                .buttonStyle(Nano7IconPressStyle())
                .offset(x: 215 - 17, y: 19 - 13)
                .accessibilityLabel(s(0x0dad_1055, "Radio Options"))
        }
        .frame(width: 240, height: 40, alignment: .topLeading)
    }

    // MARK: Tuner (p.29 "Radio tuner")

    /// Background `n7_0320`, ticks `n7_0321` (every ⅓ MHz) and `n7_0322` (between),
    /// labels in `n7_0307`–`0316` every MHz, 100 px per MHz (measured on the figure),
    /// red needle `n7_0323` in the middle, favourites `n7_0324`, edge shade `n7_0325`.
    private var tuner: some View {
        let state = radio.state
        let center = dragFreq ?? state.frequencyMHz
        let ppm = 100.0
        let lo = center - 1.3, hi = center + 1.3
        let sixths = Int((lo * 6).rounded(.down))...Int((hi * 6).rounded(.up))
        return ZStack(alignment: .topLeading) {
            N7Image(index: 320)
            ForEach(Array(sixths), id: \.self) { k in
                let f = Double(k) / 6
                let x = 120 + (f - center) * ppm
                if k % 2 == 0 {
                    N7Image(index: 321).offset(x: x - 1.5, y: 30)
                } else {
                    N7Image(index: 322).offset(x: x - 1.5, y: 39)
                }
                if k % 6 == 0 { tunerLabel(Int(f.rounded())).offset(x: x, y: 13) }
            }
            ForEach(state.presetFrequencies, id: \.self) { f in
                if abs(f - center) < 1.3 { N7Image(index: 324).offset(x: 120 + (f - center) * ppm - 6.5, y: 1) }
            }
            N7Image(index: 325).allowsHitTesting(false)
            N7Image(index: 323).offset(x: 120 - 10, y: 4)
        }
        .frame(width: 240, height: 48, alignment: .topLeading)
        .clipped()
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { v in
                    Nano7ControlDrag.isActive = true
                    if dragBase == nil { dragBase = radio.state.frequencyMHz }
                    let f = clampBand((dragBase ?? 0) - v.translation.width / ppm)
                    dragFreq = f
                    radio.tune(to: f)
                }
                .onEnded { v in
                    Nano7ControlDrag.isActive = false
                    // A flick carries on a little (inferred: no firmware number).
                    let extra = max(-1.0, min(1.0, -(v.predictedEndTranslation.width - v.translation.width) / ppm / 2))
                    let f = clampBand((dragFreq ?? radio.state.frequencyMHz) + extra)
                    withAnimation(.easeOut(duration: 0.25)) { dragFreq = nil }
                    dragBase = nil
                    radio.tune(to: f)
                }
        )
        .accessibilityLabel(s(0x0dad_105c, "Tuner bar"))
        .accessibilityValue(String(format: "%.1f MHz", state.frequencyMHz))
    }

    private func clampBand(_ f: Double) -> Double {
        min(radio.region.maxFreq, max(radio.region.minFreq, f))
    }

    /// Small tuner digits: glyphs about 12 wide, set 1 apart (spacing inferred).
    private func tunerLabel(_ mhz: Int) -> some View {
        let digits = String(mhz).compactMap { $0.wholeNumberValue }
        let advance = 9.0
        return ZStack(alignment: .topLeading) {
            ForEach(Array(digits.enumerated()), id: \.offset) { i, d in
                N7Image(index: 307 + d).offset(x: Double(i) * advance)
            }
        }
        .frame(width: Double(digits.count) * advance + 3, height: 28, alignment: .topLeading)
        .offset(x: -(Double(digits.count) * advance + 3) / 2)
    }

    // MARK: ⏮ ■/▶ ⏭ (p.29 "Playback controls")

    private var transport: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 1485).nano7Metal(.radioControls, height: 79)
            Nano7RadioHoldButton(onTap: { radio.seek(forward: false) }, onHold: { radio.startScan(forward: false) }) {
                Nano7MetalIcon(index: 1499).frame(width: 80, height: 79)
            }
            .accessibilityLabel(s(0x0dad_105a, "Previous station"))
            Button { radio.isOn ? radio.turnOff() : radio.turnOn() } label: {
                Nano7MetalIcon(index: radio.isOn ? 1497 : 1496).frame(width: 80, height: 79)
            }
            .buttonStyle(Nano7IconPressStyle())
            .offset(x: 80)
            .accessibilityLabel(radio.isOn ? "Stop" : "Play")
            Nano7RadioHoldButton(onTap: { radio.seek(forward: true) }, onHold: { radio.startScan(forward: true) }) {
                Nano7MetalIcon(index: 1498).frame(width: 80, height: 79)
            }
            .offset(x: 160)
            .accessibilityLabel(s(0x0dad_105b, "Next station"))
        }
        .frame(width: 240, height: 79, alignment: .topLeading)
    }
}

/// Tap for one action; touch and hold (0.5 s) for another, once or repeating every
/// 0.5 s ("Touch and hold ▶▶" = about 10-second steps; ⏮/⏭ held = Scanning).
struct Nano7RadioHoldButton<Label: View>: View {
    let onTap: () -> Void
    let onHold: () -> Void
    var repeats = false
    @ViewBuilder let label: () -> Label
    @State private var task: Task<Void, Never>?
    @State private var held = false
    @State private var down = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        label()
            .brightness(down ? -0.25 : 0)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard enabled, !down else { return }
                        down = true
                        held = false
                        task = Task { @MainActor in
                            try? await Task.sleep(for: .seconds(RadioScan.holdToStart))
                            while !Task.isCancelled {
                                held = true
                                onHold()
                                guard repeats else { return }
                                try? await Task.sleep(for: .seconds(0.5))
                            }
                        }
                    }
                    .onEnded { _ in
                        task?.cancel()
                        task = nil
                        if down, !held, enabled { onTap() }
                        down = false
                    }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onTap() }
    }
}

// MARK: - Radio menu and lists

/// Radio menu (☰): Local Stations, Favourites, Tagged Songs, Recent Songs (SilverDB
/// 0x0dad1037–103a, in that order; guide p.31: "find local stations, set favorite
/// stations, tag songs, and see a list of recent songs").
struct Nano7RadioMenu: View {
    let router: Nano7Router
    let playback: PlayerPlayback

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: s(0x0dad_104a, "Radio"), playback: playback)
            ScrollView {
                LazyVStack(spacing: 0) {
                    row(0x0dad_1037, "Local Stations", .localStations)
                    row(0x0dad_1038, "Favourites", .favourites)
                    row(0x0dad_1039, "Tagged Songs", .tagged)
                    row(0x0dad_103a, "Recent Songs", .recent)
                }
            }
        }
    }

    private func row(_ key: UInt32, _ en: String, _ route: Nano7RadioRoute) -> some View {
        Nano7Row(icon: nil, title: s(key, en), chevron: true) { router.push(route) }
    }
}

/// Toolbar under the title bar (`n7_0179`, 48 high), as in the guide's Local Stations
/// figure (p.31): a bar button on the left, the antenna button `n7_1507` on the right.
struct Nano7RadioToolbar<Leading: View>: View {
    let router: Nano7Router
    var antenna = true
    @ViewBuilder let leading: () -> Leading

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 179, width: 240, height: 48)
            // Guide p.30 figure: the Refresh button sits 6 below the bar's top at x 5, as
            // Playlists' Add (p.21).
            leading().offset(x: 5, y: 6)
            if antenna {
                Button { router.popToRadioTuner() } label: { EmptyView() }
                    .buttonStyle(Nano7AntennaStyle())
                    .offset(x: 198, y: 6)
                    .accessibilityLabel(s(0x0dad_1069, "Radio Now Playing"))
            }
        }
        .frame(width: 240, height: 48, alignment: .topLeading)
    }
}

private struct Nano7AntennaStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        N7Image(index: configuration.isPressed ? 1508 : 1507)
    }
}

/// A drawn button (colours sampled from a guide figure, inferred). The radio's and
/// Genius's bar buttons now use the firmware bitmaps (`Nano7BitmapButton`); this is
/// left for the video player's Done (guide p.27) and the Genius message screens.
struct Nano7BarButtonStyle: ButtonStyle {
    var done = false

    func makeBody(configuration: Configuration) -> some View {
        let k = configuration.isPressed ? 0.7 : 1.0
        let shape = RoundedRectangle(cornerRadius: 5, style: .circular)
        let top = done ? Color(red: 0.42 * k, green: 0.62 * k, blue: 0.95 * k) : Color(red: 0.68 * k, green: 0.77 * k, blue: 0.86 * k)
        let bottom = done ? Color(red: 0.13 * k, green: 0.38 * k, blue: 0.85 * k) : Color(red: 0.32 * k, green: 0.48 * k, blue: 0.65 * k)
        configuration.label
            .padding(.horizontal, 10)
            .frame(minWidth: 60)
            .frame(height: 30)
            .background(LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom), in: shape)
            .overlay(shape.strokeBorder(Color(red: 0.16, green: 0.24, blue: 0.36), lineWidth: 1))
    }
}

private func mhz(_ f: Double) -> String {
    String(format: "%.1f %@", f, s(0x0dad_1036, "MHz"))
}

/// One station: ▶ `n7_1513` (the playing one: antenna `n7_1514`), "98.7 MHz", the
/// station's name under it. Tap ▶ to listen without leaving the list; tap the row to
/// tune and go back to the tuner (p.32).
private struct Nano7RadioStationRow: View {
    let router: Nano7Router
    let radio: PlayerRadio
    let station: RadioStation

    var body: some View {
        let f = radio.state.frequency(of: station) ?? 0
        let playing = radio.isOn && radio.currentStation?.id == station.id
        ZStack(alignment: .topLeading) {
            Nano7Row(icon: playing ? (1514, 1514) : (1513, 1513), title: mhz(f), subtitle: station.name, chevron: false) {
                radio.tune(to: station)
                router.popToRadioTuner()
            }
            Button { radio.tune(to: station) } label: { Color.clear.frame(width: 44, height: 57) }
                .buttonStyle(.plain)
                .accessibilityLabel(station.name)
        }
        .frame(width: 240, height: PlayerListMetrics.rowHeight)
    }
}

/// Grey message over the light background, as `Nano7NoMusic`: a firmware picture
/// (`n7_1515` star, `n7_1516` tag, `n7_1517` clock) with the SilverDB title and text.
private struct Nano7RadioEmpty: View {
    let icon: Int?
    let title: String
    var message: String?

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            ZStack(alignment: .top) {
                LinearGradient(colors: [.white, Color(white: 212.0 / 255.0)], startPoint: .top, endPoint: .bottom)
                VStack(spacing: 10) {
                    if let icon { N7Image(index: icon) }
                    Text(title)
                        .nano7Text(bold: true, size: 17, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                    if let message {
                        Text(message)
                            .nano7Text(bold: false, size: 14, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                            .multilineTextAlignment(.center)
                            .frame(width: 210)
                    }
                }
                .frame(width: 240)
                .offset(y: max(8, h / 2 - (icon == nil ? 20 : 130)))
            }
            .frame(width: 240, height: h)
        }
    }
}

struct Nano7RadioLocalStations: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let radio: PlayerRadio

    var body: some View {
        let stations = radio.state.dialStations.filter { s in radio.state.localStations.contains { $0.id == s.id } }
        VStack(spacing: 0) {
            Nano7TitleBar(title: s(0x0dad_1037, "Local Stations"), playback: playback)
            Nano7RadioToolbar(router: router) {
                // Guide p.30 figure: the firmware bar button (`n7_0148`, as Playlists' Add on
                // p.21), x 5–95, so 90 wide.
                Nano7BitmapButton(title: s(0x0dad_1040, "Refresh"), width: 90) { Task { await radio.refresh() } }
                    .disabled(radio.isRefreshing)
                    .accessibilityHint(s(0x0dad_106a, "Double-tap to refresh local stations"))
            }
            if radio.isRefreshing {
                Nano7RadioEmpty(icon: nil, title: s(0x0dad_102b, "Scanning"))
            } else if stations.isEmpty {
                // "No local stations were found" with Try Again / Cancel (SilverDB 0x0dad102f–1031).
                ZStack(alignment: .top) {
                    Nano7RadioEmpty(icon: nil, title: s(0x0dad_102f, "No local stations were found"))
                    VStack(spacing: 10) {
                        Button { Task { await radio.refresh() } } label: { EmptyView() }
                            .buttonStyle(Nano7HintButtonStyle(title: s(0x0dad_1031, "Try Again")))
                            .accessibilityLabel(Text(s(0x0dad_1031, "Try Again")))
                        Button { router.popToRadioTuner() } label: { EmptyView() }
                            .buttonStyle(Nano7HintButtonStyle(title: s(0x0dad_1030, "Cancel")))
                            .accessibilityLabel(Text(s(0x0dad_1030, "Cancel")))
                    }
                    .offset(y: 120)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(stations) { Nano7RadioStationRow(router: router, radio: radio, station: $0) }
                    }
                }
            }
        }
    }
}

/// Favourites: the saved stations; flick down for Edit, then delete one or Clear All,
/// Done (p.32).
struct Nano7RadioFavourites: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let radio: PlayerRadio
    @State private var editing = false
    @State private var armed: String?
    @State private var scroll = ScrollPosition(idType: String.self)

    var body: some View {
        let presets = radio.state.presets.sorted { (radio.state.frequency(of: $0) ?? 0) < (radio.state.frequency(of: $1) ?? 0) }
        VStack(spacing: 0) {
            Nano7TitleBar(title: s(0x0dad_1041, "Favourites"), playback: playback)
            if presets.isEmpty {
                Nano7RadioEmpty(icon: 1515, title: s(0x0dad_1042, "No Favourites"),
                                message: s(0x0dad_1043, "Press the Favourites icon in the tuner to save the tuned station"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // Above the first row: only seen after flicking down (p.32 "Flick down to show the Edit button").
                        Nano7RadioToolbar(router: router, antenna: false) { toolbarButtons }
                            .id("toolbar")
                        ForEach(presets) { st in
                            if editing { editRow(st) } else { Nano7RadioStationRow(router: router, radio: radio, station: st) }
                        }
                        .scrollTargetLayout()
                        // A short list still scrolls far enough to hide the toolbar.
                        Color.clear.containerRelativeFrame(.vertical) { h, _ in
                            max(0, h - CGFloat(presets.count) * PlayerListMetrics.rowHeight)
                        }
                    }
                }
                .scrollPosition($scroll, anchor: .top)
                .onAppear {
                    // Start with the toolbar scrolled out of sight, under the title bar.
                    let first = presets[0].id
                    DispatchQueue.main.async { if !editing { scroll.scrollTo(id: first, anchor: .top) } }
                }
            }
        }
    }

    /// The firmware bar buttons (`n7_0148`／`0149`, Done `n7_0150`／`0151`), 90 wide as
    /// Local Stations' Refresh (guide p.30). Clear All left and Done right are inferred:
    /// the guide has no picture of Favourites in edit mode.
    @ViewBuilder
    private var toolbarButtons: some View {
        if editing {
            HStack(spacing: 0) {
                Nano7BitmapButton(title: s(0x0dad_0ad7, "Clear All"), width: 90) { radio.clearFavourites(); editing = false }
                Spacer()
                Nano7BitmapButton(title: s(0x0dad_103e, "Done"), look: .done, width: 90) { editing = false; armed = nil }
            }
            .frame(width: 230)
        } else {
            Nano7BitmapButton(title: s(0x0dad_103d, "Edit"), width: 90) { editing = true }
        }
    }

    /// Edit mode: the firmware delete circle in front of each station (`n7_0171`, turned
    /// `n7_0170` once tapped) and the firmware Delete button (`n7_0152`／`0153`), placed
    /// as in Playlists' edit mode (guide p.22 figure; `Nano7PlaylistEditRow`).
    private func editRow(_ st: RadioStation) -> some View {
        let isArmed = armed == st.id
        return ZStack(alignment: .topLeading) {
            Color.white
            Button { armed = isArmed ? nil : st.id } label: {
                N7Image(index: isArmed ? 170 : 171)
                    .frame(width: 46, height: 58)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(s(isArmed ? 0x0dad_0af4 : 0x0dad_0af3,
                                  isArmed ? "Delete, button. Double-tap to cancel deletion." : "Delete, button. Double-tap to mark deletion."))
            VStack(alignment: .leading, spacing: 0) {
                Text(mhz(radio.state.frequency(of: st) ?? 0)).nano7Text(bold: true, size: 18, color: .black)
                Text(st.name).nano7Text(bold: false, size: 15, color: Color(white: 0.5))
            }
            .lineLimit(1)
            .frame(width: isArmed ? 118 : 185, height: 57, alignment: .leading)
            .offset(x: 47)
            if isArmed {
                Nano7BitmapButton(title: s(0x0dad_102a, "Delete"), look: .delete, width: 66, size: 15) {
                    radio.removeFavourite(st.id); armed = nil
                }
                .offset(x: 169, y: 11)
            }
            Rectangle().fill(Color(white: PlayerListMetrics.separatorGray)).frame(width: 240, height: 1).offset(y: 57)
        }
        .frame(width: 240, height: PlayerListMetrics.rowHeight)
    }
}

/// Tagged Songs / Recent Songs: song title, then artist and the station where it played
/// (p.32). Tapping a recent song tags it (the tag icon `n7_1493` marks tagged ones).
/// Tapping a tagged song plays it in Apple Music by its catalog id, or adds it to
/// the library when Apple Music cannot play it (the nano synced tagged songs to
/// iTunes to preview and buy, p.30).
struct Nano7RadioSongs: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let radio: PlayerRadio
    let tagged: Bool

    var body: some View {
        let songs = tagged ? radio.state.taggedSongs : radio.state.history
        VStack(spacing: 0) {
            Nano7TitleBar(title: tagged ? s(0x0dad_1044, "Tagged Songs") : s(0x0dad_1047, "Recent Songs"), playback: playback)
            if songs.isEmpty {
                // The firmware's second line talks about syncing with iTunes, which is not
                // true here, so only the title is shown (as Music's "No Music").
                Nano7RadioEmpty(icon: tagged ? 1516 : 1517,
                                title: tagged ? s(0x0dad_1045, "No Tagged Songs") : s(0x0dad_1048, "No Recent Songs"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(songs) { song in
                            let sub = [song.artist, song.station].filter { !$0.isEmpty }.joined(separator: " – ")
                            Nano7Row(icon: nil, title: song.title, subtitle: sub,
                                     trailingImage: !tagged && radio.state.isTagged(song) ? 1493 : nil, chevron: false) {
                                if tagged {
                                    Task { await playback.playTaggedRadioSong(song) }
                                } else {
                                    radio.tag(song)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
