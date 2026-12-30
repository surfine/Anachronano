import NanoOnWatchCore
import SwiftUI

// Looks and measures: the user guide's 1:1 pictures, p.28–31 (docs/NANO6-SCREENS.md).

// Firmware `Radio_NowPlaying_*`: the controls appear with ease-out 175 ms after a
// 175 ms delay and disappear with ease-in 175 ms.
private let radioControlsShow = Animation.easeOut(duration: 0.175).delay(0.175)
private let radioControlsHide = Animation.easeIn(duration: 0.175)
private let glassWhite = Color(hex: 0xDCDCDC)
private let glassGrey = Color(hex: 0x8A8A8A)

/// Big digits standing on a mirror (radio, stopwatch, timer). Its bottom is the
/// digits' baseline; the reflection hangs below it.
struct Nano6Reflected<Content: View>: View {
    /// Font size of the digits: Helvetica's own proportions place them on the line.
    let size: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        let line = content.fixedSize().offset(y: size * 0.23).frame(height: size * 0.74, alignment: .bottom)
        line.overlay(alignment: .bottom) {
            line.scaleEffect(y: -1)
                .mask { LinearGradient(colors: [.black.opacity(0.26), .clear], startPoint: .top, endPoint: .bottom) }
                .offset(y: size * 0.74)
                .accessibilityHidden(true)
        }
    }
}

/// A line that runs through when it is too long, faded at both ends.
struct Nano6Marquee: View {
    let text: String
    let font: Font
    let color: Color
    let width: CGFloat
    @State private var length: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isLong = length > width
        let period = length + 40
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !isLong || reduceMotion)) { context in
            let run = isLong && !reduceMotion
                ? CGFloat((context.date.timeIntervalSinceReferenceDate * 24).truncatingRemainder(dividingBy: Double(period))) : 0
            HStack(spacing: 40) {
                line.onGeometryChange(for: CGFloat.self) { $0.size.width } action: { length = $0 }
                if isLong { line }
            }
            .offset(x: -run)
            .frame(width: width, alignment: isLong ? .leading : .center)
        }
        .mask {
            LinearGradient(stops: isLong ? [.init(color: .clear, location: 0), .init(color: .black, location: 0.12),
                                            .init(color: .black, location: 0.88), .init(color: .clear, location: 1)]
                               : [.init(color: .black, location: 0), .init(color: .black, location: 1)],
                           startPoint: .leading, endPoint: .trailing).padding(.vertical, -6)
        }
        .accessibilityElement()
        .accessibilityLabel(Text(text))
    }

    private var line: some View { Text(text).font(font).foregroundStyle(color).lineLimit(1).fixedSize() }
}

public struct RadioView: View {
    @Bindable var store: PlayerOSStore
    @Binding var page: Int
    @Environment(\.nanoCanvas) private var canvas
    @Environment(NanoServices.self) private var services: NanoServices?
    @State private var showControls = true
    @State private var pageDrag: CGFloat = 0

    private var zh: Bool { store.settings.language == .zhTW }
    private var top: Double { canvas.screenTop }
    private var drop: Double { canvas.screenHeight - 240 }
    private var pages: Int { store.radio.livePauseEnabled ? 2 : 1 }

