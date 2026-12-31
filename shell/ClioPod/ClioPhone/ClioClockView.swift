import NanoOnWatchCore
import SwiftUI

/// Clock: stopwatch and timer. The big numbers are plain Inter Tight Light
/// with tabular digits (104 pt on the type scale), as in the system Clock app. The light
/// follows the time of day: dawn 06–12, noon 12–18, night 18–06.
struct ClioClockView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.clioHeaderBack) private var back
    @Environment(\.clioStackNamespace) private var stackNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase

    /// Stopwatch (0) or timer (1); kept by the runtime so a timer link opens the timer.
    private var tab: Int {
        get { runtime.clockTab }
        nonmutating set { runtime.clockTab = newValue }
    }
    private var minutes: Int {
        get { runtime.drafts.timerMinutes }
        nonmutating set { runtime.drafts.timerMinutes = newValue }
    }
    @State private var pivot = ClioPivotDrag()
    @State private var pivotAxis: ClioGesture.Axis? = nil

    private var clock: ClioClockModel { runtime.clock }

    var body: some View {
        #if os(iOS)
        clockFeedback
            // The left edge belongs to the system back swipe: a drag that
            // starts there must never reach this gesture, or the system
            // gesture waits on it and the page cannot be swiped back.
            .contentShape(ClioClockSwipeArea())
            .gesture(ClioHorizontalPan(accepts: { dx in tab == 0 ? dx < 0 : dx > 0 },
                onChanged: { value in
                    // Reserve the left edge for the system interactive back gesture.
                    guard value.startLocation.x > ClioGesture.edge else { return }
                    let dx = value.translation.width, dy = value.translation.height
                    if pivotAxis == nil {
                        pivotAxis = ClioGesture.axis(dx: dx, dy: dy)
                    }
                    guard pivotAxis == .horizontal else { return }
                    pivot.track(dx, reduceMotion: reduceMotion)
                }, onEnded: { value in
                    let axis = pivotAxis
                    pivotAxis = nil
                    guard axis == .horizontal, value.startLocation.x > ClioGesture.edge else {
                        pivot.stop()
                        return
                    }
                    let dx = value.translation.width
                    let vx = value.velocity.width
                    let projected = ClioGesture.project(x: dx, v: vx)
                    let line = Double(ClioPivotDrag.line)
                    let turns = (tab == 0 ? projected < -line : projected > line) && (projected < 0) == (dx < 0)
                    ClioPivotDrag.end($pivot, dx: dx, velocity: vx, turns: turns, reduceMotion: reduceMotion) {
                        runtime.clockTab = (runtime.clockTab + 1) % 2
                    }
                }))
            .onDisappear {
                pivot.stop()
                pivotAxis = nil
            }
        #else
        clockFeedback
        #endif
    }

    /// The page and its haptics; the phone adds the sideways drag between the
    /// two tabs, the Mac and TV pick a tab with the pointer, keyboard or remote.
    private var clockFeedback: some View {
        clockContent
            .sensoryFeedback(.impact(weight: .light), trigger: clock.stopwatchRunning)
            .sensoryFeedback(.impact(weight: .light), trigger: clock.laps.count, condition: { old, new in new > old })
            .sensoryFeedback(.impact(weight: .light), trigger: clock.timerPhase, condition: { _, phase in
                phase == .running || phase == .paused
            })
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { clock.checkAlarms() }
            }
    }

    private var zooms: Bool { back != nil && ClioPageChange.shared.zooms }

    private var clockContent: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let preset = ClioClockLight.clockPreset(for: context.date)
            ZStack {
                ClioLight(palette: preset.palette, sourceID: preset.rawValue,
                          wash: clock.timerPhase == .finished ? .timerDone : nil)
                VStack(alignment: .leading, spacing: 0) {
                    if zooms {
                        // The page's word is the way back; the two names go under it.
                        ClioScreenTitle(title: String(localized: "clock"))
                            .padding(.leading, ClioLayout.leading)
                            .padding(.top, verticalSizeClass == .compact ? 0 : ClioLayout.titleBelowBar)
                    }
                    ClioPivotHeader(titles: [String(localized: "stopwatch"), String(localized: "timer")],
                                    selection: $runtime.clockTab,
                                    matchedID: "clio-word-clock",
                                    matchedNamespace: stackNamespace,
                                    // A dial page: the time is the screen, the
                                    // two page names stay small (12-20 I6).
                                    size: 30,
                                    rotates: false,
                                    focusPrefix: "clocktab")
                        .clioRise(index: 0)
                        .padding(.leading, ClioLayout.leading)
                        .padding(.top, zooms ? 14 : verticalSizeClass == .compact ? 0 : ClioLayout.titleBelowBar)
                        .clioReadableMeasure(maxWidth: 720)
                    Text(ClioLunarCalendar.displayString(for: context.date))
                        .font(ClioType.note13())
                        .clioOnLight(.secondary)
                        .clioRise(index: 1)
                        .padding(.leading, ClioLayout.leading)
                        .padding(.top, 4)
                        .accessibilityLabel(Text(ClioLunarCalendar.displayString(for: context.date)))
                        .clioReadableMeasure(maxWidth: 720)
                    Group {
                        if tab == 0 {
                            stopwatch
                        } else {
                            timer
                        }
                    }
                    .clioPivotPage(tab, drag: pivot)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clioZoomPage(title: String(localized: "clock"))
            }
        }
        .clioLocalBack(enabled: zooms && tab == 0) { back?() }
        #if os(iOS)
        .toolbar {
            // An empty bar folds away; the word would land higher than elsewhere.
            if zooms { ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) } }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        #endif
        .clioBottomBar { actionBar }
        .clioArrives()
    }

    private var actionBar: some View {
        HStack(spacing: 12) {
            if tab == 0 {
                stopwatchActions
            } else {
                timerActions
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var stopwatchActions: some View {
        if clock.stopwatchRunning {
            ClioGlassCapsuleButton(systemName: "flag.fill", title: String(localized: "lap"),
                                   keepsTitle: true, focusID: "clock:lap") {
                clock.lap()
            }
            Spacer(minLength: 8)
            ClioGlassCapsuleButton(systemName: "stop.fill", title: String(localized: "stop"),
                                   keepsTitle: true, focusID: "clock:stop") {
                clock.stop()
            }
        } else {
            if clock.elapsed() > 0 || !clock.laps.isEmpty {
                ClioGlassCapsuleButton(systemName: "arrow.counterclockwise",
                                       title: String(localized: "reset"), keepsTitle: true,
                                       focusID: "clock:reset") {
                    clock.reset()
                }
            }
            Spacer(minLength: 8)
            ClioGlassCapsuleButton(systemName: "play.fill", title: String(localized: "start"),
                                   keepsTitle: true, focusID: "clock:start") {
                clock.start()
            }
        }
    }

    @ViewBuilder
    private var timerActions: some View {
        switch clock.timerPhase {
        case .idle:
            Spacer(minLength: 0)
            ClioGlassCapsuleButton(systemName: "play.fill", title: String(localized: "start"),
                                   keepsTitle: true, focusID: "clock:timer-start") {
                clock.startTimer(minutes: minutes,
                                 label: runtime.drafts.timerLabel.trimmingCharacters(in: .whitespaces))
            }
        case .running, .paused:
            ClioGlassCapsuleButton(systemName: "xmark", title: String(localized: "cancel"),
                                   keepsTitle: true, focusID: "clock:cancel") {
                clock.cancelTimer()
            }
            Spacer(minLength: 8)
            ClioGlassCapsuleButton(systemName: clock.timerPhase == .paused ? "play.fill" : "pause.fill",
                                   title: clock.timerPhase == .paused ? String(localized: "resume")
                                                                      : String(localized: "pause"),
                                   keepsTitle: true, focusID: "clock:pause") {
                if clock.timerPhase == .paused { clock.resumeTimer() } else { clock.pauseTimer() }
            }
        case .finished:
            Spacer(minLength: 0)
            ClioGlassCapsuleButton(systemName: "checkmark", title: String(localized: "ok"),
                                   keepsTitle: true, focusID: "clock:ok") {
                clock.dismissFinishedTimer()
            }
        }
    }

    /// A dial page: on iPad the time takes the screen's width, as on iPhone.
    private var dialMeasure: CGFloat { horizontalSizeClass == .regular ? clioWideMeasure : 720 }
    private var dialGrow: CGFloat { horizontalSizeClass == .regular ? 3 : 1 }

    // MARK: Stopwatch

    @ViewBuilder
    private var stopwatch: some View {
        GeometryReader { geo in
            let readableWidth = min(geo.size.width, dialMeasure)
            let numeralHeightCap: CGFloat? = verticalSizeClass == .compact ? max(48, geo.size.height * 0.36) : nil
            VStack(alignment: .leading, spacing: 0) {
                TimelineView(.periodic(from: .now, by: 0.03)) { ctx in
                    let elapsed = clock.elapsed(at: ctx.date)
                    let parts = Self.split(ClioClockModel.format(elapsed))
                    HStack(alignment: .lastTextBaseline, spacing: 8) {
                        ClioClockNumerals(text: parts.main,
                                          maxWidth: readableWidth - ClioLayout.leading * 2 - 72,
                                          maxHeight: numeralHeightCap,
                                          grow: dialGrow)
                        Text(parts.fraction)
                            .font(ClioType.numerals(size: (verticalSizeClass == .compact ? 18 : 22) * (dialGrow > 1 ? 2 : 1)))
                            .clioOnLight(.secondary)
                            .monospacedDigit()
                    }
                    .padding(.leading, ClioLayout.leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(ClioClockModel.format(elapsed)))
                }
                .clioRise(index: 2)
                .padding(.top, verticalSizeClass == .compact ? 8 : ClioLayout.titleGap)

                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(clock.laps.enumerated()), id: \.offset) { index, split in
                            HStack(alignment: .firstTextBaseline) {
                                Text(String(format: String(localized: "lap %lld"), clock.laps.count - index))
                                    .font(ClioType.body17())
                                    .clioOnLight(.focus)
                                Spacer()
                                Text(ClioClockModel.format(split))
                                    .font(ClioType.secondary15())
                                    .clioOnLight(.glow)
                                    .monospacedDigit()
                            }
                            .padding(.leading, ClioLayout.leading)
                            .padding(.trailing, ClioLayout.leading)
                            .padding(.vertical, 8)
                        }
                    }
                    .padding(.bottom, ClioLayout.contentBottom)
                    .frame(maxWidth: 720, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .modifier(ClioSoftTop(height: ClioLayout.titleGap))
            }
            .clioReadableMeasure(maxWidth: dialMeasure)
        }
    }

    // MARK: Timer

    @ViewBuilder
    private var timer: some View {
        GeometryReader { geo in
            let readableWidth = min(geo.size.width, dialMeasure)
            ScrollView {
                switch clock.timerPhase {
                case .idle:
                    idleTimer(width: readableWidth).clioRise(index: 2)
                case .running, .paused:
                    runningTimer(width: readableWidth).clioRise(index: 2)
                case .finished:
                    finishedTimer(width: readableWidth).clioRise(index: 2)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clioReadableMeasure(maxWidth: dialMeasure)
        }
    }

    private func idleTimer(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ClioClockNumerals(text: String(format: "%02d:00", minutes),
                              maxWidth: width - ClioLayout.leading * 2, grow: dialGrow)
                .padding(.leading, ClioLayout.leading)
                .padding(.top, ClioLayout.titleGap)
            HStack(spacing: 12) {
                ForEach([1, 5, 10, 25], id: \.self) { m in
                    ClioTextToggle(title: "\(m)m", active: minutes == m) {
                        minutes = m
                    }
                }
                ClioTextToggle(title: "−1", active: false) {
                    minutes = min(max(minutes - 1, 1), 1439)
                }
                ClioTextToggle(title: "+1", active: false) {
                    minutes = min(max(minutes + 1, 1), 1439)
                }
            }
            .padding(.leading, ClioLayout.leading)
            .padding(.top, 4)
            ClioInputField(placeholder: String(localized: "Label (optional)"), text: Bindable(runtime.drafts).timerLabel,
                           searches: false)
                .padding(.horizontal, ClioLayout.leading)
                .padding(.top, 16)
            alarmsOffNote
            Spacer(minLength: 0)
        }
        .padding(.bottom, ClioLayout.contentBottom)
    }

    private func runningTimer(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                ClioClockNumerals(text: ClioClockModel.format(clock.remaining(at: ctx.date), hundredths: false),
                                  maxWidth: width - ClioLayout.leading * 2, grow: dialGrow)
                    .padding(.leading, ClioLayout.leading)
                    .padding(.top, ClioLayout.titleGap)
            }
            if !clock.timerLabel.isEmpty {
                Text(clock.timerLabel)
                    .font(ClioType.row22(clock.timerLabel))
                    .clioOnLight(.focus)
                    .padding(.leading, ClioLayout.leading)
                    .padding(.top, 16)
            }
            if clock.timerPhase == .paused {
                Text(String(localized: "paused"))
                    .font(ClioType.secondary15())
                    .clioOnLight(.glow)
                    .padding(.leading, ClioLayout.leading)
                    .padding(.top, 4)
            }
            alarmsOffNote
            Spacer(minLength: 0)
        }
        .padding(.bottom, ClioLayout.contentBottom)
    }

    /// Once alarms are turned off, asking again shows nothing: Settings it is.
    /// Alarms are an iPhone feature (AlarmKit); the Mac and TV timer has none.
    @ViewBuilder
    private var alarmsOffNote: some View {
        #if os(iOS)
        if clock.alarmsOff {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "Alarms are off for ClioPod, so the timer won’t ring."))
                    .font(ClioType.secondary15())
                    .clioOnLight(.secondary)
                ClioFilledButton(title: String(localized: "open settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
            .padding(.horizontal, ClioLayout.leading)
            .padding(.top, 24)
        }
        #endif
    }

    private func finishedTimer(width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ClioClockNumerals(text: "00:00", maxWidth: width - ClioLayout.leading * 2, grow: dialGrow)
                .padding(.leading, ClioLayout.leading)
                .padding(.top, ClioLayout.titleGap)
            Text(String(localized: "Timer Done"))
                .font(ClioType.row22())
                .clioOnLight(.focus)
                .padding(.leading, ClioLayout.leading)
                .padding(.top, 16)
            if !clock.timerLabel.isEmpty {
                Text(clock.timerLabel)
                    .font(ClioType.row22(clock.timerLabel))
                    .clioOnLight(.secondary)
                    .padding(.leading, ClioLayout.leading)
                    .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(.bottom, ClioLayout.contentBottom)
    }

    /// Splits "02:14.37" into the large part and ".37".
    private static func split(_ formatted: String) -> (main: String, fraction: String) {
        guard let dot = formatted.lastIndex(of: ".") else { return (formatted, "") }
        return (String(formatted[..<dot]), "." + formatted[formatted.index(after: dot)...])
    }
}

/// The clock page minus a 32 pt strip at the leading edge.
nonisolated private struct ClioClockSwipeArea: Shape {
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX + 32, y: rect.minY,
                    width: max(0, rect.width - 32), height: rect.height))
    }
}
