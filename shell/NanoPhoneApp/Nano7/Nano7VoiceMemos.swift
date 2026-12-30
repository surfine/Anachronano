import NanoOnWatchCore
import SwiftUI

// Voice Memos (guide ch. 10, p. 44–45). Positions of the recording screen were fitted to
// the p. 44 figure with the firmware's bitmaps, within a pixel (docs/NANO7-PHONE-SKIN.md
// 「語音備忘錄」, which also lists what is inferred).

enum Nano7MemoRoute: Hashable {
    /// `VoiceMemos_RecordingList_Menu_Screen`.
    case list
    /// `Touch_NowPlaying_Screen_Overlay_VoiceMemos`.
    case player(String)
    /// `VoiceMemos_Label_Select_Screen`.
    case labels(String)
}

struct Nano7VoiceMemosApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let memos: ClioMemos
    let canvasHeight: Double

    var body: some View {
        Nano7Stack(router: router, stack: router.memoStack, canvasHeight: canvasHeight) {
            Nano7RecorderScreen(router: router, playback: playback, recorder: memos.recorder)
        } screen: { route in
            switch route {
            case .list: Nano7MemoListScreen(router: router, playback: playback, store: memos.store)
            case let .player(id): Nano7MemoPlayerScreen(router: router, playback: playback, store: memos.store, id: id)
            case let .labels(id): Nano7MemoLabelScreen(router: router, playback: playback, store: memos.store, id: id)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.black)
        .onDisappear {
            // Guide p. 44: Home, or leaving Voice Memos, ends the recording and keeps it.
            if memos.recorder.phase != .idle { memos.recorder.stop() }
            memos.store.stopPlaying()
        }
    }
}

private func s(_ key: UInt32, _ fallback: String) -> String { Nano7Assets.shared.string(key, fallback) }

private extension VoiceMemoTag {
    @MainActor var nano7Title: String {
        switch self {
        case .memo: s(0x0dad_11a4, "Memo")
        case .podcast: s(0x0dad_119f, "Podcast")
        case .interview: s(0x0dad_11a0, "Interview")
        case .lecture: s(0x0dad_11a1, "Lecture")
        case .idea: s(0x0dad_11a2, "Idea")
        case .meeting: s(0x0dad_11a3, "Meeting")
        case .presentation: s(0x0dad_11a5, "Presentation")
        }
    }

    /// The guide's order (p. 45).
    static let nano7: [VoiceMemoTag] = [.memo, .podcast, .interview, .lecture, .idea, .meeting, .presentation]
}

private extension ReceivedMemoStore.Memo {
    @MainActor var nano7Title: String { title ?? record.tag.nano7Title }
    @MainActor var nano7Date: String {
        record.date.formatted(Date.FormatStyle(date: .numeric, time: .shortened, locale: Nano7Assets.shared.locale))
    }
}

// MARK: - Recording (`VoiceMemos_Screen_Idle`, `_Recording`, `_Paused`)