    public var body: some View {
        let radio = store.radio
        ZStack {
            NanoImage(showControls ? "n6_1274" : "n6_1273", contentMode: .fill)
                .frame(width: 240, height: canvas.canvasHeight).clipped()
            if showControls { controls.transition(.opacity) } else { playing.transition(.opacity) }
            corners(radio)
        }
        .nanoScreenFrame()
        .contentShape(.rect)
        .onTapGesture {
            withAnimation(showControls ? radioControlsHide : radioControlsShow) { showControls.toggle() }
        }
        // One station a step, as the arrows (the dial's empty places play nothing).
        .nanoDial { steps in
            for _ in 0..<min(3, abs(steps)) { store.radio.seek(forward: steps > 0) }
        }
        .nanoPress(!showControls || page > 0) { togglePlay() }
        .onAppear {
            #if SELF_EDITION
            services?.radioDirectory.refreshIfStale()
            #endif
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "nano6DebugRadioPlain") { showControls = false }
            page = min(pages - 1, UserDefaults.standard.integer(forKey: "nano6DebugRadioPage"))
            #endif
        }
        .onChange(of: pages) { _, n in page = min(page, n - 1) }
    }

    // MARK: Without the controls

    private var playing: some View {
        let song = store.radio.nowPlayingSong
        return ZStack {
            if let song {
                line(song.artist, .nanoBold(16.5), glassGrey).at(120, top + 26)
                line(song.title, .nanoBold(16.5), glassWhite).at(120, top + 44)
            }
            line(stationLine, .nanoBold(16.5), glassGrey).at(120, top + 62)
            Nano6Reflected(size: 74) {
                HStack(alignment: .firstTextBaseline, spacing: 11) {
                    Text(frequency).font(.nanoBold(74)).tracking(-1)
                    Text("FM").font(.nanoBold(18.7))
                }
                .foregroundStyle(glassWhite)
            }
            .frame(width: 230, alignment: .trailing)
            .at(115, top + 152 - 27 + drop / 2)
            .accessibilityElement(children: .combine)
        }
    }

    private func line(_ text: String, _ font: Font, _ color: Color) -> some View {
        Nano6Marquee(text: text, font: font, color: color, width: 224)
    }

    private var frequency: String { String(format: "%.1f", store.radio.frequencyMHz) }

    /// The station, or what the radio is doing.
    private var stationLine: String {
        let radio = store.radio
        if radio.localStations.isEmpty && radio.presets.isEmpty {
            switch radio.directoryStatus {
            case .loading: return zh ? "正在載入電台…" : "Loading Stations…"
            case .failed: return zh ? "無法載入電台。請連接 Wi-Fi 或行動網路。" : "Can't load stations. Connect to Wi-Fi or cellular."
            default: return ""
            }
        }
        return radio.currentStation?.name ?? (zh ? "沒有電台" : "No Station")
    }

    // MARK: With them

    private var controls: some View {
        ZStack {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(frequency).font(.nanoBold(34.6))
                Text("FM").font(.nanoBold(13))
            }
            .foregroundStyle(glassWhite)
            .accessibilityElement(children: .combine)
            .at(120, top + 33)
            line(stationLine, .nano(16.5), Color(hex: 0x6A6A6A)).at(120, top + 63)
            HStack(spacing: 0) {
                ForEach(0..<pages, id: \.self) { i in
                    ZStack { if i == 0 { tuner } else { livePause } }
                        .frame(width: 240, height: canvas.canvasHeight)
                }
            }
            .frame(width: 240, alignment: .leading)
            .offset(x: -CGFloat(page) * 240 + pageDrag)
            .frame(width: 240, height: canvas.canvasHeight)
            .clipped()
            .contentShape(.rect)
            .simultaneousGesture(pageSwipe)
            if pages > 1 {
                HStack(spacing: 6) {
                    ForEach(0..<pages, id: \.self) { NanoImage($0 == page ? "n6_0953" : "n6_0952").frame(width: 8, height: 8) }
                }
                .accessibilityHidden(true)
                .at(120, top + 226 + drop)
            }
        }
    }

    private var pageSwipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { v in
                guard pages > 1, abs(v.translation.width) > abs(v.translation.height) else { return }
                let w = v.translation.width
                pageDrag = (page == 0 && w > 0) || (page == pages - 1 && w < 0) ? 0 : w
            }
            .onEnded { v in
                withAnimation(.nano(PlayerTransitions.nowPlayingPage)) {
                    if pageDrag < -60 { page = min(pages - 1, page + 1) } else if pageDrag > 60 { page = max(0, page - 1) }
                    pageDrag = 0
                }
            }
    }

    private func togglePlay() {
        if !store.radio.isPlaying, store.radio.currentStation == nil { store.radio.seek(forward: true) }
        store.radio.isPlaying.toggle()
    }

    @ViewBuilder private var tuner: some View {
        let middle = top + 111 + drop / 2
        // ⏮ / ⏭: favourites if any are saved, else the previous/next station; held, they
        // go through the stations (p.28).
        Nano6Control(bitmap: "n6_1147", label: zh ? "上一個電台" : "Previous Station",
                     whileHeld: { if $0 % 12 == 0 { store.radio.seekStation(forward: false) } }) { store.radio.seek(forward: false) }
            .at(40, middle)
        Nano6Control(bitmap: store.radio.isPlaying ? "n6_1286" : "n6_1285",
                     label: store.radio.isPlaying ? (zh ? "停止" : "Stop") : (zh ? "播放" : "Play"),
                     size: CGSize(width: 48, height: 48), isPrimary: page == 0) { togglePlay() }
            .at(120, middle)
        Nano6Control(bitmap: "n6_1150", label: zh ? "下一個電台" : "Next Station",
                     whileHeld: { if $0 % 12 == 0 { store.radio.seekStation(forward: true) } }) { store.radio.seek(forward: true) }
            .at(200, middle)
        RadioDialBand(store: store).at(120, top + 180 + drop)
    }

    /// Live Pause (p.30): what was heard is kept for 15 minutes.
    @ViewBuilder private var livePause: some View {
        let middle = top + 111 + drop / 2
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let radio = store.radio
            let on = radio.isPlaying && radio.currentStation != nil
            let bar = LivePauseBar(recorded: on ? services?.radio.recorded ?? 0 : 0,
                                   behind: radio.livePause.behindLive(at: context.date))
            let back = bar.skippingBack()
            let canGoBack = on && back > bar.behind + 1 && services?.radio.canMove(toBehind: back) == true
            ZStack {
                Nano6Control(bitmap: canGoBack ? "n6_1291" : "n6_1292", label: zh ? "倒轉 30 秒" : "30-second rewind",
                             size: CGSize(width: 40, height: 41)) { services?.radio.move(toBehind: back) }
                    .disabled(!canGoBack)
                    .at(41, middle)
                Nano6Control(bitmap: radio.isLivePaused ? "n6_1285" : on ? "n6_1287" : "n6_1288",
                             label: radio.isLivePaused ? (zh ? "播放" : "Play") : (zh ? "暫停" : "Pause"),
                             size: CGSize(width: 48, height: 48)) {
                    if store.radio.isLivePaused {
                        store.radio.livePause.resume(at: Date())
                    } else {
                        store.radio.livePause.pause(at: Date())
                    }
                }
                .disabled(!on)
                .at(120, middle)
                Nano6Control(bitmap: on && !bar.isLive ? "n6_1289" : "n6_1290", label: zh ? "快轉" : "Fast-Forward",
                             size: CGSize(width: 37, height: 37),
                             whileHeld: on && !bar.isLive ? { if $0 > 3 { services?.radio.goLive() } } : nil) {
                    let next = bar.skippingForward()
                    if services?.radio.canMove(toBehind: next) == true { services?.radio.move(toBehind: next) } else { services?.radio.goLive() }
                }
                .disabled(!on || bar.isLive)
                .at(197, middle)
                RadioPauseBar(bar: bar) { seconds in
                    // Dragged all the way right: live again.
                    if seconds < 1 { services?.radio.goLive() } else { services?.radio.move(toBehind: seconds) }
                }
                .at(120, top + 194 + drop)
                .accessibilityElement()
                .accessibilityLabel(Text(zh ? "即時暫停" : "Live Pause"))
                .accessibilityValue(Text("−\(VoiceMemoNaming.duration(bar.behind))"))
            }
        }
    }

    // MARK: The corners

    private func corners(_ radio: RadioState) -> some View {
        let inset = max(0, canvas.cornerInset(y0: 210, y1: 238, drop: drop) - 6)
        let y = top + 224 + drop
        return ZStack {
            if !showControls, radio.isPlaying, radio.currentStation != nil {
                // Tag (ShazamKit, falling back to the stream's own song info).
                let tagged = radio.nowPlayingSong.map(radio.isTagged) ?? false
                corner(tagged ? "n6_1280" : "n6_1279", zh ? "標記" : "Tag") {
                    Task { await services?.tagger.tagCurrentSong() }
                }
                .at(16 + inset, y)
            } else {
                corner(radio.isCurrentPreset ? "n6_1284" : "n6_1283", zh ? "喜好" : "Favourite") { store.radio.togglePreset() }
                    .accessibilityAddTraits(radio.isCurrentPreset ? .isSelected : [])
                    .at(16 + inset, y)
            }
            corner("n6_1295", zh ? "選項" : "Options") { store.push(.radioMenu) }
                .at(224 - inset, y)
        }
    }

    private func corner(_ bitmap: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { NanoImage(bitmap).frame(width: 30, height: 30).frame(width: 44, height: 44).contentShape(.rect) }
            .buttonStyle(NanoPlainStyle())
            .accessibilityLabel(Text(label))
    }
}

