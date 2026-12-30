import NanoOnWatchCore
import SwiftUI

// Looks and measures: the user guide's 1:1 pictures, p.33–37 (docs/NANO6-SCREENS.md).
// The running page, the totals and the summary have no picture there; they use the same
// parts and the firmware's own words.

/// Numbers as the Fitness screens write them.
enum FitnessText {
    static var isMetric: Bool { Locale.current.measurementSystem == .metric }
    static let mile = 1.609344
    static let grey = Color(hex: 0x9C8480)

    /// 00'00", and with hours 0:00'00" (0x0dad0ecd, 0x0dad0ecc).
    static func time(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s >= 3600 ? String(format: "%02d:%02d’%02d”", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d’%02d”", s / 60, s % 60)
    }

    static func distance(_ km: Double) -> String {
        String(format: isMetric ? "%.2f km" : "%.2f mi", isMetric ? km : km / mile)
    }

    /// 0x0dad0daa, 0x0dad0dab
    static func pace(_ secondsPerKm: TimeInterval?) -> String {
        guard let secondsPerKm else { return "-- --" }
        let s = Int((isMetric ? secondsPerKm : secondsPerKm * mile).rounded())
        return String(format: isMetric ? "%d’%02d” / km" : "%d’%02d” / mi", s / 60, s % 60)
    }

    static func pace(duration: TimeInterval, km: Double) -> String { pace(km > 0.05 ? duration / km : nil) }

    static func goal(_ goal: WorkoutGoal, _ zh: Bool) -> String {
        if let preset = WorkoutPreset.all.first(where: { $0.goal == goal }) { return preset.title(zh) }
        switch goal {
        case let .time(s):
            let h = Int(s) / 3600, m = Int(s) / 60 % 60
            if h == 0 { return zh ? "\(m) 分鐘" : "\(m) minutes" }
            return zh ? "\(h) 小時 \(m) 分鐘" : "\(h) hr \(m) min"
        case let .distance(km):
            let d = isMetric ? km : km / mile
            return String(format: isMetric ? (zh ? "%.1f 公里" : "%.1fK") : (zh ? "%.1f 英里" : "%.1f miles"), d)
        case let .calories(k): return zh ? "\(k) 卡路里" : "\(k) calories"
        }
    }

    /// The kinds under Run (figure p.35).
    static func kind(_ mode: WorkoutMode, _ zh: Bool) -> String {
        switch mode {
        case .walk: zh ? "步行" : "Walk"
        case .runBasic: zh ? "基本" : "Basic"
        case .runTime: zh ? "時間" : "Time"
        case .runDistance: zh ? "距離" : "Distance"
        case .runCalories: zh ? "卡路里" : "Calories"
        }
    }

    static func icon(_ mode: WorkoutMode) -> Int {
        switch mode {
        case .walk: 1176
        case .runBasic: 1180
        case .runTime: 1182
        case .runDistance: 1181
        case .runCalories: 1184
        }
    }

    static func date(_ date: Date, _ template: String, _ zh: Bool) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: zh ? "zh_TW" : "en_US")
        f.setLocalizedDateFormatFromTemplate(template)
        return f.string(from: date)
    }
}

/// White cards on red.
private struct FitnessRow: Identifiable {
    let id: String
    let title: String
    var subtitle: String? = nil
    var icon: Int? = nil
    /// Without an action it is only text.
    var action: (() -> Void)? = nil
}

private struct FitnessListPage<Footer: View>: View {
    let store: PlayerOSStore
    let title: String
    let cards: [[FitnessRow]]
    @ViewBuilder var footer: Footer

    var body: some View {
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: title, look: .black)
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(cards.indices, id: \.self) { c in
                        VStack(spacing: 0) {
                            ForEach(Array(cards[c].enumerated()), id: \.element.id) { i, row in
                                line(row).environment(\.nano6CardEnds, (i == 0, i == cards[c].count - 1))
                            }
                        }
                    }
                    footer
                }
                .padding(.vertical, 5)
            }
            .environment(\.nano6List, .fitness)
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background { FitnessRed() }
    }

    @ViewBuilder private func line(_ row: FitnessRow) -> some View {
        if let action = row.action {
            NanoListRow(title: row.title, subtitle: row.subtitle, sign: row.icon.map { .fitness($0) }, action: action)
        } else {
            Nano6RowBody(title: row.title, subtitle: row.subtitle, sign: row.icon.map { .fitness($0) }, textEnd: 230) { _ in EmptyView() }
                .accessibilityElement(children: .combine)
        }
    }
}

extension FitnessListPage where Footer == EmptyView {
    init(store: PlayerOSStore, title: String, cards: [[FitnessRow]]) {
        self.init(store: store, title: title, cards: cards) { EmptyView() }
    }
}

