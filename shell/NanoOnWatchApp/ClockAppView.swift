import NanoOnWatchCore
import SwiftUI

public struct ClockAppView: View {
    @Bindable var store: PlayerOSStore
    @Environment(\.nanoCanvasHeight) private var canvasHeight
    @State private var showFacePicker = false
    @State private var showFaceArrows = false
    @State private var pageDrag: CGFloat = 0
    /// Crown steps past the end of a page, and when a page last turned.
    @State private var past = 0
    @State private var turnedAt = Date.distantPast

    public var body: some View {
        ZStack(alignment: .top) {
            Color.black.frame(width: 240, height: canvasHeight)

            // Hand-rolled pager: a watchOS TabView reserves space at the bottom of its
            // pages, which clipped the last rows of the 240x240 canvas.
            HStack(spacing: 0) {
                // The face is the firmware's 240x240 drawing; `ClockFaceInCanvas` fills the
                // bands above and below it from the plate's own edges.
                ClockFaceInCanvas(plate: store.settings.clockFace.model.plate) {
                    WatchFaceCanvas(store: store, showFacePicker: $showFacePicker, showFaceArrows: $showFaceArrows)
                }

                StopwatchView(store: store)
                TimerView(store: store)
            }
            .frame(width: 240, height: canvasHeight, alignment: .leading)
            .offset(x: -CGFloat(store.clockTab) * 240 + pageDrag)
            .clipped()
            .gesture(pageSwipe)

            if !showFacePicker {
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { NanoImage($0 == store.clockTab ? "n6_0953" : "n6_0952").frame(width: 8, height: 8) }
                }
                .padding(.bottom, 4)
                .frame(height: canvasHeight, alignment: .bottom)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            }

            if showFacePicker {
                ClockFaceQuickPicker(store: store, isPresented: $showFacePicker)
                    .nanoSheetLayer()
            }
        }
        .nanoScreenFrame()
        .nanoDial(turn: turn)
        .nanoPress { press() }
        .nanoTurnsWithWrist(store.clockTab == 0)
    }

    // One-handed (使用者要求的擴充，非韌體).

    /// The crown turns the pages; with the arrows on the face it changes the face, and on
    /// a timer at rest its minutes.
    private func turn(_ steps: Int) {
        // What is left of the turn that brought the page.
        guard Date().timeIntervalSince(turnedAt) > 0.6 else { turnedAt = Date(); return }
        let timer = store.timer
        switch store.clockTab {
        case 0 where showFaceArrows:
            store.cycleClockFace(by: steps > 0 ? 1 : -1)
        case 2 where !timer.isRunning && !timer.isRinging && timer.remaining == TimeInterval(timer.durationSeconds):
            store.timer.setDuration(seconds: max(60, timer.durationSeconds + steps * 60))
        default: turnPage(steps)
        }
    }

    private func turnPage(_ steps: Int) {
        past = (past.signum() == steps.signum() ? past : 0) + steps
        guard abs(past) >= 3 else { return }
        let page = store.clockTab + past.signum()
        past = 0
        turnedAt = Date()
        if page < 0 {
            _ = store.pop()
        } else if page <= 2 {
            withAnimation(.nano(PlayerTransitions.clockPageSettle)) { store.clockTab = page }
        }
    }

    private func press() {
        switch store.clockTab {
        case 0: withAnimation(.nano(PlayerTransitions.clockFaceArrows)) { showFaceArrows.toggle() }
        case 1: store.stopwatch.toggleStartStop()
        default: store.timer.toggle()
        }
    }

    /// Swipe left/right between the clock, stopwatch and timer pages.
    private var pageSwipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard abs(value.translation.width) > abs(value.translation.height) else { return }
                pageDrag = value.translation.width
            }
            .onEnded { value in
                guard abs(value.translation.width) > abs(value.translation.height) else {
                    withAnimation(.nano(PlayerTransitions.clockPageSettle)) { pageDrag = 0 }
                    return
                }
                if value.translation.width < -60, store.clockTab < 2 {
                    store.clockTab += 1
                } else if value.translation.width > 60, store.clockTab > 0 {
                    store.clockTab -= 1
                }
                withAnimation(.nano(PlayerTransitions.clockPageSettle)) { pageDrag = 0 }
            }
    }
}