/// The scale under a needle that stands still (figure p.28): 14.2 units a tenth of a
/// megahertz, a taller tick each half, the megahertz above it. Drag it to tune.
private struct RadioDialBand: View {
    let store: PlayerOSStore
    @State private var dragged: Double?
    private let unit = 142.0

    var body: some View {
        let shown = dragged ?? store.radio.frequencyMHz
        let presets = store.radio.presetFrequencies
        ZStack {
            LinearGradient(colors: [Color(hex: 0x2A2A2A), Color(hex: 0x4A4A4A), Color(hex: 0x1C1C1C), .black],
                           startPoint: .top, endPoint: .bottom)
                .mask { LinearGradient(colors: [.clear, .black, .black, .clear], startPoint: .leading, endPoint: .trailing) }
            Canvas { context, size in
                let tenths = Int((shown * 10).rounded())
                for t in (tenths - 10)...(tenths + 10) {
                    let f = Double(t) / 10
                    guard f >= RadioState.minFreq - 0.01, f <= RadioState.maxFreq + 0.01 else { continue }
                    let x = 120 + (f - shown) * unit
                    let tall = t % 5 == 0
                    context.fill(Path(CGRect(x: x - 0.5, y: tall ? 27 : 31, width: 1, height: tall ? 7 : 3)),
                                 with: .color(Color(hex: tall ? 0xBDBDBD : 0x8A8A8A)))
                    if t % 10 == 0 {
                        context.draw(Text("\(t / 10)").font(.nanoBold(18.6)).foregroundStyle(glassWhite), at: CGPoint(x: x, y: 16))
                    }
                }
                for f in presets where abs(f - shown) < 1 {
                    let x = 120 + (f - shown) * unit
                    var p = Path()
                    p.addLines([CGPoint(x: x - 4, y: 34), CGPoint(x: x + 4, y: 34), CGPoint(x: x, y: 27)])
                    p.closeSubpath()
                    context.fill(p, with: .color(Color(hex: 0xF5C518)))
                }
            }
            .mask { LinearGradient(colors: [.clear, .black, .black, .black, .clear], startPoint: .leading, endPoint: .trailing) }
            Rectangle().fill(LinearGradient(colors: [Color(hex: 0xE0212B), Color(hex: 0x8E0B12)], startPoint: .leading, endPoint: .trailing))
                .frame(width: 4.5, height: 23).at(120, 12.5)
            Path { p in
                p.addLines([CGPoint(x: 120, y: 23), CGPoint(x: 125.5, y: 28), CGPoint(x: 125.5, y: 33), CGPoint(x: 114.5, y: 33), CGPoint(x: 114.5, y: 28)])
                p.closeSubpath()
            }
            .fill(LinearGradient(colors: [Color(hex: 0xFFD27A), Color(hex: 0xF08A10)], startPoint: .top, endPoint: .bottom))
        }
        .frame(width: 240, height: 36)
        .overlay(alignment: .top) { Color.white.opacity(0.16).frame(height: 1) }
        .contentShape(.rect)
        .nanoKeepsSwipe()
        .highPriorityGesture(
            DragGesture(minimumDistance: 3)
                .onChanged { v in
                    dragged = min(RadioState.maxFreq, max(RadioState.minFreq, store.radio.frequencyMHz - v.translation.width / unit * 2))
                }
                .onEnded { _ in
                    // Let go between two stations, the dial goes to the nearer one: there is
                    // no hiss to listen to on these streams.
                    if let f = dragged {
                        let near = store.radio.dial.values.min { abs($0 - f) < abs($1 - f) }
                        store.radio.tune(to: near ?? f)
                    }
                    withAnimation(.easeOut(duration: 0.2)) { dragged = nil }
                }
        )
        .accessibilityElement()
        .accessibilityLabel(Text(store.settings.language == .zhTW ? "調頻" : "Tuner"))
        .accessibilityValue(Text(String(format: "%.1f FM", shown)))
        .accessibilityAdjustableAction { store.radio.seek(forward: $0 == .increment) }
    }
}