/// The red cloth behind the cards.
private struct FitnessRed: View {
    var body: some View {
        LinearGradient(colors: [Color(hex: 0x4F120A), Color(hex: 0x7A0D05), Color(hex: 0x8A0E06)], startPoint: .top, endPoint: .bottom)
            .overlay {
                Canvas { context, size in
                    for y in stride(from: 1.0, to: size.height, by: 5) {
                        for x in stride(from: (Int(y / 5) % 2 == 0) ? 1.0 : 3.5, to: size.width, by: 5) {
                            context.fill(Path(CGRect(x: x, y: y, width: 1, height: 1)), with: .color(.white.opacity(0.07)))
                        }
                    }
                }
            }
    }
}

public struct FitnessView: View {
    let store: PlayerOSStore
    @Environment(WorkoutCoordinator.self) private var workout

    public var body: some View {
        let zh = store.settings.language == .zhTW
        Group {
            if store.fitness.isWorkoutActive, store.fitness.mode == .walk {
                WalkPage(store: store)
            } else if store.fitness.isWorkoutActive {
                RunningPage(store: store)
            } else {
                FitnessListPage(store: store, title: zh ? "運動" : "Fitness", cards: [[
                    FitnessRow(id: "walk", title: zh ? "步行" : "Walk", icon: 1176) { store.push(.fitnessPage(.walk)) },
                    FitnessRow(id: "run", title: zh ? "跑步" : "Run", icon: 1175) { store.push(.fitnessPage(.run)) },
                    FitnessRow(id: "history", title: zh ? "歷程記錄" : "History", icon: 1178) { store.push(.fitnessPage(.history)) },
                ]])
            }
        }
        .onChange(of: store.fitness.lastFinishedWorkout) { _, done in
            if let done, done.mode.isRun { store.push(.fitnessPage(.workout(done.id))) }
        }
        #if DEBUG
        .onAppear { debugStart() }
        #endif
    }

    #if DEBUG
    private func debugStart() {
        // `-nano6DebugWorkoutActive YES` shows the running-workout page. Without
        // HealthKit (screenshot runs) its numbers stay at zero.
        if UserDefaults.standard.bool(forKey: "nano6DebugWorkoutActive"), !store.fitness.isWorkoutActive {
            workout.start(mode: .runDistance, goal: .distance(kilometres: 5), store: store)
            // `-nano6DebugWorkoutEndAfter <s>` ends and saves it after that many seconds.
            let endAfter = UserDefaults.standard.integer(forKey: "nano6DebugWorkoutEndAfter")
            if endAfter > 0 {
                Task {
                    try? await Task.sleep(for: .seconds(endAfter))
                    workout.end(store: store)
                }
            }
        }
        // `-nano6DebugWorkoutSummary YES` opens the newest saved workout's summary
        // (from HealthKit; use with `-nano6DebugHealthSamples YES`).
        if UserDefaults.standard.bool(forKey: "nano6DebugWorkoutSummary") {
            Task {
                for _ in 0..<50 where store.fitness.history.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                if let first = store.fitness.history.first { store.push(.fitnessPage(.workout(first.id))) }
            }
        }
    }
    #endif
}

/// Every page under the Fitness menu.
struct FitnessPageView: View {
    let store: PlayerOSStore
    let page: FitnessPage

    private var zh: Bool { store.settings.language == .zhTW }

    var body: some View {
        switch page {
        case .walk: WalkPage(store: store)
        case .run: run
        case .history: history
        case .bests: bests
        case .totals: totals
        case let .month(date): FitnessMonthPage(store: store, month: date)
        case let .workout(id): WorkoutSummaryPage(store: store, id: id)
        case let .custom(kind): CustomGoalPage(store: store, kind: kind)
        case .saved: saved
        case let .music(mode, goal): WorkoutMusicPage(store: store) { store.push(.fitnessPage(.ready(mode, goal, music: $0))) }
        case let .ready(mode, goal, music): ReadyPage(store: store, mode: mode, goal: goal, music: music)
        case .changeMusic:
            WorkoutMusicPage(store: store) {
                WorkoutMusicPage.play($0, store)
                _ = store.pop()
            }
        }
    }

    private var run: some View {
        func row(_ mode: WorkoutMode, _ route: PlayerRoute) -> FitnessRow {
            FitnessRow(id: mode.rawValue, title: FitnessText.kind(mode, zh), icon: FitnessText.icon(mode)) { store.push(route) }
        }
        var rows = [row(.runBasic, .fitnessPage(.music(.runBasic, nil))), row(.runTime, .fitnessGoals(.time)),
                    row(.runDistance, .fitnessGoals(.distance)), row(.runCalories, .fitnessGoals(.calories))]
        if !store.settings.customWorkouts.isEmpty {
            rows.append(FitnessRow(id: "mine", title: zh ? "我的體能訓練" : "My Workouts", icon: 1186) { store.push(.fitnessPage(.saved)) })
        }
        return FitnessListPage(store: store, title: zh ? "跑步" : "Run", cards: [rows])
    }