private struct WatchFaceCanvas: View {
    @Bindable var store: PlayerOSStore
    @Binding var showFacePicker: Bool
    @Binding var showFaceArrows: Bool
    @Environment(\.nanoCanvas) private var canvas
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        ZStack {
            faceTimeline

            // User Guide p.43: Tap watch face to show left/right arrows for cycling faces
            if showFaceArrows {
                HStack {
                    Button { store.cycleClockFace(by: -1) } label: {
                        NanoImage("n6_0214").frame(width: 33, height: 35).scaleEffect(x: -1)
                            .frame(width: 48, height: 60).contentShape(.rect)
                    }
                    .buttonStyle(NanoPlainStyle())
                    .accessibilityLabel(Text(store.settings.language == .zhTW ? "上一個錶盤" : "Previous Watch Face"))
                    Spacer()
                    Button { store.cycleClockFace(by: 1) } label: {
                        NanoImage("n6_0214").frame(width: 33, height: 35)
                            .frame(width: 48, height: 60).contentShape(.rect)
                    }
                    .buttonStyle(NanoPlainStyle())
                    .accessibilityLabel(Text(store.settings.language == .zhTW ? "下一個錶盤" : "Next Watch Face"))
                }
            }
        }
        .frame(width: 240, height: 240)
        .clipped()
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.nano(PlayerTransitions.clockFaceArrows)) {
                showFaceArrows.toggle()
            }
        }
        .onLongPressGesture(minimumDuration: 0.45) {
            showFacePicker = true
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(store.settings.clockFace.displayName))
        .accessibilityHint(Text(store.settings.language == .zhTW ? "點兩下來顯示錶盤控制項目" : "Double-tap to show watch face controls"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            withAnimation(.nano(PlayerTransitions.clockFaceArrows)) { showFaceArrows.toggle() }
        }
        .accessibilityAction(named: Text(store.settings.language == .zhTW ? "選擇錶盤" : "Choose Watch Face")) {
            showFacePicker = true
        }
    }

    /// Only the face itself is under the timeline. A face with a sweeping hand redraws
    /// often enough that no point of it moves more than half a screen pixel between
    /// frames (about 30 a second for a second hand); any other face shows the same
    /// picture for a whole second and redraws once a second. Every frame is drawn at
    /// its exact moment (docs/NANO6-PERF.md).
    @ViewBuilder
    private var faceTimeline: some View {
        let model = store.settings.clockFace.model
        if let interval = model.sweepFrameInterval(pixelsPerUnit: canvas.scale * Double(displayScale)) {
            TimelineView(.animation(minimumInterval: interval)) { context in face(model, at: context.date) }
        } else {
            TimelineView(WholeSecondSchedule()) { context in face(model, at: context.date) }
        }
    }

    private func face(_ model: ClockFaceModel, at date: Date) -> some View {
        ClockFaceCanvas(
            model: model,
            angles: ClockAngles(date: clockDate(date)),
            is24Hour: store.settings.is24HourTime,
            steps: store.fitness.steps
        )
    }

    private func clockDate(_ now: Date) -> Date {
        #if DEBUG
        if let fixed = NanoDebugClock.fixedDate { return fixed }
        #endif
        return now
    }
}

/// One entry at every whole second.
private struct WholeSecondSchedule: TimelineSchedule {
    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        var next = Date(timeIntervalSinceReferenceDate: startDate.timeIntervalSinceReferenceDate.rounded(.down))
        return AnyIterator {
            defer { next += 1 }
            return next
        }
    }
}

#if DEBUG
/// `-nano6DebugClockDate "2011-04-24 10:09:26"` freezes the clock so a screenshot can be
/// compared with the firmware's own render of that moment.
enum NanoDebugClock {
    static let fixedDate: Date? = {
        let raw = UserDefaults.standard.string(forKey: "nano6DebugClockDate")
            ?? ProcessInfo.processInfo.arguments.firstIndex(of: "-nano6DebugClockDate")
                .flatMap { ProcessInfo.processInfo.arguments.indices.contains($0 + 1)
                    ? ProcessInfo.processInfo.arguments[$0 + 1] : nil }
        guard let raw else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) { return date }
        }
        return nil
    }()
}
#endif

private struct ClockFaceQuickPicker: View {
    @Bindable var store: PlayerOSStore
    @Binding var isPresented: Bool
    @Environment(\.nanoCanvas) private var canvas