private struct RadioPauseBar: View {
    let bar: LivePauseBar
    let seek: (TimeInterval) -> Void
    @State private var dragged: Double?

    var body: some View {
        // The whole bar is the 15 minutes; the light part what was recorded of them.
        let span = 224.0
        let filled = bar.recorded / LivePauseState.window * span
        let x = dragged ?? (bar.position / LivePauseState.window * span)
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [.black, Color(hex: 0x3A3A3A)], startPoint: .top, endPoint: .bottom).frame(width: span, height: 11)
            LinearGradient(colors: [Color(hex: 0xE2E2E2), Color(hex: 0x9A9A9A)], startPoint: .top, endPoint: .bottom)
                .frame(width: filled, height: 11)
            Color.white.frame(width: 1.5, height: 12).offset(x: x - 0.75)
            Path { $0.addLines([CGPoint(x: x - 4.5, y: 16), CGPoint(x: x + 4.5, y: 16), CGPoint(x: x, y: 11)]) }
                .fill(Color(hex: 0xF5A623))
        }
        .frame(width: span, height: 17, alignment: .topLeading)
        .padding(.vertical, 9)
        .contentShape(.rect)
        .nanoKeepsSwipe()
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { dragged = min(filled, max(0, $0.location.x)) }
                .onEnded { _ in
                    if let dragged, filled > 0 { seek(bar.behind(atFraction: dragged / filled)) }
                    dragged = nil
                }
        )
    }
}