private struct Nano7RecorderScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let recorder: MemoRecorder
    @State private var alert = false

    var body: some View {
        let recording = recorder.phase == .recording
        ZStack(alignment: .topLeading) {
            Color.black
            N7Image(index: recording ? 1643 : 1642, width: 240, height: 326).offset(y: 26)
            Text(title)
                .nano7Text(bold: false, size: 18, color: .white)
                .fixedSize()
                .frame(width: 240, height: 24)
                .offset(y: 60)
            Nano7RecorderDigits(seconds: Int(recorder.elapsed))
                .frame(width: 240, height: 56)
                .offset(y: 126)
            Text(Date.now.formatted(Date.FormatStyle(date: .numeric, time: .omitted, locale: Nano7Assets.shared.locale)))
                .nano7Text(bold: false, size: 17, color: Color(white: 0.6))
                .fixedSize()
                .frame(width: 240, height: 20)
                .offset(y: 209)
            N7Image(index: 1664).offset(x: 37, y: 242).accessibilityHidden(true)
            // The level: the empty bar with the full one over it, cut at the loudness.
            // It rests at zero until Record: the iPhone's microphone stays off before that.
            ZStack(alignment: .leading) {
                N7Image(index: 1665)
                N7Image(index: 1666)
                    .mask(alignment: .leading) { Rectangle().frame(width: 164 * (recording ? recorder.levels.last ?? 0 : 0)) }
            }
            .offset(x: 38, y: 306)
            .accessibilityHidden(true)
            N7Image(index: 1628, width: 240, height: 80).offset(y: 352)
            leftButton.offset(x: 11, y: 370)
            rightButton.offset(x: 126, y: 370)
            Nano7DarkStatusBar(playback: playback)
            if alert {
                Nano7MessageBox(message: recorder.isDenied ? s(0x0dad_11bb, "A microphone is required to record") : s(0x0dad_11ba, "No Microphone"),
                                button: s(0x0dad_0c35, "OK")) { alert = false }
            }
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }

    private var title: String {
        switch recorder.phase {
        case .idle: s(0x0dad_11ad, "Voice Memos")
        case .recording: s(0x0dad_11ae, "Recording...")
        case .paused: s(0x0dad_11af, "Paused")
        }
    }

    @ViewBuilder private var leftButton: some View {
        switch recorder.phase {
        case .idle: Nano7RecorderButton(title: s(0x0dad_11b3, "Record"), red: true, action: record)
        case .recording: Nano7RecorderButton(title: s(0x0dad_11b5, "Pause"), red: true) { recorder.pause() }
        case .paused: Nano7RecorderButton(title: s(0x0dad_11b7, "Resume"), red: true) { recorder.resume() }
        }
    }

    @ViewBuilder private var rightButton: some View {
        if recorder.phase == .idle {
            Nano7RecorderButton(title: s(0x0dad_11b4, "Memos"), red: false) { router.push(.list) }
        } else {
            Nano7RecorderButton(title: s(0x0dad_11b6, "Stop"), red: false) { recorder.stop() }
        }
    }

    private func record() {
        Task {
            await ClioRuntime.shared.recordMemo()
            if recorder.phase == .idle { alert = true }
        }
    }
}

/// `n7_1652`–`1661` with the colon `1663`: 174 wide for "00:00", as in the figure.
private struct Nano7RecorderDigits: View {
    let seconds: Int

    var body: some View {
        let text = seconds < 3600 ? String(format: "%02d:%02d", seconds / 60, seconds % 60)
            : String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        HStack(spacing: 0) {
            ForEach(Array(text.enumerated()), id: \.offset) { _, c in
                if let d = c.wholeNumberValue { N7Image(index: 1652 + d) } else { N7Image(index: 1663) }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// `n7_1631`／`1632` (red) and `1629`／`1630` (black), stretched between their caps.
private struct Nano7RecorderButton: View {
    let title: String
    let red: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(Style(title: title, red: red))
            .accessibilityLabel(title)
    }

    private struct Style: ButtonStyle {
        let title: String
        let red: Bool

        func makeBody(configuration: Configuration) -> some View {
            ZStack {
                if let ui = Nano7Assets.shared.image((red ? 1631 : 1629) + (configuration.isPressed ? 1 : 0)) {
                    Image(uiImage: ui)
                        .resizable(capInsets: EdgeInsets(top: 0, leading: 9, bottom: 0, trailing: 9), resizingMode: .stretch)
                }
                Text(title)
                    .nano7Text(bold: true, size: 17, color: .white, shadow: Color(white: 0, opacity: 0.45))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 8)
            }
            .frame(width: 103, height: 46)
            .contentShape(.rect)
        }
    }
}

// MARK: - The list

private struct Nano7MemoListScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let store: ReceivedMemoStore
    @State private var edit = PlayerPlaylistEditState()

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: s(0x0dad_11ad, "Voice Memos"), playback: playback)
            // Edit, and the microphone button (`n7_1636`) back to the recording screen.
            ZStack(alignment: .topLeading) {
                N7Image(index: 179, width: 240, height: 48)
                Group {
                    if edit.isEditing {
                        Nano7BitmapButton(title: s(0x0dad_11b2, "Done"), look: .done) { edit.end() }
                    } else {
                        Nano7BitmapButton(title: s(0x0dad_11b1, "Edit")) { edit.begin() }
                            .accessibilityHint(s(0x0dad_11c5, "Double-tap to select recordings to delete"))
                    }
                }
                .offset(x: 5, y: 6)
                .opacity(store.memos.isEmpty ? 0 : 1)
                Button { router.popToRecorder() } label: { EmptyView() }
                    .buttonStyle(MicrophoneStyle())
                    .accessibilityLabel(s(0x0dad_11c6, "Record"))
                    .offset(x: 197, y: 5)
            }
            .frame(width: 240, height: 48)
            if store.memos.isEmpty {
                Nano7NoMusic(height: nil, icon: 1627, title: s(0x0dad_11b8, "No Memos"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(store.memos) { memo in row(memo) }
                    }
                }
            }
        }
        .background(Color.white)
    }

    @ViewBuilder private func row(_ memo: ReceivedMemoStore.Memo) -> some View {
        if edit.isEditing {
            Nano7PlaylistEditRow(title: memo.nano7Title, subtitle: memo.nano7Date, armed: edit.armed == memo.id) {
                edit.toggleArm(memo.id)
            } delete: {
                if edit.confirmDelete(memo.id) { store.delete(memo) }
                if store.memos.isEmpty { edit.end() }
            }
        } else {
            Nano7Row(icon: nil, title: memo.nano7Title, subtitle: memo.nano7Date, chevron: false) {
                router.push(.player(memo.id))
            }
        }
    }

    private struct MicrophoneStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            N7Image(index: configuration.isPressed ? 1637 : 1636).contentShape(.rect)
        }
    }
}