    private let columns = [
        GridItem(.fixed(68), spacing: 8),
        GridItem(.fixed(68), spacing: 8),
        GridItem(.fixed(68), spacing: 8),
    ]

    var body: some View {
        VStack(spacing: 0) {
            Nano6Slice(name: "n6_0007")
                .frame(height: Nano6Layout.titleBar)
                .overlay { Text(store.settings.language == .zhTW ? "選擇錶盤" : "Watch Faces").font(.nanoBold(17)).foregroundStyle(.black) }
                .padding(.top, canvas.screenTop)
                .background(.black)
            Nano6ButtonBar {
                Nano6Button(title: store.settings.language == .zhTW ? "完成" : "Done", look: .barBlue, width: 232) { isPresented = false }
            }

            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(ClockFaceID.allCases) { face in
                        Button {
                            store.settings.clockFace = face
                            isPresented = false
                        } label: {
                            NanoImage(face.previewAsset)
                                .frame(width: 66, height: 66)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    if store.settings.clockFace == face {
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Color(hex: 0x5AC8FA), lineWidth: 2.5)
                                    }
                                }
                        }
                        .buttonStyle(NanoPlainStyle())
                        .nanoTarget(face.displayName) {
                            store.settings.clockFace = face
                            isPresented = false
                        }
                        .accessibilityLabel(Text(face.displayName))
                        .accessibilityAddTraits(store.settings.clockFace == face ? .isSelected : [])
                    }
                }
                .padding(8)
            }
            .nanoListClearance()
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .frame(width: 240)
        .background(Color.black.opacity(0.95))
    }
}

// Looks and measures of both pages: the user guide's 1:1 pictures, p.44.

private let clockGrey = Color(hex: 0x7E8488)
private let digitWhite = Color(hex: 0xD6D6D6)

/// 00:00 with the hundredths small beside it, mirrored in the floor.
private struct ClockDigits: View {
    let time: TimeInterval

    var body: some View {
        let t = max(0, time)
        let hours = Int(t) / 3600
        let size: CGFloat = hours > 0 ? 50 : 75
        let digits = hours > 0 ? String(format: "%d:%02d:%02d", hours, Int(t) / 60 % 60, Int(t) % 60)
                               : String(format: "%02d:%02d", Int(t) / 60, Int(t) % 60)
        Nano6Reflected(size: size) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(digits).font(.nanoBold(size))
                Text(String(format: "%02d", Int(t * 100) % 100)).font(.nanoBold(19)).frame(width: 24, alignment: .leading)
            }
            .monospacedDigit()
            .foregroundStyle(LinearGradient(colors: [.white, Color(hex: 0xB4B4B4)], startPoint: .top, endPoint: .bottom))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(digits))
    }
}

/// The dark room both stand in, and the strip with the buttons.
private struct ClockRoom<Content: View, Buttons: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let buttons: Buttons
    @Environment(\.nanoCanvas) private var canvas

    var body: some View {
        ZStack(alignment: .bottom) {
            NanoImage("n6_0956", contentMode: .fill).frame(width: 240, height: canvas.canvasHeight).clipped()
            ZStack { content }.frame(width: 240, height: canvas.canvasHeight)
            Nano6ButtonPanel { buttons }
        }
        .frame(width: 240, height: canvas.canvasHeight)
    }
}