// MARK: ⓘ and its lists

/// `TRadioMainMenuCntlr` (figure p.31).
public struct RadioMenuView: View {
    let store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        Nano6ListPage(store: store, title: zh ? "廣播" : "Radio") {
            NanoListRow(title: zh ? "本地電台" : "Local Stations") { store.push(.radioLocalStations) }
            NanoListRow(title: zh ? "喜好電台" : "Favourites") { store.push(.radioPresets) }
            NanoListRow(title: zh ? "標記的歌曲" : "Tagged Songs") { store.push(.radioTags) }
            NanoListRow(title: zh ? "最近播放的歌曲" : "Recent Songs") { store.push(.radioHistory) }
            // Self-authored, no evidence that the nano showed it (`NanoExperiments.radioBand`).
            if NanoExperiments.radioBand {
                NanoListRow(title: zh ? "廣播波段" : "Radio Band") { store.push(.radioBandSelection) }
            }
        }
    }
}

/// `TRadioLocalStationsCntlr`: Refresh, then the region's stations. The round button
/// plays a station and stays on the list (p.29).
public struct RadioLocalStationsView: View {
    let store: PlayerOSStore
    @Environment(NanoServices.self) private var services: NanoServices?

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let radio = store.radio
        let loading = radio.directoryStatus == .loading
        let stations = radio.localStations.sorted { (radio.frequency(of: $0) ?? 0) < (radio.frequency(of: $1) ?? 0) }
        Nano6ListPage(store: store, title: zh ? "本地電台" : "Local Stations") {
            #if SELF_EDITION
            NanoListRow(
                title: zh ? "重新整理" : "Refresh",
                subtitle: loading ? (zh ? "正在掃描…" : "Scanning…")
                    : stations.isEmpty ? (radio.directoryStatus == .failed("network")
                                          ? (zh ? "請連接 Wi-Fi 或行動網路。" : "Connect to Wi-Fi or cellular.")
                                          : (zh ? "找不到本地電台。" : "No local stations were found."))
                    : (zh ? "找到 \(stations.count) 個電台" : "\(stations.count) Stations Found"),
                showsChevron: false
            ) {
                guard !loading else { return }
                Task { await services?.radioDirectory.refresh() }
            }
            #endif
            ForEach(stations) { station in RadioStationRow(store: store, station: station, listensHere: true) }
        }
    }
}

/// A station's frequency and name; a tap tunes to it and returns to the tuner.
private struct RadioStationRow: View {
    let store: PlayerOSStore
    let station: RadioStation
    var listensHere = false

    var body: some View {
        let isOn = store.radio.isPlaying && store.radio.currentStation?.id == station.id
        let title = store.radio.frequency(of: station).map { String(format: "%.1f", $0) } ?? "—"
        NanoListRow(title: title, subtitle: station.name, isActive: isOn, showsChevron: false) {
            store.tuneRadio(to: station)
        }
        .overlay(alignment: .trailing) {
            if listensHere {
                Button {
                    if isOn { store.radio.isPlaying = false } else {
                        store.radio.tune(to: station)
                        store.radio.isPlaying = true
                    }
                } label: {
                    NanoImage(isOn ? "n6_1300" : "n6_1299").frame(width: 27, height: 27).frame(width: 50, height: 58).contentShape(.rect)
                }
                .buttonStyle(NanoPlainStyle())
                .accessibilityLabel(Text(isOn ? (store.settings.language == .zhTW ? "停止" : "Stop")
                                              : (store.settings.language == .zhTW ? "播放" : "Play")))
            }
        }
    }
}