// MARK: - Labels

private struct Nano7MemoLabelScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let store: ReceivedMemoStore
    let id: String

    var body: some View {
        let tag = store.memos.first { $0.id == id }?.record.tag
        Nano7GroupedScreen(title: s(0x0dad_119c, "Label"), playback: playback) {
            Nano7Group(rows: VoiceMemoTag.nano7.map { t in
                (Nano7GroupedRowContent(title: t.nano7Title, accessory: t == tag ? .checkmark : .none), {
                    store.setTag(id, t)
                    router.back()
                })
            }, router: router)
        }
    }
}

// MARK: - Playing

/// Now Playing with a memo's controls: 30-second rewind, speed, and the label list.
private struct Nano7MemoPlayerScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let store: ReceivedMemoStore
    let id: String
    @State private var showsControls = true
    @State private var scrub: Double?
    @State private var scrubber: PlayerScrubber?

    private typealias L = PlayerNowPlayingLayout

    var body: some View {
        if let memo = store.memos.first(where: { $0.id == id }) {
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in screen(memo) }
                .onAppear {
                    // Guide p. 44: a tapped recording starts to play.
                    guard store.playingID != id else { return }
                    _ = playback.handle(.pause)
                    store.togglePlay(memo)
                }
        } else {
            Color.black
        }
    }

    private func screen(_ memo: ReceivedMemoStore.Memo) -> some View {
        let here = store.playingID == id
        let elapsed = scrub ?? (here ? store.position : 0)
        let playing = here && store.isPlaying
        let a = Nano7Assets.shared
        return ZStack(alignment: .topLeading) {
            Color.black
            N7Image(index: 1268, width: L.artworkSize, height: L.artworkSize).offset(y: L.artworkTop)
            N7Image(index: L.headerImage).nano7Metal(.header, height: 104).allowsHitTesting(false)
            Color.clear
                .frame(width: 240, height: canvas - L.bottomPanelHeight - L.textBandTop)
                .contentShape(.rect)
                .offset(y: L.textBandTop)
                .onTapGesture {
                    withAnimation(.nano7(showsControls ? Nano7Transitions.nowPlayingControlsHide : Nano7Transitions.nowPlayingControlsShow)) {
                        showsControls.toggle()
                    }
                }
            VStack(spacing: 0) {
                Text(memo.nano7Title).nano7Text(bold: true, size: 16, color: .white).lineLimit(1).frame(height: 17)
                Text(memo.nano7Date).nano7Text(bold: true, size: 16, color: Color(white: 0.75)).lineLimit(1).frame(height: 17)
            }
            .frame(width: 240, height: L.textBandHeight)
            .offset(y: L.textBandTop)
            .allowsHitTesting(false)
            if showsControls {
                overlay(memo, elapsed: elapsed).offset(y: L.artworkTop).transition(.opacity)
            }
            N7Image(index: L.bottomPanelImage).nano7Metal(.controls, height: L.bottomPanelHeight).offset(y: canvas - L.bottomPanelHeight).allowsHitTesting(false)
            let y = canvas - L.transportCenterFromBottom, cx = L.transportCenterX
            Button { store.seek(memo, to: 0) } label: { Nano7MetalIcon(index: 1317).frame(width: 79, height: 70) }
                .accessibilityLabel(a.string(0x0dad_0ce6, "Previous track"))
                .buttonStyle(Nano7IconPressStyle())
                .offset(x: cx[0] - 39.5, y: y - 35)
            Button {
                if !here { store.togglePlay(memo) } else if playing { store.pausePlaying() } else { store.resumePlaying() }
            } label: { Nano7MetalIcon(index: playing ? 1320 : 1319).frame(width: 81, height: 70) }
                .accessibilityLabel(playing ? a.string(0x0dad_0cec, "Pause") : a.string(0x0dad_0ceb, "Play"))
                .buttonStyle(Nano7IconPressStyle())
                .offset(x: cx[1] - 40.5, y: y - 35)
            // Guide p. 45: ⏭ goes to the end of the recording.
            Button { store.stopPlaying() } label: { Nano7MetalIcon(index: 1318).frame(width: 78, height: 70) }
                .accessibilityLabel(a.string(0x0dad_0ce8, "Next track"))
                .buttonStyle(Nano7IconPressStyle())
                .offset(x: cx[2] - 39, y: y - 35)
            Nano7VolumeSlider()
                .frame(width: 240, height: 45)
                .offset(y: canvas - L.volumeCenterFromBottom - 22.5)
            Nano7DarkStatusBar(playback: playback)
        }
        .frame(width: 240, height: canvas, alignment: .topLeading)
    }

    private let canvas = 432.0

    private func overlay(_ memo: ReceivedMemoStore.Memo, elapsed: Double) -> some View {
        let top = L.artworkTop, duration = memo.record.duration, x = L.secondRowX
        let a = Nano7Assets.shared
        return ZStack(alignment: .topLeading) {
            N7Image(index: L.overlayImage, width: 240, height: L.overlayHeight).nano7Metal(.overlay, height: L.overlayHeight)
            Text(PlayerTrackTime.elapsed(elapsed))
                .nano7Text(bold: true, size: 14, color: .white)
                .fixedSize()
                .frame(height: 16)
                .offset(x: 10, y: L.timeCenterY - top - 8)
            Text(PlayerTrackTime.remaining(elapsed: elapsed, duration: duration))
                .nano7Text(bold: true, size: 14, color: .white)
                .fixedSize()
                .frame(width: 216, height: 16, alignment: .trailing)
                .offset(x: 10, y: L.timeCenterY - top - 8)
            Nano7SliderTrack(fraction: duration > 0 ? min(1, elapsed / duration) : 0, knob: scrubber == nil ? 1352 : 1353)
                .accessibilityElement()
                .accessibilityLabel(a.string(0x0dad_0b16, "Track position"))
                .accessibilityValue(PlayerTrackTime.elapsed(elapsed))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            Nano7ControlDrag.isActive = true
                            if scrubber == nil {
                                scrubber = PlayerScrubber(value: elapsed, duration: duration,
                                                         trackWidth: PlayerSliderGeometry().width - 14, startX: v.startLocation.x)
                            }
                            scrub = scrubber?.move(x: v.location.x, below: v.location.y - 45)
                        }
                        .onEnded { _ in
                            Nano7ControlDrag.isActive = false
                            if let scrub { store.seek(memo, to: scrub) }
                            scrub = nil
                            scrubber = nil
                        }
                )
                .offset(y: L.scrubberCenterY - top - 22.5)
            Group {
                Button { store.seek(memo, to: max(0, elapsed - 30)) } label: { Nano7MetalIcon(index: 1301) }
                    .accessibilityLabel(a.string(0x0dad_0cf4, "30-second rewind"))
                    .offset(x: x[1])
                // 1X, 2X, ½X, as the guide lists them.
                Button { store.rate = store.rate == 1 ? 2 : store.rate == 2 ? 0.5 : 1 } label: {
                    Nano7MetalIcon(index: store.rate == 1 ? 1298 : store.rate == 2 ? 1299 : 1300)
                }
                .accessibilityLabel(store.rate == 1 ? a.string(0x0dad_0cf5, "Playback speed, Normal")
                    : store.rate == 2 ? a.string(0x0dad_0cf6, "Playback speed, Double") : a.string(0x0dad_0cf7, "Playback speed, Half"))
                .offset(x: x[2])
                Button { router.push(.labels(id)) } label: { Nano7MetalIcon(index: 1297) }
                    .accessibilityLabel(a.string(0x0dad_0cf2, "Label Listing"))
                    .offset(x: x[3])
            }
            .buttonStyle(.plain)
            .offset(y: L.secondRowCenterY - top - 22)
        }
        .frame(width: 240, height: L.overlayHeight, alignment: .topLeading)
    }
}