public struct StopwatchView: View {
    let store: PlayerOSStore
    @Environment(\.nanoCanvas) private var canvas

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let watch = store.stopwatch
        let top = canvas.screenTop
        let inset = canvas.cornerInset(y0: 177, y1: 220)
        ClockRoom {
            if watch.laps.isEmpty {
                Text(zh ? "碼錶" : "Stopwatch").font(.nano(14)).foregroundStyle(clockGrey).at(120, top + 13)
            } else {
                HStack {
                    Text(zh ? "第 \(watch.laps.count + 1) 次" : "Lap \(watch.laps.count + 1)")
                    Spacer()
                    Text(LapText.lap(max(0, watch.elapsed - watch.laps.reduce(0, +)))).monospacedDigit()
                }
                .font(.nanoBold(16.4))
                .foregroundStyle(digitWhite)
                .frame(width: 189)
                .at(105.5, top + 20)
                Button { store.push(.lapSummary) } label: { ListSign().frame(width: 44, height: 44).contentShape(.rect) }
                    .buttonStyle(NanoPlainStyle())
                    .nanoTarget(zh ? "計次摘要" : "Lap Summary") { store.push(.lapSummary) }
                    .accessibilityLabel(Text(zh ? "計次摘要" : "Lap Summary"))
                    .at(220, top + 20)
            }
            ClockDigits(time: watch.elapsed).at(119, top + 97 + (canvas.screenHeight - 240) / 2)
        } buttons: {
            HStack(spacing: 16) {
                Nano6Button(title: watch.isRunning ? (zh ? "停止" : "Stop") : (zh ? "開始" : "Start"),
                            look: watch.isRunning ? .red : .green, width: 98 - inset, allowsPress: false) { store.stopwatch.toggleStartStop() }
                Nano6Button(title: watch.isRunning ? (zh ? "計次" : "Lap") : (zh ? "重置" : "Reset"),
                            look: .grey, width: 98 - inset, allowsPress: false) {
                    if store.stopwatch.isRunning { store.stopwatch.lap() } else { store.stopwatch.reset() }
                }
                .disabled(!watch.isRunning && watch.elapsed == 0)
            }
        }
    }
}

enum LapText {
    static func lap(_ t: TimeInterval) -> String {
        let s = Int(t)
        let rest = String(format: "%02d:%02d.%02d", s / 60 % 60, s % 60, Int(t * 100) % 100)
        return s >= 3600 ? "\(s / 3600):" + rest : rest
    }
}

/// The round list sign beside the lap time (figure p.44).
private struct ListSign: View {
    var body: some View {
        Circle().fill(Color(hex: 0x8A8D90)).frame(width: 24, height: 24)
            .overlay {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 1.5) { Rectangle().frame(width: 2, height: 2); Rectangle().frame(width: 9, height: 2) }
                    }
                }
                .foregroundStyle(Color(hex: 0x24282B))
            }
    }
}

/// `0x0dad10ee`: every lap, the first at the top.
struct LapSummaryView: View {
    let store: PlayerOSStore