/// `TRadioPresetListCntlr`: pull down, Edit, then ⊖ or Clear All (p.30).
public struct RadioPresetListView: View {
    let store: PlayerOSStore
    @State private var isEditing = false
    @State private var armed: String?

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let radio = store.radio
        let presets = radio.presets.sorted { (radio.frequency(of: $0) ?? 0) < (radio.frequency(of: $1) ?? 0) }
        NanoIndexedList(store: store, title: zh ? "喜好電台" : "Favourites", rows: presets.map(\.name), indexed: false,
                        emptyText: zh ? "無喜好電台" : "No Favourites", emptySign: "n6_1301",
                        emptyDetail: zh ? "按下調頻器中的「喜好電台」圖像來儲存調到的電台。" : "Press the Favourites icon in the tuner to save the tuned station.",
                        hasHeader: !presets.isEmpty) {
            Nano6ButtonBar {
                if isEditing {
                    Nano6Button(title: zh ? "全部清除" : "Clear All", look: .barRed, width: 112, allowsPress: false) {
                        store.radio.clearPresets()
                        isEditing = false
                    }
                    Nano6Button(title: zh ? "完成" : "Done", look: .barBlue, width: 112) { (isEditing, armed) = (false, nil) }
                } else {
                    Nano6Button(title: zh ? "編輯" : "Edit", width: 112) { isEditing = true }
                    Spacer().frame(width: 112)
                }
            }
        } row: { i, _ in
            let station = presets[i]
            if isEditing {
                Nano6EditRow(title: radio.frequency(of: station).map { String(format: "%.1f", $0) } ?? "—", subtitle: station.name,
                             isArmed: armed == station.id, showsGrip: false, zh: zh) {
                    armed = armed == station.id ? nil : station.id
                } delete: {
                    store.radio.removePreset(id: station.id)
                    armed = nil
                }
            } else {
                RadioStationRow(store: store, station: station)
            }
        }
    }
}

/// Songs heard on the radio: title, then artist and station.
private struct RadioSongList: View {
    let store: PlayerOSStore
    let title: String
    let songs: [RadioSong]
    let empty: (sign: String, title: String, detail: String)
    let clear: () -> Void

    var body: some View {
        NanoIndexedList(store: store, title: title, rows: songs.map(\.title), indexed: false,
                        emptyText: empty.title, emptySign: empty.sign, emptyDetail: empty.detail, hasHeader: !songs.isEmpty) {
            Nano6ButtonBar {
                Nano6Button(title: store.settings.language == .zhTW ? "全部清除" : "Clear All", width: 112, allowsPress: false, action: clear)
                Spacer().frame(width: 112)
            }
        } row: { i, _ in
            let detail = [songs[i].artist, songs[i].station].filter { !$0.isEmpty }.joined(separator: " — ")
            NanoListRow(title: songs[i].title, subtitle: detail, showsChevron: false) { store.tuneRadio(toStationOf: songs[i]) }
        }
    }
}

/// `TRadioTagListCntlr`: songs tagged with ShazamKit (or the stream's song info).
public struct RadioTagListView: View {
    let store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        RadioSongList(store: store, title: zh ? "標記的歌曲" : "Tagged Songs", songs: store.radio.taggedSongs,
                      empty: ("n6_1302", zh ? "無標記的歌曲" : "No Tagged Songs",
                              zh ? "收聽廣播時點一下標記符號。" : "Press the Tag symbol while the radio plays.")) {
            store.radio.clearTaggedSongs()
        }
    }
}

/// `TRadioTrackHistoryCntlr`: the songs the stations' metadata named, newest first.
public struct RadioHistoryView: View {
    let store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        RadioSongList(store: store, title: zh ? "最近播放的歌曲" : "Recent Songs", songs: store.radio.history,
                      empty: ("n6_1303", zh ? "無最近播放的歌曲" : "No Recent Songs",
                              zh ? "收聽廣播來檢視最近播放過的歌曲列表。" : "Listen to the Radio to view a list of recently played songs.")) {
            store.radio.clearHistory()
        }
    }
}

/// `TRadioBandSelectionCntlr` and `TRadioHDProgramListCntlr`: self-authored shells, only
/// with `NanoExperiments.radioBand`.
public struct RadioBandSelectionView: View {
    let store: PlayerOSStore

    public var body: some View {
        Nano6ListPage(store: store, title: store.settings.language == .zhTW ? "廣播波段" : "Radio Band") {
            SettingsCheckRow(title: "FM", selected: true) { _ = store.pop() }
            NanoListRow(title: "HD") { store.push(.radioHDPrograms) }
        }
    }
}

public struct RadioHDProgramsView: View {
    let store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        NanoIndexedList(store: store, title: zh ? "HD 節目" : "HD Programs", rows: [], emptyText: zh ? "無 HD 電台" : "No HD Stations",
                        emptySign: "n6_1298") { EmptyView() } row: { _, _ in EmptyView() }
    }
}