    private var saved: some View {
        FitnessListPage(store: store, title: zh ? "我的體能訓練" : "My Workouts", cards: [store.settings.customWorkouts.map { goal in
            let mode = goal.kind.mode
            return FitnessRow(id: goal.metadataValue, title: FitnessText.goal(goal, zh), icon: FitnessText.icon(mode)) {
                store.push(.fitnessPage(.music(mode, goal)))
            }
        }])
    }

    private var history: some View {
        let records = WorkoutRecords(store.fitness.history)
        let months = records.months().map { entry in
            FitnessRow(id: "\(entry.month.timeIntervalSince1970)", title: FitnessText.date(entry.month, "yMMMM", zh),
                       subtitle: zh ? "\(entry.workouts.count) 個項目" : entry.workouts.count == 1 ? "1 Item" : "\(entry.workouts.count) Items") {
                store.push(.fitnessPage(.month(entry.month)))
            }
        }
        return FitnessListPage(store: store, title: zh ? "歷程記錄" : "History", cards: [[
            FitnessRow(id: "bests", title: zh ? "個人最佳成績" : "Personal Bests") { store.push(.fitnessPage(.bests)) },
            FitnessRow(id: "totals", title: zh ? "體能訓練總和" : "Workout Totals") { store.push(.fitnessPage(.totals)) },
        ]] + (months.isEmpty ? [] : [months]))
    }

    private var bests: some View {
        let r = WorkoutRecords(store.fitness.history)
        var rows: [FitnessRow] = []
        func add(_ title: String, _ value: String?) { if let value { rows.append(FitnessRow(id: title, title: title, subtitle: value)) } }
        add(zh ? "最遠" : "Farthest", r.farthestRun.map { FitnessText.distance($0.distanceKm) })
        add(zh ? "最長" : "Longest", r.longestRun.map { FitnessText.time($0.duration) })
        add(zh ? "最多卡路里" : "Most Calories", r.mostCalories.map { "\($0.calories)" })
        add(zh ? "最快 1 公里" : "Fastest 1K", r.fastestKilometrePace.map { FitnessText.time($0) })
        add(zh ? "最快 1 英里" : "Fastest Mile", r.fastestMilePace.map { FitnessText.time($0) })
        if rows.isEmpty { rows = [FitnessRow(id: "none", title: "-- --")] }
        return FitnessListPage(store: store, title: zh ? "個人最佳成績" : "Personal Bests", cards: [rows])
    }

    private var totals: some View {
        let t = WorkoutRecords(store.fitness.history).totals
        return FitnessListPage(store: store, title: zh ? "體能訓練總和" : "Workout Totals", cards: [[
            FitnessRow(id: "count", title: zh ? "體能訓練" : "Workouts", subtitle: "\(t.count)"),
            FitnessRow(id: "far", title: zh ? "最遠" : "Farthest", subtitle: FitnessText.distance(t.longestRunKm)),
            FitnessRow(id: "km", title: zh ? "跑步距離" : "Run Distance", subtitle: FitnessText.distance(t.totalDistanceKm)),
            FitnessRow(id: "time", title: zh ? "時間" : "Time", subtitle: FitnessText.time(t.totalDuration)),
            FitnessRow(id: "kcal", title: zh ? "卡路里" : "Calories", subtitle: "\(t.totalCalories)"),
        ]])
    }
}

extension WorkoutGoal.Kind {
    var mode: WorkoutMode {
        switch self {
        case .time: .runTime
        case .distance: .runDistance
        case .calories: .runCalories
        }
    }
}

/// Run › Time / Distance / Calories: the firmware's preset goals (`TrainerTemplates`) and Custom.
public struct FitnessGoalsView: View {
    let store: PlayerOSStore
    let kind: WorkoutGoal.Kind

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let presets = WorkoutPreset.presets(for: kind, metric: FitnessText.isMetric).map { preset in
            FitnessRow(id: preset.id, title: preset.title(zh)) { store.push(.fitnessPage(.music(kind.mode, preset.goal))) }
        }
        FitnessListPage(store: store, title: FitnessText.kind(kind.mode, zh), cards: [presets + [
            FitnessRow(id: "custom", title: zh ? "自定" : "Custom") { store.push(.fitnessPage(.custom(kind))) },
        ]])
    }
}

/// A goal of one's own, set with the wheels.
private struct CustomGoalPage: View {
    let store: PlayerOSStore
    let kind: WorkoutGoal.Kind
    @State private var left = 0
    @State private var right = 0
    @Environment(\.nanoCanvas) private var canvas