    var body: some View {
        let zh = store.settings.language == .zhTW
        let laps = store.stopwatch.laps
        Nano6ListPage(store: store, title: zh ? "計次摘要" : "Lap Summary") {
            ForEach(laps.indices.reversed(), id: \.self) { i in
                Nano6RowBody(title: zh ? "第 \(laps.count - i) 次" : "Lap \(laps.count - i)", textEnd: 130) { _ in
                    Text(LapText.lap(laps[i])).font(.nano(18)).monospacedDigit().foregroundStyle(Nano6Color.grey).padding(.trailing, 6)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

extension TimerState {
    /// The button: Start, Stop, or silence while it rings.
    @MainActor
    mutating func toggle() {
        if isRunning || isRinging {
            NanoAssetLoader.shared.stopSound()
            cancel()
        } else {
            start()
        }
    }

    static func toneTitle(_ file: String, _ zh: Bool) -> String {
        let name = file.replacingOccurrences(of: ".m4a", with: "")
        guard zh else { return name }
        return ["Alarm": "警報器", "Digital": "數位鈴聲", "Ascending": "上升音階", "Bell Tower": "鐘塔", "Sonar": "聲納"][name] ?? name
    }

    func endTitle(_ zh: Bool) -> String {
        action == .sleepDevice ? (zh ? "讓 iPod 進入睡眠" : "Sleep iPod") : Self.toneTitle(alarmTone, zh)
    }
}

public struct TimerView: View {
    @Bindable var store: PlayerOSStore
    @Environment(\.nanoCanvas) private var canvas

    private var isResting: Bool {
        let t = store.timer
        return !t.isRunning && !t.isRinging && (t.remaining <= 0 || t.remaining == TimeInterval(t.durationSeconds))
    }

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let top = canvas.screenTop, drop = canvas.screenHeight - 240
        ClockRoom {
            if isResting {
                VStack(spacing: 0) {
                    Color.black.frame(height: top)
                    Nano6WheelPair(
                        left: Nano6Wheel(labels: (0..<24).map(String.init), unit: zh ? "小時" : "hours", numberEnd: 55, unitStart: 64, index: part(3600, 24)),
                        right: Nano6Wheel(labels: (0..<60).map(String.init), unit: zh ? "分鐘" : "mins", numberEnd: 55, unitStart: 64, index: part(60, 60))
                    )
                    Spacer(minLength: 0)
                }
                Text(zh ? "計時器" : "Timer").font(.nano(14)).foregroundStyle(clockGrey).at(120, top + 13)
            } else {
                VStack(spacing: 1) {
                    Text(zh ? "當計時器結束時" : "When Timer Ends").foregroundStyle(clockGrey)
                    Text(store.timer.endTitle(zh)).foregroundStyle(.white)
                }
                .font(.nano(14))
                .at(120, top + 27)
                ClockDigits(time: store.timer.remaining).at(119, top + 97 + drop / 2)
            }
        } buttons: {
            // A timer another part of the app paused goes on from here.
            let isOn = store.timer.isRunning || store.timer.isRinging
            Nano6Button(title: isOn ? (zh ? "停止" : "Stop") : (zh ? "開始" : "Start"), look: isOn ? .red : .green, width: 113, allowsPress: false) {
                store.timer.toggle()
            }
        }
        .overlay {
            Button { store.push(.timerEnd) } label: { NanoImage("n6_1295").frame(width: 30, height: 30).frame(width: 44, height: 44).contentShape(.rect) }
                .buttonStyle(NanoPlainStyle())
                .accessibilityLabel(Text(zh ? "設定計時器事件" : "Set Timer Event"))
                .at(224 - max(0, canvas.cornerInset(y0: 212, y1: 236, drop: drop) - 6), top + 224 + drop)
        }
    }

    /// Hours or minutes of the length that is set.
    private func part(_ unit: Int, _ range: Int) -> Binding<Int> {
        Binding {
            store.timer.durationSeconds / unit % range
        } set: { value in
            let old = store.timer.durationSeconds / unit % range
            store.timer.setDuration(seconds: max(60, store.timer.durationSeconds + (value - old) * unit))
        }
    }
}

/// ⓘ: what happens at the end (figure p.45). Set keeps it, Cancel goes back.
struct TimerEndView: View {
    let store: PlayerOSStore
    @State private var sleeps = false
    @State private var tone = ""

    var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "當計時器結束時" : "When Timer Ends")
            Nano6ButtonBar {
                Nano6Button(title: zh ? "取消" : "Cancel", width: 112) { leave() }
                Nano6Button(title: zh ? "設定" : "Set", width: 112) {
                    store.timer.action = sleeps ? .sleepDevice : .alarm
                    if !sleeps { store.timer.alarmTone = tone }
                    leave()
                }
            }
            ScrollView {
                VStack(spacing: 0) {
                    SettingsCheckRow(title: zh ? "讓 iPod 進入睡眠" : "Sleep iPod", selected: sleeps) {
                        NanoAssetLoader.shared.stopSound()
                        sleeps = true
                    }
                    ForEach(TimerState.availableTones, id: \.self) { file in
                        SettingsCheckRow(title: TimerState.toneTitle(file, zh), selected: !sleeps && tone == file) {
                            (sleeps, tone) = (false, file)
                            NanoAssetLoader.shared.playSound(named: file)
                        }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
        .onAppear { (sleeps, tone) = (store.timer.action == .sleepDevice, store.timer.alarmTone) }
        .onDisappear { if !store.timer.isRinging { NanoAssetLoader.shared.stopSound() } }
    }

    private func leave() { _ = store.pop() }
}

/// `0x0dad0c5d`: the timer has run out; it rings until OK.
struct TimerDoneView: View {
    let store: PlayerOSStore

    var body: some View {
        let zh = store.settings.language == .zhTW
        ZStack {
            if store.timer.isRinging {
                Nano6Alert(title: zh ? "計時器完成" : "Timer Done") {
                    Nano6Button(title: zh ? "好" : "OK", look: .alert, width: 202) { store.timer.toggle() }
                }
                .nanoSheetLayer(NanoCrown.Layer.alert)
            }
        }
        .onChange(of: store.timer.isRinging) { _, ringing in
            if ringing {
                NanoAssetLoader.shared.playSound(named: store.timer.alarmTone, loops: -1)
            } else {
                NanoAssetLoader.shared.stopSound()
            }
        }
    }
}