    private var goal: WorkoutGoal? {
        switch kind {
        case .time:
            let s = left * 3600 + right * 60
            return s > 0 ? .time(seconds: TimeInterval(s)) : nil
        case .distance:
            let d = Double(left) + Double(right) / 10
            return d > 0 ? .distance(kilometres: FitnessText.isMetric ? d : d * FitnessText.mile) : nil
        case .calories:
            let k = left * 100 + right * 10
            return k > 0 ? .calories(kilocalories: k) : nil
        }
    }

    var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: FitnessText.kind(kind.mode, zh), look: .black)
            wheels(zh)
            Spacer(minLength: 0)
            Nano6Button(title: zh ? "完成" : "Done", look: .orange, width: 134) {
                guard let goal else { return }
                store.settings.customWorkouts.removeAll { $0 == goal }
                store.settings.customWorkouts.insert(goal, at: 0)
                store.settings.customWorkouts = Array(store.settings.customWorkouts.prefix(12))
                store.replaceTop(with: .fitnessPage(.music(kind.mode, goal)))
            }
            .disabled(goal == nil)
            Spacer(minLength: 0)
        }
        .nanoScreenFrame(alignment: .top)
        .background { FitnessRed() }
        .nanoDial { right = min(kind == .time ? 59 : 9, max(0, right + $0)) }
        .onAppear {
            switch kind {
            case .time: right = 30
            case .distance: left = 5
            case .calories: left = 3
            }
        }
    }

    private func wheels(_ zh: Bool) -> some View {
        let numbers: (Int) -> [String] = { (0..<$0).map(String.init) }
        return switch kind {
        case .time:
            Nano6WheelPair(left: Nano6Wheel(labels: numbers(10), unit: zh ? "小時" : "hours", numberEnd: 55, unitStart: 64, index: $left),
                           right: Nano6Wheel(labels: numbers(60), unit: zh ? "分鐘" : "mins", numberEnd: 55, unitStart: 64, index: $right))
        case .distance:
            Nano6WheelPair(left: Nano6Wheel(labels: numbers(100), unit: ".", numberEnd: 88, unitStart: 94, index: $left),
                           right: Nano6Wheel(labels: numbers(10), unit: FitnessText.isMetric ? (zh ? "公里" : "km") : (zh ? "英里" : "miles"),
                                             numberEnd: 34, unitStart: 46, index: $right))
        case .calories:
            Nano6WheelPair(left: Nano6Wheel(labels: numbers(31), unit: "", numberEnd: 117, unitStart: 118, index: $left),
                           right: Nano6Wheel(labels: (0..<10).map { "\($0)0" }, unit: zh ? "卡" : "cal", numberEnd: 45, unitStart: 60, index: $right))
        }
    }
}

/// What to listen to during a workout (0x0dad0e1d…0e25).
private struct WorkoutMusicPage: View {
    let store: PlayerOSStore
    let choose: (WorkoutMusic) -> Void

    var body: some View {
        let zh = store.settings.language == .zhTW
        var first = [FitnessRow(id: "none", title: zh ? "無" : "None") { choose(.none) }]
        if store.playback.currentTrack != nil {
            first.append(FitnessRow(id: "now", title: zh ? "播放中" : "Now Playing") { choose(.nowPlaying) })
        }
        if store.catalog.songs.contains(where: \.isPlayable) {
            first.append(FitnessRow(id: "shuffle", title: zh ? "隨機播放歌曲" : "Shuffle Songs") { choose(.shuffle) })
        }
        let lists = store.catalog.playlists.filter(\.isPlayable).map { list in
            FitnessRow(id: list.id, title: list.title, subtitle: zh ? "播放列表" : "Playlist") { choose(.playlist(list.id)) }
        }
        return FitnessListPage(store: store, title: zh ? "體能訓練音樂" : "Workout Music", cards: [first] + (lists.isEmpty ? [] : [lists]))
    }

    static func title(_ music: WorkoutMusic, _ store: PlayerOSStore) -> String {
        let zh = store.settings.language == .zhTW
        return switch music {
        case .none: zh ? "無體能訓練音樂" : "No Workout Music"
        case .nowPlaying: store.playback.currentTrack?.displayTitle(store.settings.language) ?? (zh ? "播放中" : "Now Playing")
        case .shuffle: zh ? "隨機播放歌曲" : "Shuffle Songs"
        case let .playlist(id): store.catalog.playlists.first { $0.id == id }?.title ?? ""
        }
    }

    static func play(_ music: WorkoutMusic, _ store: PlayerOSStore) {
        switch music {
        case .none: store.playback.isPlaying = false
        case .nowPlaying: if store.playback.currentTrack != nil { store.playback.isPlaying = true }
        case .shuffle: store.playback.play(store.catalog.songs.filter(\.isPlayable), shuffled: true)
        case let .playlist(id):
            let songs = store.catalog.tracks(in: .playlist(id)).filter(\.isPlayable)
            if !songs.isEmpty { store.playback.play(songs) }
        }
    }
}

/// The goal and the music, and "Start Workout".
private struct ReadyPage: View {
    let store: PlayerOSStore
    let mode: WorkoutMode
    let goal: WorkoutGoal?
    let music: WorkoutMusic
    @Environment(WorkoutCoordinator.self) private var workout
    @Environment(\.nanoCanvas) private var canvas

    var body: some View {
        let zh = store.settings.language == .zhTW
        let top = canvas.screenTop, drop = canvas.screenHeight - 240
        FitnessGlass(store: store, title: FitnessText.kind(mode, zh), bitmap: "n6_1210") {
            Text(goal.map { FitnessText.goal($0, zh) } ?? FitnessText.kind(mode, zh))
                .font(.nano(36)).minimumScaleFactor(0.5).lineLimit(1).frame(width: 220)
                .at(120, top + 62)
            Text(WorkoutMusicPage.title(music, store))
                .font(.nano(16.5)).foregroundStyle(FitnessText.grey).lineLimit(1).frame(width: 220)
                .at(120, top + 108 + drop / 2)
            Nano6Button(title: zh ? "開始體能訓練" : "Start Workout", look: .orange, width: 200) {
                store.navigationStack = [.fitness]
                workout.start(mode: mode, goal: goal, store: store)
                WorkoutMusicPage.play(music, store)
            }
            .at(120, top + 170 + drop / 2)
        }
        .nanoPrimaryAction()
    }
}

/// Black bar over the red glass (figure p.36).
private struct FitnessGlass<Content: View>: View {
    let store: PlayerOSStore
    let title: String
    var bitmap = "n6_1246"
    @ViewBuilder let content: Content
    @Environment(\.nanoCanvas) private var canvas

    var body: some View {
        ZStack(alignment: .top) {
            Color.black
            NanoImage(bitmap, contentMode: .fill)
                .frame(width: 240, height: canvas.screenHeight - Nano6Layout.titleBar).clipped()
                .padding(.top, canvas.screenTop + Nano6Layout.titleBar)
            NanoStatusBar(store: store, titleOverride: title, look: .black, centred: true)
            ZStack { content }.frame(width: 240, height: canvas.canvasHeight)
        }
        .foregroundStyle(.white)
        .nanoScreenFrame(alignment: .top)
    }
}

/// A small grey word over its number.
private struct FitnessFigure: View {
    let label: String
    let value: String
    var unit: String? = nil
    var trailing = false
    var inset: CGFloat = 0

    var body: some View {
        VStack(alignment: trailing ? .trailing : .leading, spacing: 0) {
            Text(label).font(.nano(13)).foregroundStyle(FitnessText.grey).frame(height: 17)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(value).font(.nanoBold(21))
                if let unit { Text(unit).font(.nanoBold(13.7)) }
            }
            .frame(height: 20)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .frame(width: 220 - inset * 2, alignment: trailing ? .trailing : .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Walk (figure p.36): today's steps; the second page adds them up.
private struct WalkPage: View {
    let store: PlayerOSStore
    @Environment(WorkoutCoordinator.self) private var workout
    @Environment(HealthService.self) private var health: HealthService?
    @Environment(\.nanoCanvas) private var canvas
    @State private var page = 0
    @State private var totals = [0, 0, 0, 0]

    var body: some View {
        let zh = store.settings.language == .zhTW
        let top = canvas.screenTop, drop = canvas.screenHeight - 240
        FitnessGlass(store: store, title: zh ? "步行" : "Walk") {
            if page == 0 { today(zh, top, drop) } else { sums(zh, top, drop) }
            Nano6Dots(count: 2, page: page).at(120, top + 231 + drop)
        }
        .contentShape(.rect)
        .nanoKeepsSwipe(page == 1)
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { v in
            guard abs(v.translation.width) > max(60, abs(v.translation.height)) else { return }
            if v.translation.width < 0 {
                withAnimation(.nano(PlayerTransitions.nowPlayingPage)) { page = 1 }
            } else if page == 1 {
                withAnimation(.nano(PlayerTransitions.nowPlayingPage)) { page = 0 }
            }
        })
        .nanoDial { page = min(1, max(0, page + $0.signum())) }
        .task(id: store.fitness.steps) { totals = await health?.stepTotals() ?? totals }
        #if DEBUG
        .onAppear { page = min(1, UserDefaults.standard.integer(forKey: "nano6DebugWalkPage")) }
        #endif
    }

    @ViewBuilder private func today(_ zh: Bool, _ top: Double, _ drop: Double) -> some View {
        let f = store.fitness
        let isOn = f.isWorkoutActive && f.mode == .walk
        let inset = canvas.cornerInset(y0: 192, y1: 224, drop: drop)
        let walked = f.history.filter { $0.mode == .walk && Calendar.current.isDateInToday($0.date) }.reduce(0) { $0 + $1.duration }
        Text(String(format: "%03d", f.steps))
            .font(.nano(51)).minimumScaleFactor(0.6).lineLimit(1).frame(width: 220)
            .accessibilityLabel(Text(zh ? "\(f.steps) 步" : "\(f.steps) steps"))
            .at(120, top + 60)
        Nano6Button(title: isOn ? (zh ? "停止" : "Stop") : (zh ? "開始" : "Start"), look: isOn ? .fitnessRed : .orange, width: 134) {
            if isOn { workout.end(store: store) } else { workout.start(mode: .walk, store: store) }
        }
        .nanoPrimaryAction()
        .disabled(f.isWorkoutActive && !isOn)
        .at(120, top + 112 + drop / 3)
        FitnessFigure(label: zh ? "卡路里" : "Calories", value: "\(f.todayCalories)").at(120, top + 161 + drop * 0.7)
        FitnessFigure(label: zh ? "持續時間" : "TIME", value: FitnessText.time(walked + (isOn ? f.workoutElapsed : 0)), trailing: true)
            .at(120, top + 161 + drop * 0.7)
        FitnessFigure(label: zh ? "每日目標" : "DAILY GOAL", value: "\(f.dailyStepGoal)", inset: inset).at(120, top + 207 + drop)
        FitnessFigure(label: zh ? "距離" : "DISTANCE", value: String(format: "%.2f", FitnessText.isMetric ? f.todayDistanceKm : f.todayDistanceKm / FitnessText.mile),
                      unit: FitnessText.isMetric ? "km" : "mi", trailing: true, inset: inset)
            .at(120, top + 207 + drop)
    }

    /// 0x0dad0ec2…0ec5
    private func sums(_ zh: Bool, _ top: Double, _ drop: Double) -> some View {
        let names = zh ? ["日", "週", "月", "總計"] : ["DAY", "WEEK", "MONTH", "TOTAL"]
        return VStack(spacing: 0) {
            ForEach(0..<4, id: \.self) { i in
                HStack {
                    Text(names[i]).font(.nano(16.5)).foregroundStyle(FitnessText.grey)
                    Spacer()
                    Text("\(totals[i])").font(.nanoBold(21))
                }
                .frame(width: 208, height: (188 + drop) / 4)
                .overlay(alignment: .bottom) { if i < 3 { Color.white.opacity(0.12).frame(height: 1) } }
                .accessibilityElement(children: .combine)
            }
        }
        .at(120, top + 124 + drop / 2)
    }
}

/// A run under way. Tap for the controls (p.35).
private struct RunningPage: View {
    let store: PlayerOSStore
    @Environment(WorkoutCoordinator.self) private var workout
    @Environment(\.nanoCanvas) private var canvas
    @State private var showsControls = false
    @State private var isAsking = false
    /// The figure shown large; the crown changes it (使用者要求的擴充，非韌體).
    @State private var figure: Int?

    private var zh: Bool { store.settings.language == .zhTW }

    private var figures: [(label: String, value: String)] {
        let f = store.fitness
        return [(zh ? "持續時間" : "DURATION", FitnessText.time(f.workoutElapsed)),
                (zh ? "距離" : "DISTANCE", FitnessText.distance(f.distanceKm)),
                (zh ? "卡路里" : "CALORIES", "\(f.calories)"),
                (zh ? "步速" : "PACE", FitnessText.pace(duration: f.workoutElapsed, km: f.distanceKm)),
                (zh ? "步數" : "STEPS", "\(f.workoutSteps)")]
    }

    /// The goal's own figure leads.
    private var main: Int {
        if let figure { return figure }
        switch store.fitness.mode {
        case .runDistance: return 1
        case .runCalories: return 2
        default: return 0
        }
    }

    var body: some View {
        let f = store.fitness
        let top = canvas.screenTop, drop = canvas.screenHeight - 240
        let all = figures
        let rest = Array(all.indices.filter { $0 != main && $0 != 4 }.prefix(3)) + [4]
        let inset = canvas.cornerInset(y0: 192, y1: 224, drop: drop)
        FitnessGlass(store: store, title: f.goal.map { FitnessText.goal($0, zh) } ?? FitnessText.kind(f.mode, zh), bitmap: workout.isPaused ? "n6_1211" : "n6_1210") {
            Text(all[main].value)
                .font(.nano(51)).minimumScaleFactor(0.5).lineLimit(1).frame(width: 220)
                .at(120, top + 60)
                .accessibilityLabel(Text(all[main].label))
                .accessibilityValue(Text(all[main].value))
            if let progress = f.goalProgress {
                GeometryReader { geo in
                    Color.white.opacity(0.18)
                    Color(hex: f.goalReached ? 0x7CC23C : 0xFF6A1A).frame(width: geo.size.width * progress)
                }
                .frame(width: 216, height: 7)
                .clipShape(.capsule)
                .accessibilityElement()
                .accessibilityLabel(Text(zh ? "目標" : "Goal"))
                .accessibilityValue(Text("\(Int(progress * 100))%"))
                .at(120, top + 104)
            }
            FitnessFigure(label: all[rest[0]].label, value: all[rest[0]].value).at(120, top + 146 + drop / 2)
            FitnessFigure(label: all[rest[1]].label, value: all[rest[1]].value, trailing: true).at(120, top + 146 + drop / 2)
            FitnessFigure(label: all[rest[2]].label, value: all[rest[2]].value, inset: inset).at(120, top + 200 + drop)
            FitnessFigure(label: all[rest[3]].label, value: all[rest[3]].value, trailing: true, inset: inset).at(120, top + 200 + drop)
            if showsControls || workout.isPaused { controls(top, drop) }
        }
        .contentShape(.rect)
        .onTapGesture { withAnimation(.nano(PlayerTransitions.nowPlayingControlsShow)) { showsControls.toggle() } }
        .nanoDial { figure = min(3, max(0, main + $0.signum())) }
        // 使用者要求的擴充（非韌體）: Double Tap pauses and goes on.
        .nanoPress(!showsControls && !workout.isPaused) { workout.togglePause() }
        .overlay {
            if isAsking {
                // 0x0dad0e11
                Nano6Alert(title: zh ? "要結束目前的體能訓練嗎？" : "Would you like to end your current workout?") {
                    Nano6Button(title: zh ? "取消" : "Cancel", look: .alert, width: 97) { isAsking = false }
                    Nano6Button(title: zh ? "停止" : "Stop", look: .alert, width: 97, allowsPress: false) {
                        isAsking = false
                        workout.end(store: store)
                    }
                }
                .nanoSheetLayer()
            }
        }
        #if DEBUG
        .onAppear { showsControls = UserDefaults.standard.bool(forKey: "nano6DebugControls") }
        #endif
    }

    @ViewBuilder private func controls(_ top: Double, _ drop: Double) -> some View {
        Color.black.opacity(0.72).padding(.top, top + Nano6Layout.titleBar)
        VStack(spacing: 6) {
            Text(workout.isPaused ? (zh ? "體能訓練已暫停" : "Workout Paused") : figures[main].value)
                .font(.nanoBold(16.5)).lineLimit(1).frame(height: 20)
            Nano6Button(title: workout.isPaused ? (zh ? "繼續" : "Resume") : (zh ? "暫停" : "Pause"), look: .orange, width: 216) {
                workout.togglePause()
                showsControls = false
            }
            .nanoPrimaryAction()
            HStack(spacing: 8) {
                Nano6Button(title: "PowerSong", look: .grey, width: 104) {
                    // The song chosen in Settings > Fitness, if it is on the watch.
                    if let id = store.settings.powerSongID, let song = store.catalog.track(id: id), song.isPlayable {
                        store.playback.play([song])
                    }
                    showsControls = false
                }
                .disabled(store.settings.powerSongID == nil)
                Nano6Button(title: zh ? "更改音樂" : "Music", look: .grey, width: 104) { store.push(.fitnessPage(.changeMusic)) }
            }
            Nano6Button(title: zh ? "結束體能訓練" : "End Workout", look: .fitnessRed, width: 216, allowsPress: false) { isAsking = true }
        }
        .at(120, top + 27 + (213 + drop) / 2 - 4)
    }
}

/// `0x0dad0e4c`, read back from the saved `HKWorkout`.
private struct WorkoutSummaryPage: View {
    let store: PlayerOSStore
    let id: String

    var body: some View {
        let zh = store.settings.language == .zhTW
        let record = store.fitness.history.first { $0.id == id } ?? store.fitness.lastFinishedWorkout
        FitnessListPage(store: store, title: zh ? "體能訓練摘要" : "Workout Summary", cards: record.map { cards($0, zh) } ?? [])
    }

    private func cards(_ r: WorkoutRecord, _ zh: Bool) -> [[FitnessRow]] {
        var head = [FitnessRow(id: "kind", title: r.goal.map { FitnessText.goal($0, zh) } ?? FitnessText.kind(r.mode, zh),
                               subtitle: FitnessText.date(r.date, "yMMMd", zh), icon: FitnessText.icon(r.mode))]
        if r.goalReached == true { head.append(FitnessRow(id: "goal", title: zh ? "已達成目標" : "Goal Reached", icon: 1186)) }
        return [head, [
            FitnessRow(id: "time", title: zh ? "持續時間" : "Duration", subtitle: FitnessText.time(r.duration)),
            FitnessRow(id: "km", title: zh ? "距離" : "Distance", subtitle: FitnessText.distance(r.distanceKm)),
            FitnessRow(id: "pace", title: zh ? "步速" : "Pace", subtitle: FitnessText.pace(duration: r.duration, km: r.distanceKm)),
            FitnessRow(id: "kcal", title: zh ? "卡路里" : "Calories", subtitle: "\(r.calories)"),
            FitnessRow(id: "steps", title: zh ? "步數" : "Steps", subtitle: "\(r.steps)"),
            FitnessRow(id: "start", title: zh ? "開始時間" : "Start Time", subtitle: FitnessText.date(r.date, "jmm", zh)),
            FitnessRow(id: "end", title: zh ? "結束時間" : "End Time", subtitle: FitnessText.date(r.date.addingTimeInterval(r.duration), "jmm", zh)),
        ], [
            // The nano's Calibrate button sits under the summary (p.36).
            FitnessRow(id: "calibrate", title: zh ? "校正" : "Calibrate") { store.push(.fitnessCalibration) },
        ]]
    }
}

/// A month of the history, by kind, with Clear at its end (p.37).
private struct FitnessMonthPage: View {
    let store: PlayerOSStore
    let month: Date
    @Environment(HealthService.self) private var health: HealthService?
    @State private var isAsking = false

    var body: some View {
        let zh = store.settings.language == .zhTW
        let workouts = WorkoutRecords(store.fitness.history).months().first { $0.month == month }?.workouts ?? []
        let cards = WorkoutMode.allCases.compactMap { mode -> [FitnessRow]? in
            let rows = workouts.filter { $0.mode == mode }.map { r in
                FitnessRow(id: r.id, title: FitnessText.date(r.date, "MMMd", zh),
                           subtitle: r.mode == .runTime || r.distanceKm <= 0 ? FitnessText.time(r.duration) : FitnessText.distance(r.distanceKm),
                           icon: FitnessText.icon(mode)) { store.push(.fitnessPage(.workout(r.id))) }
            }
            return rows.isEmpty ? nil : rows
        }
        FitnessListPage(store: store, title: FitnessText.date(month, "yMMMM", zh), cards: cards) {
            if !workouts.isEmpty {
                Nano6Button(title: zh ? "清除" : "Clear", look: .fitnessRed, width: 230, allowsPress: false) { isAsking = true }
            }
        }
        .overlay {
            if isAsking {
                Nano6Alert(title: zh ? "您要刪除此月份的所有體能訓練嗎？" : "Would you like to delete all your workouts for this month?") {
                    Nano6Button(title: zh ? "取消" : "Cancel", look: .alert, width: 97) { isAsking = false }
                    Nano6Button(title: zh ? "全部刪除" : "Delete All", look: .alert, width: 97, allowsPress: false) {
                        isAsking = false
                        Task {
                            await health?.deleteWorkouts(inMonthOf: month)
                            if store.currentRoute == .fitnessPage(.month(month)) { _ = store.pop() }
                        }
                    }
                }
                .nanoSheetLayer()
            }
        }
    }
}

/// `TPedometer_CalibrateTest_Cntlr`: the calibration summary. Apple Watch calibrates
/// stride itself with GPS during outdoor walks and runs, so the nano's 0.4 km
/// calibration run has nothing to set. The screen explains that and shows the step
/// and stride lengths the watch has measured (HealthKit), when there are any.
public struct FitnessCalibrationView: View {
    let store: PlayerOSStore
    @Environment(HealthService.self) private var health: HealthService?

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let length: (Double?) -> String = { $0.map { String(format: "%.2f m", $0) } ?? (zh ? "尚無資料" : "No Data") }
        FitnessListPage(store: store, title: zh ? "校正摘要" : "Calibration Summary", cards: [[
            FitnessRow(id: "walk", title: zh ? "步行步幅" : "Walking Step", subtitle: length(health?.walkingStepLength), icon: 1176),
            FitnessRow(id: "run", title: zh ? "跑步步幅" : "Running Stride", subtitle: length(health?.runningStrideLength), icon: 1175),
        ]]) {
            Text(zh ? "Apple Watch 會在您戶外步行或跑步時用 GPS 自動校正，不必另外校正。"
                    : "Apple Watch calibrates itself with GPS during outdoor walks and runs. There's nothing else to calibrate.")
                .font(.nano(15)).foregroundStyle(.white.opacity(0.85)).multilineTextAlignment(.center).frame(width: 216)
        }
    }
}
