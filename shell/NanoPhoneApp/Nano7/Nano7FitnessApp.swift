import NanoOnWatchCore
import SwiftUI
import UIKit

// The nano 7 Fitness app (user guide 2015, chapter 7; docs/NANO7-PHONE-SKIN.md
// "日用 4：健身"). Firmware strings (SilverDB 0x0dad0e91–0fe5) and bitmaps
// (n7_1381–1461) throughout. The main screen and the first Walk page are laid out on
// the guide's screenshots (p.32–33); the other screens have no capture of the
// original and are composed from the same bitmaps (marked "inferred" in the doc).
// State in `Nano7FitnessModel`, rules in Core `Nano7FitnessKit.swift`.

enum Nano7FitnessRoute: Hashable {
    case walk, walkTotals
    case run, goals(Nano7RunKind), custom(Nano7RunKind), myWorkouts
    case music(Nano7RunGoal), playlists(Nano7RunGoal), confirm(Nano7RunGoal, Nano7WorkoutMusic)
    case workout, changeMusic, summary, calibrate
    case history, month(Date), detail(String), bests, totals
    case settings, personal, weight, height, units, distances, walkSettings, dailyGoal
    case runSettings, powerSong, spoken, sportKit, resetCalibration
}

extension Nano7WorkoutMusic: Hashable {
    public func hash(into h: inout Hasher) {
        switch self {
        case .nowPlaying: h.combine(0)
        case let .playlist(id, _): h.combine(id)
        case .shuffleSongs: h.combine(2)
        case .none: h.combine(3)
        }
    }
}

private func S(_ key: UInt32, _ fallback: String) -> String { Nano7Assets.shared.string(key, fallback) }

struct Nano7FitnessApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let fitness: Nano7FitnessModel
    let accounts: MusicAccountModel
    let canvasHeight: Double

    var body: some View {
        Nano7Stack(router: router, stack: router.fitnessStack, canvasHeight: canvasHeight) {
            Nano7FitnessMain(router: router, playback: playback, fitness: fitness)
        } screen: { route in
            screen(route)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.black)
        .task { await fitness.opened() }
        .overlay {
            if fitness.goalPrompt {
                Nano7MessageBox(message: goalPromptMessage, button: S(0x0dad_0c35, "OK")) {
                    fitness.dismissGoalPrompt()
                }
            }
        }
    }

    /// The Daily Step Goal prompt (inferred wording: the firmware has no visual
    /// congratulation string; its Daily Step Goal and " steps" strings are used).
    private var goalPromptMessage: String {
        S(0x0dad_0fcf, "Daily Step Goal") + "\n"
            + "\(fitness.settings.dailyGoal.shown.formatted())" + S(0x0dad_0fcb, " steps")
    }

    @ViewBuilder
    private func screen(_ route: Nano7FitnessRoute) -> some View {
        let ctx = Nano7FitCtx(router: router, playback: playback, fitness: fitness, accounts: accounts)
        switch route {
        case .walk: Nano7WalkPage(ctx: ctx, page: 0)
        case .walkTotals: Nano7WalkPage(ctx: ctx, page: 1)
        case .run: Nano7RunMenu(ctx: ctx)
        case let .goals(kind): Nano7GoalList(ctx: ctx, kind: kind)
        case let .custom(kind): Nano7CustomGoal(ctx: ctx, kind: kind)
        case .myWorkouts: Nano7MyWorkouts(ctx: ctx)
        case let .music(goal): Nano7WorkoutMusicList(ctx: ctx, goal: goal)
        case let .playlists(goal): Nano7PlaylistPicker(ctx: ctx, goal: goal)
        case let .confirm(goal, music): Nano7StartWorkout(ctx: ctx, goal: goal, music: music)
        case .workout: Nano7WorkoutScreen(ctx: ctx)
        case .changeMusic: Nano7WorkoutMusicList(ctx: ctx, goal: nil)
        case .summary: Nano7SummaryScreen(ctx: ctx, record: fitness.lastRecord, isLast: true)
        case .calibrate: Nano7CalibrateScreen(ctx: ctx)
        case .history: Nano7HistoryScreen(ctx: ctx)
        case let .month(m): Nano7MonthScreen(ctx: ctx, month: m)
        case let .detail(id): Nano7SummaryScreen(ctx: ctx, record: fitness.workouts.first { $0.id == id }, isLast: false)
        case .bests: Nano7BestsScreen(ctx: ctx)
        case .totals: Nano7TotalsScreen(ctx: ctx)
        case .settings, .personal, .units, .distances, .walkSettings, .runSettings, .spoken, .sportKit,
             .resetCalibration, .powerSong:
            Nano7FitnessSettingsScreen(ctx: ctx, route: route)
        case .weight, .height, .dailyGoal: Nano7FitnessDial(ctx: ctx, route: route)
        }
    }
}

struct Nano7FitCtx {
    let router: Nano7Router
    let playback: PlayerPlayback
    let fitness: Nano7FitnessModel
    let accounts: MusicAccountModel
    func push(_ r: Nano7FitnessRoute) { router.push(r) }
    var unit: Nano7DistanceUnit { fitness.settings.distance }
    var unitWord: String { unit == .miles ? S(0x0dad_0ecc, "mi") : S(0x0dad_0ecd, "km") }
}

// MARK: - Chrome

/// The black bar of the Fitness screens (guide p.32): title at the left, the white
/// battery at the right.
struct Nano7FitnessTitleBar: View {
    let title: String
    let playback: PlayerPlayback

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.frame(width: 240, height: 27)
            Text(title)
                .nano7Text(bold: true, size: 17, color: .white)
                .lineLimit(1)
                .frame(width: Nano7WalkStatus.shared.isCounting ? 140 : 170, alignment: .leading)
                .offset(x: 8, y: 7 + Nano7TextMetrics.capTopToBoxTop(size: 17))
            if Nano7WalkStatus.shared.isCounting {
                Nano7WalkStatusIcon(color: .white).offset(x: 156, y: 6)
            }
            Nano7PlayStateIcon(playback: playback).offset(x: 184, y: -1)
            Nano7WhiteBattery().offset(x: 209, y: 7)
        }
        .frame(width: 240, height: 27, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isHeader)
    }
}

/// A Fitness list: the red background `n7_1381`, white groups (inferred: the guide
/// shows the Run list this way, p.34).
struct Nano7FitnessList<Content: View>: View {
    let title: String
    let playback: PlayerPlayback
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 1381, width: 240, height: 405).offset(y: 27)
            ScrollView {
                VStack(spacing: Nano7GroupedList.groupGap) { content() }
                    .padding(.top, 10)
                    .padding(.bottom, 12)
                    .frame(width: 240)
            }
            .scrollIndicators(.automatic)
            .frame(width: 240, height: 405)
            .offset(y: 27)
            Nano7FitnessTitleBar(title: title, playback: playback)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }
}

struct Nano7FitRow {
    enum Accessory { case chevron, check, none }
    var icon: Int?
    var title: String
    var value: String?
    var accessory: Accessory = .chevron
    var enabled = true
    var action: (() -> Void)?
}

struct Nano7FitGroup: View {
    let router: Nano7Router
    let rows: [Nano7FitRow]
    var header: String?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Nano7GroupedList.cornerRadius, style: .circular)
        VStack(alignment: .leading, spacing: 4) {
            if let header {
                Text(header)
                    .nano7Text(bold: true, size: 17, color: .white, shadow: Color(white: 0, opacity: 0.5))
                    .padding(.leading, 17)
            }
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                    if i > 0 { Color(white: PlayerListMetrics.separatorGray).frame(height: 1) }
                    Nano7FitRowView(router: router, row: row)
                }
            }
            .frame(width: Nano7GroupedList.groupWidth - 2)
            .background(Color.white, in: shape)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color(white: Nano7GroupedList.borderGray), lineWidth: 1).padding(-1))
            .frame(width: 240)
        }
        .frame(width: 240, alignment: .leading)
    }
}

private struct Nano7FitRowView: View {
    let router: Nano7Router
    let row: Nano7FitRow

    private var spokenLabel: String {
        if let value = row.value, !value.isEmpty { return "\(row.title), \(value)" }
        return row.title
    }

    private var traits: AccessibilityTraits { row.accessory == .check ? .isSelected : [] }

    var body: some View {
        if let action = row.action, row.enabled {
            Button { router.tapRow(action) } label: { EmptyView() }
                .buttonStyle(Style(row: row))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(spokenLabel))
                .accessibilityAddTraits(traits)
        } else {
            Label(row: row, selected: false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(spokenLabel))
                .accessibilityAddTraits(traits)
        }
    }

    private struct Style: ButtonStyle {
        let row: Nano7FitRow
        @Environment(\.nano7SwipeActive) private var swiping
        func makeBody(configuration: Configuration) -> some View {
            Label(row: row, selected: Nano7TapGate.showsSelection(isPressed: configuration.isPressed, swiping: swiping))
                .contentShape(.rect)
        }
    }

    private struct Label: View {
        let row: Nano7FitRow
        let selected: Bool
        var body: some View {
            let ink: Color = selected ? .white : .black
            ZStack(alignment: .leading) {
                if selected { Nano7SelectionFill() } else { Color.white }
                HStack(spacing: 8) {
                    if let icon = row.icon { N7Image(index: icon) }
                    Text(row.title)
                        .nano7Text(bold: true, size: 19, color: ink)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Spacer(minLength: 4)
                    if let value = row.value {
                        Text(value)
                            .nano7Text(bold: false, size: 17, color: selected ? .white : Color(red: 0.22, green: 0.33, blue: 0.53))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    switch row.accessory {
                    case .chevron: N7Image(index: selected ? 4 : 3)
                    case .check: N7Image(index: selected ? 110 : 109)
                    case .none: EmptyView()
                    }
                }
                .padding(.leading, row.icon == nil ? 11 : 7)
                .padding(.trailing, 9)
            }
            .frame(height: Nano7GroupedList.rowHeight - 1)
            .opacity(row.enabled ? 1 : 0.4)
        }
    }
}

/// A capsule button of the Fitness app (`n7_1410`/`1411` red, `1412`/`1413` orange;
/// 3-slice, 10-pixel ends).
struct Nano7FitnessButton: View {
    enum Tint { case red, orange }
    let title: String
    let tint: Tint
    let width: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(Style(title: title, tint: tint, width: width))
            .accessibilityLabel(Text(title))
    }

    private struct Style: ButtonStyle {
        let title: String
        let tint: Tint
        let width: CGFloat
        func makeBody(configuration: Configuration) -> some View {
            let i = (tint == .red ? 1410 : 1412) + (configuration.isPressed ? 1 : 0)
            ZStack {
                if let ui = Nano7Assets.shared.image(i) {
                    Image(uiImage: ui)
                        .resizable(capInsets: EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10), resizingMode: .stretch)
                }
                Text(title)
                    .nano7Text(bold: true, size: 19, color: .white, shadow: Color(white: 0, opacity: 0.45))
                    .lineLimit(1)
            }
            .frame(width: width, height: 46)
            .contentShape(.rect)
        }
    }
}

// MARK: - Main screen (guide p.32 screenshot)

struct Nano7FitnessMain: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let fitness: Nano7FitnessModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 1381, width: 240, height: 405).offset(y: 27)
            Text(S(0x0dad_0e98, "Use iPod nano to track your workouts"))
                .nano7Text(bold: false, size: 17, color: .white, shadow: Color(white: 0, opacity: 0.5))
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .frame(width: 200)
                .frame(width: 240)
                .offset(y: 72)
            tile(1385, title: S(0x0dad_0e91, "Walk"), x: -1) { router.push(Nano7FitnessRoute.walk) }
            tile(1383, title: S(0x0dad_0e92, "Run"), x: 113) {
                router.push(fitness.isWorkingOut ? Nano7FitnessRoute.workout : .run)
            }
            Button { router.push(Nano7FitnessRoute.history) } label: { N7Image(index: 1388).padding(8) }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(S(0x0dad_0e93, "History")))
                .offset(x: 0, y: 388)
            Button { router.push(Nano7FitnessRoute.settings) } label: { N7Image(index: 1389).padding(8) }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(S(0x0dad_0eed, "Settings")))
                .offset(x: 197, y: 388)
            Nano7FitnessTitleBar(title: S(0x0dad_0b45, "Fitness"), playback: playback)
            if fitness.access == .unavailable {
                Nano7MessageBox(message: S(0x0dad_0eea, "No Activity"), button: S(0x0dad_0c35, "OK")) { router.goHome() }
            }
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }

    /// 128-pixel tile (`n7_1383` runner / `1385` shoe; pressed `+1`) with its name below.
    private func tile(_ image: Int, title: String, x: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(TileStyle(image: image, title: title))
            .accessibilityLabel(Text(title))
            .offset(x: x, y: 154)
    }

    private struct TileStyle: ButtonStyle {
        let image: Int
        let title: String
        func makeBody(configuration: Configuration) -> some View {
            ZStack(alignment: .topLeading) {
                N7Image(index: image + (configuration.isPressed ? 1 : 0))
                Text(title)
                    .nano7Text(bold: true, size: 19, color: .white, shadow: Color(white: 0, opacity: 0.6))
                    .frame(width: 128)
                    .offset(y: 120 + Nano7TextMetrics.capTopToBoxTop(size: 19))
            }
            .frame(width: 128, height: 150, alignment: .topLeading)
            .contentShape(.rect)
        }
    }
}

// MARK: - Walk (guide p.33 screenshot)

struct Nano7WalkPage: View {
    let ctx: Nano7FitCtx
    let page: Int

    var body: some View {
        let f = ctx.fitness
        ZStack(alignment: .topLeading) {
            N7Image(index: 1461, width: 240, height: 405).offset(y: 27)
            if page == 0 { first(f) } else { totals(f) }
            HStack(spacing: 7) { ForEach(0..<2, id: \.self) { N7Image(index: $0 == page ? 193 : 192) } }
                .offset(x: 109, y: 418)
            Color.black.frame(width: 240, height: 27)
                Nano7DarkStatusBar(playback: ctx.playback)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
        .contentShape(.rect)
        .simultaneousGesture(
            DragGesture(minimumDistance: 12).onEnded { v in
                // Guide: "Swipe left to see your steps for the day, week, month and total."
                guard page == 0, v.translation.width < -40, abs(v.translation.width) > abs(v.translation.height) else { return }
                ctx.push(.walkTotals)
            }
        )
    }

    private func first(_ f: Nano7FitnessModel) -> some View {
        ZStack(alignment: .topLeading) {
            label(S(0x0dad_0fca, "Steps"), size: 17).offset(x: 10, y: 40)
            Text(Nano7FitnessFormat.bigSteps(f.today.steps))
                .nano7Text(bold: false, size: 74, color: .white)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .frame(width: 230)
                .frame(width: 240)
                .offset(y: 92 + Nano7TextMetrics.capTopToBoxTop(size: 74))
            Nano7FitnessButton(title: f.settings.walk.isOn ? S(0x0dad_0fbd, "Stop") : S(0x0dad_0fbc, "Start"),
                               tint: f.settings.walk.isOn ? .orange : .red, width: 162) { f.toggleWalk() }
                .offset(x: 39, y: 191)
            TimelineView(.periodic(from: .now, by: 1)) { ctx2 in
                let dur = f.settings.walk.duration(at: ctx2.date, calendar: .current)
                ZStack(alignment: .topLeading) {
                    stat(S(0x0dad_0fc2, "CALORIES"), "\(Int(f.today.kcal.rounded()))", right: false).offset(y: 310)
                    stat(S(0x0dad_0fc1, "DURATION"), Nano7FitnessFormat.duration(dur, short: S(0x0dad_0fce, "%02d’%02d”"),
                                                                                  long: S(0x0dad_0fcd, "%02d:%02d’%02d”")),
                         right: true).offset(y: 310)
                }
            }
            stat(S(0x0dad_0fc7, "DAILY GOAL"), "\(f.settings.dailyGoal.shown)", right: false).offset(y: 370)
            stat(S(0x0dad_0fc8, "DISTANCE"), Nano7FitnessFormat.distance(km: f.today.km, unit: ctx.unit),
                 unit: ctx.unitWord, right: true).offset(y: 370)
        }
    }

    private func totals(_ f: Nano7FitnessModel) -> some View {
        let p = f.periods
        let rows: [(UInt32, String, Int)] = [(0x0dad_0fc3, "DAY", p.day), (0x0dad_0fc5, "WEEK", p.week),
                                            (0x0dad_0fc4, "MONTH", p.month), (0x0dad_0fc6, "TOTAL", p.total)]
        return ZStack(alignment: .topLeading) {
            label(S(0x0dad_0fca, "Steps"), size: 17).offset(x: 10, y: 40)
            ForEach(Array(rows.enumerated()), id: \.offset) { i, r in
                stat(S(r.0, r.1), r.2.formatted(.number.grouping(.automatic)), right: false)
                    .offset(y: 80 + CGFloat(i) * 80)
            }
        }
    }

    private func label(_ s: String, size: CGFloat) -> some View {
        Text(s).nano7Text(bold: false, size: size, color: Color(white: 0.85), shadow: Color(white: 0, opacity: 0.5))
    }

    /// A small caps label over a value (guide screenshot: label 15, value 26).
    private func stat(_ title: String, _ value: String, unit: String? = nil, right: Bool) -> some View {
        VStack(alignment: right ? .trailing : .leading, spacing: 0) {
            Text(title).nano7Text(bold: false, size: 15, color: Color(white: 0.8), shadow: Color(white: 0, opacity: 0.5))
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).nano7Text(bold: false, size: 26, color: .white, shadow: Color(white: 0, opacity: 0.5))
                if let unit { Text(unit).nano7Text(bold: false, size: 17, color: .white) }
            }
        }
        .frame(width: 220, alignment: right ? .trailing : .leading)
        .offset(x: 10)
    }
}

// MARK: - Run

struct Nano7RunMenu: View {
    let ctx: Nano7FitCtx

    var body: some View {
        Nano7FitnessList(title: S(0x0dad_0e92, "Run"), playback: ctx.playback) {
            Nano7FitGroup(router: ctx.router, rows: [
                .init(icon: 1391, title: S(0x0dad_0e9d, "Basic")) {
                    ctx.push(.music(.custom(.basic, value: 0, unit: nil)))
                },
                .init(icon: 1393, title: S(0x0dad_0e9e, "Time")) { ctx.push(.goals(.time)) },
                .init(icon: 1392, title: S(0x0dad_0e9f, "Distance")) { ctx.push(.goals(.distance)) },
                .init(icon: 1395, title: S(0x0dad_0ea0, "Calorie")) { ctx.push(.goals(.calories)) },
            ])
            Nano7FitGroup(router: ctx.router, rows: [
                .init(icon: 1394, title: S(0x0dad_0e95, "My Workouts")) { ctx.push(.myWorkouts) },
            ])
        }
    }
}

struct Nano7GoalList: View {
    let ctx: Nano7FitCtx
    let kind: Nano7RunKind

    var body: some View {
        let presets = Nano7TrainerTemplate.presets(ctx.fitness.templates, kind: kind, unit: ctx.unit)
        let lang = Nano7Assets.shared.language
        Nano7FitnessList(title: title, playback: ctx.playback) {
            Nano7FitGroup(router: ctx.router, rows: presets.map { t in
                .init(title: t.shortTitle[lang] ?? t.title[lang] ?? t.id) { ctx.push(.music(Nano7RunGoal(template: t))) }
            })
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0ea2, "Custom")) { ctx.push(.custom(kind)) },
            ])
        }
    }

    private var title: String {
        switch kind {
        case .basic: S(0x0dad_0e9d, "Basic")
        case .time: S(0x0dad_0e9e, "Time")
        case .distance: S(0x0dad_0e9f, "Distance")
        case .calories: S(0x0dad_0ea0, "Calorie")
        }
    }
}

/// Custom goal: the firmware's dial frame (`n7_1016`, `1031`, `1033`) with one or two
/// wheels, then Done (guide: "use the controls to set …, then tap Done").
struct Nano7CustomGoal: View {
    let ctx: Nano7FitCtx
    let kind: Nano7RunKind
    @State private var a: Int? = 0
    @State private var b: Int? = 30

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 1381, width: 240, height: 405).offset(y: 27)
            Nano7DialFrame(columns: columns).offset(y: 60)
            Nano7FitnessButton(title: S(0x0dad_0ae6, "Done"), tint: .red, width: 200) {
                ctx.push(.music(.custom(kind, value: value, unit: ctx.unit)))
            }
            .offset(x: 20, y: 320)
            Nano7FitnessTitleBar(title: S(0x0dad_0ea2, "Custom"), playback: ctx.playback)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
        .onAppear {
            switch kind {
            case .time: a = 0; b = 30
            case .distance: a = 5; b = 0
            default: a = 30; b = 0
            }
        }
    }

    private var columns: [Nano7DialColumn] {
        switch kind {
        case .time:
            [.init(values: Array(0...9), selection: $a, unit: S(0x0dad_0c36, "hours")),
             .init(values: Array(0...59), selection: $b, unit: S(0x0dad_0c38, "mins"))]
        case .distance:
            [.init(values: Array(0...99), selection: $a, unit: "."),
             .init(values: Array(0...9), selection: $b, unit: ctx.unitWord)]
        default:
            [.init(values: Array(1...200), selection: $a, unit: S(0x0dad_0f2f, "cal"), label: { "\($0 * 10)" })]
        }
    }

    private var value: Double {
        switch kind {
        case .time: Double((a ?? 0) * 3600 + (b ?? 0) * 60)
        case .distance: Double(a ?? 0) + Double(b ?? 0) / 10
        default: Double((a ?? 1) * 10)
        }
    }
}

struct Nano7DialColumn {
    let values: [Int]
    let selection: Binding<Int?>
    let unit: String
    var label: (Int) -> String = { "\($0)" }
}

/// The firmware dial (Clock timer's frame, inferred for Fitness): wheels side by side.
struct Nano7DialFrame: View {
    let columns: [Nano7DialColumn]
    private let row: CGFloat = 40

    var body: some View {
        let w = 208 / CGFloat(columns.count)
        ZStack(alignment: .topLeading) {
            N7Image(index: 1016, width: 240, height: 225)
            N7Image(index: 1031, width: 208, height: 209).offset(x: 16, y: 8)
            ForEach(Array(columns.enumerated()), id: \.offset) { i, c in
                wheel(c, width: w).offset(x: 16 + CGFloat(i) * w, y: 8)
                if i > 0 { N7Image(index: 1030).offset(x: 16 + CGFloat(i) * w - 8, y: 8) }
            }
            N7Image(index: 1033, width: 240, height: 225).allowsHitTesting(false)
        }
        .frame(width: 240, height: 225, alignment: .topLeading)
    }

    private func wheel(_ c: Nano7DialColumn, width: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(c.values, id: \.self) { v in
                        Text(c.label(v))
                            .nano7Text(bold: true, size: 24, color: .white, shadow: Color(white: 0, opacity: 0.5))
                            .frame(width: width * 0.55, height: row, alignment: .trailing)
                            .frame(width: width, alignment: .leading)
                            .id(v)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: c.selection, anchor: .center)
            .contentMargins(.vertical, (209 - row) / 2, for: .scrollContent)
            .scrollIndicators(.hidden)
            .frame(width: width, height: 209)
            Text(c.unit)
                .nano7Text(bold: true, size: 15, color: .white, shadow: Color(white: 0, opacity: 0.5))
                .offset(x: width * 0.58, y: 104 - 2 + Nano7TextMetrics.capTopToBoxTop(size: 15))
                .allowsHitTesting(false)
        }
        .frame(width: width, height: 209, alignment: .topLeading)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(c.unit))
        .accessibilityValue(Text(c.selection.wrappedValue.map(c.label) ?? ""))
        .accessibilityAdjustableAction { direction in
            let values = c.values
            let i = c.selection.wrappedValue.flatMap { values.firstIndex(of: $0) } ?? 0
            switch direction {
            case .increment: c.selection.wrappedValue = values[min(values.count - 1, i + 1)]
            case .decrement: c.selection.wrappedValue = values[max(0, i - 1)]
            @unknown default: break
            }
        }
    }
}

struct Nano7MyWorkouts: View {
    let ctx: Nano7FitCtx

    var body: some View {
        let saved = ctx.fitness.settings.savedWorkouts
        Nano7FitnessList(title: S(0x0dad_0e95, "My Workouts"), playback: ctx.playback) {
            if saved.isEmpty {
                Text(S(0x0dad_0e97, "No Custom Workouts"))
                    .nano7Text(bold: true, size: 19, color: .white, shadow: Color(white: 0, opacity: 0.5))
                    .padding(.top, 140)
            } else {
                Nano7FitGroup(router: ctx.router, rows: saved.map { w in
                    .init(icon: 1394, title: w.title(S)) { ctx.push(.confirm(w.goal, w.music)) }
                })
            }
        }
    }
}

/// "Workout Music" (SilverDB 0x0dad0f35–0f3d): Now Playing, Playlists, Shuffle Songs,
/// None. Radio, Genius Mixes, Podcasts and Audiobooks are left out (no such library
/// in this app).
struct Nano7WorkoutMusicList: View {
    let ctx: Nano7FitCtx
    let goal: Nano7RunGoal?

    var body: some View {
        Nano7FitnessList(title: S(0x0dad_0f35, "Workout Music"), playback: ctx.playback) {
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0f36, "Now Playing"), enabled: ctx.playback.nowPlaying != nil) { pick(.nowPlaying) },
                .init(title: S(0x0dad_0f37, "Playlists")) {
                    if let goal { ctx.push(.playlists(goal)) }
                },
                .init(title: S(0x0dad_0f3c, "Shuffle Songs")) { pick(.shuffleSongs) },
                .init(title: S(0x0dad_0f3d, "None"), accessory: .none) { pick(.none) },
            ])
        }
    }

    private func pick(_ m: Nano7WorkoutMusic) {
        if let goal {
            ctx.push(.confirm(goal, m))
        } else {
            ctx.fitness.changeMusic(m)
            ctx.router.back()
        }
    }
}

struct Nano7PlaylistPicker: View {
    let ctx: Nano7FitCtx
    let goal: Nano7RunGoal?
    var onPick: ((MusicEntry) -> Void)?
    @State private var lists: [MusicEntry]?

    var body: some View {
        Nano7FitnessList(title: S(0x0dad_0f37, "Playlists"), playback: ctx.playback) {
            if let lists, lists.isEmpty {
                Text(S(0x0dad_0f3e, "No Playlists"))
                    .nano7Text(bold: true, size: 19, color: .white, shadow: Color(white: 0, opacity: 0.5))
                    .padding(.top, 140)
            } else if let lists {
                Nano7FitGroup(router: ctx.router, rows: lists.map { p in
                    .init(title: p.title) {
                        if let onPick { onPick(p) } else if let goal { ctx.push(.confirm(goal, .playlist(id: p.id, title: p.title))) }
                    }
                })
            }
        }
        .task { lists = (try? await ctx.accounts.current.library(.playlist)) ?? [] }
    }
}

/// The set-up workout with Start Workout (0x0dad0f23).
struct Nano7StartWorkout: View {
    let ctx: Nano7FitCtx
    let goal: Nano7RunGoal
    let music: Nano7WorkoutMusic

    var body: some View {
        let w = Nano7SavedWorkout(goal: goal, music: music)
        ZStack(alignment: .topLeading) {
            N7Image(index: 1381, width: 240, height: 405).offset(y: 27)
            VStack(spacing: 10) {
                Nano7FitGroup(router: ctx.router, rows: [
                    .init(icon: icon, title: w.title(S), accessory: .none),
                    .init(icon: 1443, title: musicName, accessory: .none),
                ])
                if ctx.fitness.isWorkingOut {
                    Text(S(0x0dad_0fd6, "Workout In Progress"))
                        .nano7Text(bold: true, size: 17, color: .white)
                }
            }
            .offset(y: 37)
            Nano7FitnessButton(title: S(0x0dad_0f23, "Start Workout"), tint: .red, width: 200) {
                Task {
                    await ctx.fitness.start(goal, music: music)
                    ctx.router.fitnessStack = [.workout]
                }
            }
            .offset(x: 20, y: 360)
            Nano7FitnessTitleBar(title: S(0x0dad_0e94, "Workout"), playback: ctx.playback)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }

    private var icon: Int {
        switch goal.kind {
        case .basic: 1391
        case .time: 1393
        case .distance: 1392
        case .calories: 1395
        }
    }

    private var musicName: String {
        switch music {
        case .nowPlaying: S(0x0dad_0f36, "Now Playing")
        case let .playlist(_, title): title
        case .shuffleSongs: S(0x0dad_0f3c, "Shuffle Songs")
        case .none: S(0x0dad_0edf, "No Workout Music")
        }
    }
}

// MARK: - Workout in progress (no capture of the original: inferred from the bitmaps)

struct Nano7WorkoutScreen: View {
    let ctx: Nano7FitCtx

    var body: some View {
        let f = ctx.fitness
        TimelineView(.periodic(from: .now, by: 0.5)) { t in
            let v = f.liveValues(at: t.date)
            ZStack(alignment: .topLeading) {
                N7Image(index: 1421, width: 240, height: 405).offset(y: 27)
                Text(f.machine.state == .paused ? S(0x0dad_0fb8, "Workout Paused") : goalTitle)
                    .nano7Text(bold: false, size: 17, color: Color(white: 0.85))
                    .frame(width: 240)
                    .offset(y: 38)
                Text(Nano7FitnessFormat.duration(v.elapsed, short: S(0x0dad_0fce, "%02d’%02d”"),
                                                 long: S(0x0dad_0fcd, "%02d:%02d’%02d”")))
                    .nano7Text(bold: false, size: 60, color: .white)
                    .frame(width: 240)
                    .offset(y: 60)
                if let g = f.goal, g.kind != .basic {
                    progress(g.fraction(elapsed: v.elapsed, km: v.km, kcal: v.kcal)).offset(x: 20, y: 140)
                }
                statRow(v).offset(y: 165)
                controls.offset(y: 300)
                Color.black.frame(width: 240, height: 27)
                Nano7DarkStatusBar(playback: ctx.playback)
                if f.autoPaused {
                    Nano7MessageBox(message: S(0x0dad_0f2a, "No activity detected.\nWorkout has been paused"),
                                    button: S(0x0dad_0c35, "OK")) { f.dismissAutoPause() }
                }
            }
            .frame(width: 240, height: 432, alignment: .topLeading)
        }
    }

    private var goalTitle: String {
        guard let g = ctx.fitness.goal else { return "" }
        return Nano7SavedWorkout(goal: g, music: .none).title(S)
    }

    private func progress(_ p: Double) -> some View {
        ZStack(alignment: .leading) {
            Capsule().fill(Color(white: 0.2)).frame(width: 200, height: 8)
            Capsule().fill(Color(red: 0.88, green: 0.29, blue: 0)).frame(width: max(8, 200 * p), height: 8)
        }
    }

    private func statRow(_ v: (elapsed: TimeInterval, km: Double, kcal: Double)) -> some View {
        let pace = Nano7FitnessFormat.pace(seconds: v.elapsed, km: v.km, unit: ctx.unit)
        let paceText = pace.map { Nano7FitnessFormat.c(S(0x0dad_0ed1, "%u’%02u”"), UInt32($0.minutes), UInt32($0.seconds)) }
            ?? S(0x0dad_0ed4, "-- --")
        return VStack(spacing: 12) {
            HStack(alignment: .top, spacing: 0) {
                cell(1431, S(0x0dad_0f31, "DISTANCE"), Nano7FitnessFormat.distance(km: v.km, unit: ctx.unit), ctx.unitWord)
                cell(1435, S(0x0dad_0f33, "PACE"), paceText, ctx.unit == .miles ? S(0x0dad_0ed2, "/ mi") : S(0x0dad_0ed3, "/ km"))
            }
            HStack(alignment: .top, spacing: 0) {
                cell(1430, S(0x0dad_0f32, "CALORIES"), "\(Int(v.kcal.rounded()))", S(0x0dad_0f2f, "cal"))
                if ctx.fitness.settings.powerSong != nil {
                    Button { ctx.fitness.playPowerSong() } label: {
                        Text(S(0x0dad_0ef1, "PowerSong"))
                            .nano7Text(bold: true, size: 17, color: .white)
                            .frame(width: 104, height: 40)
                            .background(Color(white: 1, opacity: 0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .frame(width: 120)
                } else {
                    Color.clear.frame(width: 120, height: 1)
                }
            }
        }
    }

    private func cell(_ icon: Int, _ title: String, _ value: String, _ unit: String) -> some View {
        HStack(alignment: .top, spacing: 4) {
            N7Image(index: icon)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).nano7Text(bold: false, size: 13, color: Color(white: 0.75))
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(value).nano7Text(bold: false, size: 22, color: .white).minimumScaleFactor(0.6).lineLimit(1)
                    Text(unit).nano7Text(bold: false, size: 13, color: .white).lineLimit(1)
                }
            }
        }
        .frame(width: 120, alignment: .leading)
        .padding(.leading, 6)
    }

    @ViewBuilder
    private var controls: some View {
        let f = ctx.fitness
        if f.machine.state == .paused {
            VStack(spacing: 8) {
                Nano7FitnessButton(title: S(0x0dad_0f2c, "Resume"), tint: .orange, width: 200) { f.pauseOrResume() }
                Nano7FitnessButton(title: S(0x0dad_0f2b, "End Workout"), tint: .red, width: 200) {
                    Task {
                        await f.end()
                        ctx.router.fitnessStack = [.summary]
                    }
                }
                Button { ctx.push(.changeMusic) } label: {
                    Text(S(0x0dad_0e96, "Change Music")).nano7Text(bold: true, size: 15, color: .white).padding(4)
                }
                .buttonStyle(.plain)
            }
            .frame(width: 240)
            .offset(y: -10)
        } else {
            HStack(spacing: 24) {
                Button { ctx.playback.previous() } label: { N7Image(index: 1440) }.buttonStyle(.plain)
                    .accessibilityLabel(Text(S(0x0dad_0ce6, "Previous track")))
                Button { f.pauseOrResume() } label: { N7Image(index: 1439) }.buttonStyle(.plain)
                    .accessibilityLabel(Text(ctx.playback.nowPlaying?.isPlaying == true ? S(0x0dad_0cec, "Pause") : S(0x0dad_0ceb, "Play")))
                Button { ctx.playback.skipForward() } label: { N7Image(index: 1437) }.buttonStyle(.plain)
                    .accessibilityLabel(Text(S(0x0dad_0ce8, "Next track")))
            }
            .frame(width: 240)
            .offset(y: 40)
        }
    }
}

// MARK: - Summary and calibration

struct Nano7SummaryScreen: View {
    let ctx: Nano7FitCtx
    let record: WorkoutRecord?
    let isLast: Bool

    var body: some View {
        let title = isLast ? S(0x0dad_0fe1, "Workout Completed") : S(0x0dad_0f42, "Summary")
        Nano7FitnessList(title: title, playback: ctx.playback) {
            if let r = record {
                let df = Date.FormatStyle(date: .omitted, time: .shortened)
                let pace = Nano7FitnessFormat.pace(seconds: r.duration, km: r.distanceKm, unit: ctx.unit)
                Nano7FitGroup(router: ctx.router, rows: [
                    .init(title: S(0x0dad_0f43, "Duration"), value: dur(r.duration), accessory: .none),
                    .init(title: S(0x0dad_0f44, "Distance"),
                          value: Nano7FitnessFormat.c(S(ctx.unit == .miles ? 0x0dad_0ec8 : 0x0dad_0ec9, "%s km"),
                                                      Nano7FitnessFormat.distance(km: r.distanceKm, unit: ctx.unit)),
                          accessory: .none),
                    .init(title: S(0x0dad_0f45, "Pace"),
                          value: pace.map { Nano7FitnessFormat.c(S(ctx.unit == .miles ? 0x0dad_0ed0 : 0x0dad_0ecf, "%u’%02u” / km"),
                                                                 UInt32($0.minutes), UInt32($0.seconds)) } ?? S(0x0dad_0f2d, "---"),
                          accessory: .none),
                    .init(title: S(0x0dad_0f46, "Calories"), value: "\(r.calories)", accessory: .none),
                    .init(title: S(0x0dad_0f6c, "Steps"), value: "\(r.steps)", accessory: .none),
                    .init(title: S(0x0dad_0f47, "Start Time"), value: r.date.formatted(df), accessory: .none),
                    .init(title: S(0x0dad_0f48, "End Time"), value: r.date.addingTimeInterval(r.duration).formatted(df),
                          accessory: .none),
                ], header: isLast ? S(0x0dad_0f61, "Workout Summary") : nil)
                if isLast, let e = ctx.fitness.saveError {
                    Text(e).nano7Text(bold: false, size: 13, color: .white).padding(.horizontal, 12)
                } else if isLast {
                    Text(S(0x0dad_0fe4, "Workout Saved")).nano7Text(bold: true, size: 15, color: .white)
                    // 原機「傳送到 Nike+」的位置（0x0dad0fe5）改成寫入「健康」。
                    if ctx.fitness.lastSavedToHealth {
                        Text(Nano7Assets.shared.language == "zh_TW" ? "已寫入「健康」" : "Saved to Health")
                            .nano7Text(bold: false, size: 13, color: .white)
                    }
                }
                if isLast, let hr = ctx.fitness.lastHeartRate {
                    Nano7FitGroup(router: ctx.router, rows: [
                        .init(title: S(0x0dad_0f4c, "Average"),
                              value: String(format: S(0x0dad_0f5d, "%d bpm"), Int32(hr.average)), accessory: .none),
                        .init(title: S(0x0dad_0f4d, "Max"),
                              value: String(format: S(0x0dad_0f5d, "%d bpm"), Int32(hr.max)), accessory: .none),
                    ], header: S(0x0dad_0f4b, "Heart Rate"))
                }
                if isLast, Nano7Calibration.canCalibrate(measuredKm: r.distanceKm) {
                    Nano7FitnessButton(title: S(0x0dad_0f64, "Calibrate"), tint: .orange, width: 200) { ctx.push(.calibrate) }
                }
            }
        }
    }

    private func dur(_ s: TimeInterval) -> String {
        Nano7FitnessFormat.duration(s, short: S(0x0dad_0fce, "%02d’%02d”"), long: S(0x0dad_0fcd, "%02d:%02d’%02d”"))
    }
}

/// "Calibrate": dial in the real distance (guide p.35). Result per the firmware's
/// Calibration Summary / Successful / Unsuccessful (0x0dad0f62, 0f65, 0f66).
struct Nano7CalibrateScreen: View {
    let ctx: Nano7FitCtx
    @State private var whole: Int? = 0
    @State private var tenth: Int? = 0
    @State private var result: Bool?

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 1381, width: 240, height: 405).offset(y: 27)
            Text(S(0x0dad_0f63, "Enter the actual distance"))
                .nano7Text(bold: false, size: 15, color: .white)
                .multilineTextAlignment(.center)
                .frame(width: 220).frame(width: 240)
                .offset(y: 36)
            Nano7DialFrame(columns: [
                .init(values: Array(0...99), selection: $whole, unit: "."),
                .init(values: Array(0...9), selection: $tenth, unit: ctx.unitWord),
            ]).offset(y: 80)
            Nano7FitnessButton(title: S(0x0dad_0f06, "Calibrate"), tint: .red, width: 200) {
                let v = Double(whole ?? 0) + Double(tenth ?? 0) / 10
                result = ctx.fitness.calibrate(actualKm: ctx.unit.toKilometres(v))
            }
            .offset(x: 20, y: 330)
            Nano7FitnessTitleBar(title: S(0x0dad_0f62, "Calibration Summary"), playback: ctx.playback)
            if let result {
                Nano7MessageBox(message: result ? S(0x0dad_0f65, "Successful") : S(0x0dad_0f66, "Unsuccessful"),
                                button: S(0x0dad_0c35, "OK")) { ctx.router.back() }
            }
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
        .onAppear {
            let d = ctx.unit.fromKilometres(ctx.fitness.lastRecord?.distanceKm ?? 0)
            whole = Int(d)
            tenth = Int(((d - Double(Int(d))) * 10).rounded()) % 10
        }
    }
}

// MARK: - History (guide p.36)

struct Nano7HistoryScreen: View {
    let ctx: Nano7FitCtx

    var body: some View {
        let months = Nano7HistoryGrouping.months(ctx.fitness.workouts, calendar: .current)
        Nano7FitnessList(title: S(0x0dad_0e93, "History"), playback: ctx.playback) {
            Nano7FitGroup(router: ctx.router, rows: [
                .init(icon: 1397, title: S(0x0dad_0f51, "Personal Bests")) { ctx.push(.bests) },
                .init(icon: 1394, title: S(0x0dad_0f52, "Workout Totals")) { ctx.push(.totals) },
            ])
            if !months.isEmpty {
                Nano7FitGroup(router: ctx.router, rows: months.map { m in
                    .init(title: m.month.formatted(.dateTime.month(.wide).year()),
                          value: m.records.count == 1 ? S(0x0dad_0f5a, "1 Item")
                              : Nano7FitnessFormat.c(S(0x0dad_0f59, "%d Items"), Int32(m.records.count))) {
                        ctx.push(.month(m.month))
                    }
                })
            }
        }
    }
}

struct Nano7MonthScreen: View {
    let ctx: Nano7FitCtx
    let month: Date
    @State private var confirm = false

    var body: some View {
        let records = Nano7HistoryGrouping.months(ctx.fitness.workouts, calendar: .current)
            .first { $0.month == month }?.records ?? []
        ZStack(alignment: .topLeading) {
            Nano7FitnessList(title: month.formatted(.dateTime.month(.wide).year()), playback: ctx.playback) {
                Nano7FitGroup(router: ctx.router, rows: records.map { r in
                    .init(icon: r.mode.isRun ? 1393 : 1387,
                          title: r.date.formatted(.dateTime.month(.abbreviated).day()),
                          value: Nano7FitnessFormat.c(S(0x0dad_0f5b, "%s, %s cal"),
                                                      Nano7FitnessFormat.c(S(ctx.unit == .miles ? 0x0dad_0ec8 : 0x0dad_0ec9, "%s km"),
                                                                           Nano7FitnessFormat.distance(km: r.distanceKm, unit: ctx.unit)),
                                                      "\(r.calories)")) { ctx.push(.detail(r.id)) }
                })
                if ctx.fitness.canClear(records) {
                    Nano7FitnessButton(title: S(0x0dad_0f53, "Clear"), tint: .red, width: 200) { confirm = true }
                }
            }
            if confirm {
                Color.black.opacity(0.5)
                VStack(spacing: 8) {
                    Nano7FitnessButton(title: S(0x0dad_0f57, "Delete All"), tint: .red, width: 220) {
                        Task {
                            await ctx.fitness.clear(records)
                            confirm = false
                            ctx.router.back()
                        }
                    }
                    Nano7FirmwareButton(title: S(0x0dad_0f58, "Cancel"), style: .grey, width: 220) { confirm = false }
                }
                .offset(x: 10, y: 320)
            }
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }
}

struct Nano7BestsScreen: View {
    let ctx: Nano7FitCtx

    var body: some View {
        let bests = Nano7PersonalBest.compute(ctx.fitness.workouts)
        Nano7FitnessList(title: S(0x0dad_0f51, "Personal Bests"), playback: ctx.playback) {
            Nano7FitGroup(router: ctx.router, rows: bests.map { b in
                .init(title: b.stringKey == 0
                        ? (ctx.fitness.templates.first { $0.id == "5k" }?.shortTitle[Nano7Assets.shared.language] ?? b.fallback)
                        : S(b.stringKey, b.fallback),
                      value: b.seconds.map { Nano7FitnessFormat.duration($0, short: S(0x0dad_0fce, "%02d’%02d”"),
                                                                          long: S(0x0dad_0fcd, "%02d:%02d’%02d”")) }
                        ?? S(0x0dad_0f2d, "---"),
                      accessory: .none)
            })
        }
    }
}

struct Nano7TotalsScreen: View {
    let ctx: Nano7FitCtx

    var body: some View {
        let t = Nano7WorkoutTotals(ctx.fitness.workouts)
        let km = { (v: Double) in
            Nano7FitnessFormat.c(S(ctx.unit == .miles ? 0x0dad_0ec8 : 0x0dad_0ec9, "%s km"), Nano7FitnessFormat.distance(km: v, unit: ctx.unit))
        }
        Nano7FitnessList(title: S(0x0dad_0f52, "Workout Totals"), playback: ctx.playback) {
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0f67, "Workouts"), value: "\(t.workouts)", accessory: .none),
                .init(title: S(0x0dad_0f68, "Furthest"), value: km(t.furthestKm), accessory: .none),
                .init(title: S(0x0dad_0f69, "Run Distance"), value: km(t.runKm), accessory: .none),
                .init(title: S(0x0dad_0f6a, "Time"), value: Nano7FitnessFormat.duration(t.seconds, short: S(0x0dad_0fce, "%02d’%02d”"),
                                                                                        long: S(0x0dad_0fcd, "%02d:%02d’%02d”")),
                      accessory: .none),
                .init(title: S(0x0dad_0f6b, "Calories"), value: "\(t.calories)", accessory: .none),
                .init(title: S(0x0dad_0f6c, "Steps"), value: "\(t.steps)", accessory: .none),
            ])
        }
    }
}

// MARK: - Settings (the ⓘ on the Fitness screen, guide p.32)

struct Nano7FitnessSettingsScreen: View {
    let ctx: Nano7FitCtx
    let route: Nano7FitnessRoute
    @State private var resetPick: Bool?

    private var f: Nano7FitnessModel { ctx.fitness }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Nano7FitnessList(title: title, playback: ctx.playback) { content }
            if let walk = resetPick {
                Color.black.opacity(0.5)
                VStack(spacing: 8) {
                    Text(S(0x0dad_0f00, "This will undo your calibration"))
                        .nano7Text(bold: true, size: 17, color: .white).multilineTextAlignment(.center).frame(width: 220)
                    Nano7FitnessButton(title: S(0x0dad_0f02, "Reset Calibration"), tint: .red, width: 220) {
                        if walk { f.settings.calibration.walkFactor = nil } else { f.settings.calibration.runFactor = nil }
                        resetPick = nil
                    }
                    Nano7FirmwareButton(title: S(0x0dad_0f03, "Cancel"), style: .grey, width: 220) { resetPick = nil }
                }
                .offset(x: 10, y: 260)
            }
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }

    private var title: String {
        switch route {
        case .personal: S(0x0dad_0f18, "Personal Info")
        case .units: S(0x0dad_0ef4, "Units of Measure")
        case .distances: S(0x0dad_0ef5, "Distances")
        case .walkSettings: S(0x0dad_0eef, "Walk")
        case .runSettings: S(0x0dad_0eee, "Run")
        case .spoken: S(0x0dad_0ef3, "Spoken Feedback")
        case .sportKit: S(0x0dad_0efc, "Nike + iPod Sport Kit")
        case .resetCalibration: S(0x0dad_0efd, "Reset Calibration")
        case .powerSong: S(0x0dad_0ef1, "PowerSong")
        default: S(0x0dad_0eed, "Settings")
        }
    }

    private var notSet: String { S(0x0dad_0f15, "Not Set") }

    @ViewBuilder
    private var content: some View {
        let s = f.settings
        switch route {
        case .personal:
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0ef9, "Height"), value: heightText) { ctx.push(.height) },
                .init(title: S(0x0dad_0ef8, "Weight"), value: weightText) { ctx.push(.weight) },
            ])
        case .units:
            choice([(S(0x0dad_0f0c, "English"), s.measure == .english, { f.settings.measure = .english }),
                    (S(0x0dad_0f0d, "Metric"), s.measure == .metric, { f.settings.measure = .metric })])
        case .distances:
            choice([(S(0x0dad_0f0a, "Miles"), s.distance == .miles, { f.settings.distance = .miles }),
                    (S(0x0dad_0f0b, "Kilometres"), s.distance == .kilometres, { f.settings.distance = .kilometres })])
        case .walkSettings:
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0fcf, "Daily Step Goal"),
                      value: s.dailyGoal.isOn ? s.dailyGoal.steps.formatted() : S(0x0dad_0fd1, "Off")) { ctx.push(.dailyGoal) },
            ])
        case .runSettings:
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0ef1, "PowerSong"), value: s.powerSong?.title ?? S(0x0dad_0ef2, "None Selected")) {
                    ctx.push(.powerSong)
                },
                .init(title: S(0x0dad_0ef3, "Spoken Feedback"), value: voiceName(s.voice)) { ctx.push(.spoken) },
            ])
        case .spoken:
            choice(Nano7SpokenVoice.allCases.map { v in (voiceName(v), s.voice == v, { f.settings.voice = v }) })
        case .powerSong:
            Nano7PowerSongPicker(ctx: ctx)
        case .sportKit:
            // 心率：讀「健康」裡最近的心率樣本（Apple Watch 或有心率的 AirPods），顯示在
            // 原機顯示心率監視器狀態的位置；沒有樣本就是原機的「未連結」（0x0dad0ee6）。
            let hrValue = f.latestHeartRate.map {
                String(format: S(0x0dad_0f5d, "%d bpm"), Int32($0.bpm))
            } ?? S(0x0dad_0ee6, "Not Linked")
            Nano7FitGroup(router: ctx.router, rows: [
                .init(icon: 1396, title: S(0x0dad_0efb, "Heart Rate Monitor"), value: hrValue,
                      accessory: .none),
                .init(title: S(0x0dad_0f04, "Remote"), value: S(0x0dad_0ee6, "Not Linked"), accessory: .none, enabled: false),
            ])
            // Not a firmware string (the nano had no such note): where the data comes from now.
            Text(Nano7Assets.shared.language == "zh_TW" ? "心率與體能訓練資料由「健康」App 提供；Nike+ 上傳與感應器不適用。"
                 : "Heart rate and workouts come from Health. Nike+ upload and sensors are not available.")
                .nano7Text(bold: false, size: 13, color: .white).frame(width: 220)
        case .resetCalibration:
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0f9e, "Walk Calibration"),
                      value: s.calibration.walkFactor == nil ? S(0x0dad_0eff, "Uncalibrated") : S(0x0dad_0efe, "Calibrated"),
                      enabled: s.calibration.walkFactor != nil) { resetPick = true },
                .init(title: S(0x0dad_0f9d, "Run Calibration"),
                      value: s.calibration.runFactor == nil ? S(0x0dad_0eff, "Uncalibrated") : S(0x0dad_0efe, "Calibrated"),
                      enabled: s.calibration.runFactor != nil) { resetPick = false },
            ])
        default:
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0f18, "Personal Info")) { ctx.push(.personal) },
                .init(title: S(0x0dad_0ef4, "Units of Measure"),
                      value: s.measure == .english ? S(0x0dad_0f0c, "English") : S(0x0dad_0f0d, "Metric")) { ctx.push(.units) },
                .init(title: S(0x0dad_0ef5, "Distances"),
                      value: s.distance == .miles ? S(0x0dad_0f0a, "Miles") : S(0x0dad_0f0b, "Kilometres")) { ctx.push(.distances) },
            ])
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0eef, "Walk")) { ctx.push(.walkSettings) },
                .init(title: S(0x0dad_0eee, "Run")) { ctx.push(.runSettings) },
            ])
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0efc, "Nike + iPod Sport Kit")) { ctx.push(.sportKit) },
                .init(title: S(0x0dad_0efd, "Reset Calibration")) { ctx.push(.resetCalibration) },
            ])
        }
    }

    private func choice(_ items: [(String, Bool, () -> Void)]) -> some View {
        Nano7FitGroup(router: ctx.router, rows: items.map { i in
            .init(title: i.0, accessory: i.1 ? .check : .none) { i.2() }
        })
    }

    private func voiceName(_ v: Nano7SpokenVoice) -> String {
        switch v {
        case .male: S(0x0dad_0f07, "Male")
        case .female: S(0x0dad_0f08, "Female")
        case .off: S(0x0dad_0f09, "Off")
        }
    }

    private var heightText: String {
        guard let cm = f.settings.heightCm else { return notSet }
        let h = f.settings.measure.height(fromCentimetres: cm)
        return f.settings.measure == .metric ? Nano7FitnessFormat.c(S(0x0dad_0f1d, "%d cm"), Int32(h.0))
            : Nano7FitnessFormat.c(S(0x0dad_0f1c, "%d ft %d in"), Int32(h.0), Int32(h.1))
    }

    /// Weight to the half unit: the firmware's `.0` / `.5` strings (0x0dad0f7a /
    /// 0f79) with `%s kg` / `%s lbs` (0x0dad0f21 / 0f22).
    private var weightText: String {
        guard let kg = f.settings.weightKg else { return notSet }
        let m = f.settings.measure
        let parts = m.weightParts(halfUnits: m.weightHalfUnits(fromKilograms: kg))
        let number = "\(parts.whole)" + (parts.half ? S(0x0dad_0f79, ".5") : S(0x0dad_0f7a, ".0"))
        return Nano7FitnessFormat.c(m == .metric ? S(0x0dad_0f21, "%s kg") : S(0x0dad_0f22, "%s lbs"), number)
    }
}

/// PowerSong: a song or a playlist from the library (guide p.32).
struct Nano7PowerSongPicker: View {
    let ctx: Nano7FitCtx
    @State private var songs: [MusicEntry]?
    @State private var lists: [MusicEntry]?

    var body: some View {
        let current = ctx.fitness.settings.powerSong?.id
        VStack(spacing: Nano7GroupedList.groupGap) {
            Nano7FitGroup(router: ctx.router, rows: [
                .init(title: S(0x0dad_0ef2, "None Selected"), accessory: current == nil ? .check : .none) {
                    ctx.fitness.settings.powerSong = nil
                },
            ])
            if let lists, !lists.isEmpty {
                Nano7FitGroup(router: ctx.router, rows: lists.prefix(30).map { p in
                    .init(icon: 1443, title: p.title, accessory: current == p.id ? .check : .none) {
                        ctx.fitness.settings.powerSong = .init(id: p.id, title: p.title, isPlaylist: true)
                    }
                }, header: S(0x0dad_0f37, "Playlists"))
            }
            if let songs, !songs.isEmpty {
                Nano7FitGroup(router: ctx.router, rows: songs.prefix(200).map { s in
                    .init(title: s.title, accessory: current == s.id ? .check : .none) {
                        ctx.fitness.settings.powerSong = .init(id: s.id, title: s.title, isPlaylist: false)
                    }
                })
            }
        }
        .task {
            lists = (try? await ctx.accounts.current.library(.playlist)) ?? []
            songs = (try? await ctx.accounts.current.library(.song)) ?? []
        }
    }
}

/// The dials of Settings: Height, Weight, Daily Step Goal (guide: "flick the dial").
struct Nano7FitnessDial: View {
    let ctx: Nano7FitCtx
    let route: Nano7FitnessRoute
    @State private var a: Int?
    @State private var b: Int?
    @State private var goalOn = false

    private var f: Nano7FitnessModel { ctx.fitness }

    var body: some View {
        let m = f.settings.measure
        ZStack(alignment: .topLeading) {
            N7Image(index: 1381, width: 240, height: 405).offset(y: 27)
            if route == .dailyGoal {
                Nano7FitGroup(router: ctx.router, rows: [
                    .init(title: S(0x0dad_0fcf, "Daily Step Goal"),
                          value: goalOn ? S(0x0dad_0fd2, "On") : S(0x0dad_0fd1, "Off"), accessory: .none) { goalOn.toggle() },
                ])
                .offset(y: 34)
            }
            Nano7DialFrame(columns: columns(m)).offset(y: route == .dailyGoal ? 100 : 60)
            Nano7FitnessButton(title: S(0x0dad_0ae6, "Done"), tint: .red, width: 200) {
                commit(m)
                ctx.router.back()
            }
            .offset(x: 20, y: 345)
            Nano7FitnessTitleBar(title: title, playback: ctx.playback)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
        .onAppear { load(m) }
    }

    private var title: String {
        switch route {
        case .weight: S(0x0dad_0ef8, "Weight")
        case .height: S(0x0dad_0ef9, "Height")
        default: S(0x0dad_0fd3, "Steps per Day")
        }
    }

    private func columns(_ m: Nano7MeasureSystem) -> [Nano7DialColumn] {
        switch route {
        case .weight:
            // 0.5 steps: one row per half unit, labelled with the firmware's `.0` /
            // `.5` strings (0x0dad0f7a / 0f79).
            [.init(values: Array(m.weightRangeHalfUnits), selection: $a,
                   unit: m == .metric ? S(0x0dad_0f76, "kg") : S(0x0dad_0f75, "lbs"),
                   label: { h in "\(h / 2)\(h % 2 == 1 ? S(0x0dad_0f79, ".5") : S(0x0dad_0f7a, ".0"))" })]
        case .height where m == .english:
            [.init(values: Array(3...8), selection: $a, unit: S(0x0dad_0f7b, "ft")),
             .init(values: Array(0...11), selection: $b, unit: S(0x0dad_0f7c, "in"))]
        case .height:
            [.init(values: Array(m.heightRangeCentimetres), selection: $a, unit: S(0x0dad_0f7e, "cm"))]
        default:
            [.init(values: Nano7DailyGoal.range, selection: $a, unit: S(0x0dad_0fc9, "steps"), label: { $0.formatted() })]
        }
    }

    private func load(_ m: Nano7MeasureSystem) {
        switch route {
        case .weight: a = m.weightHalfUnits(fromKilograms: f.settings.weightKg ?? 70)
        case .height:
            let h = m.height(fromCentimetres: f.settings.heightCm ?? 170)
            a = h.0
            b = h.1
        default:
            a = f.settings.dailyGoal.steps
            goalOn = f.settings.dailyGoal.isOn
        }
    }

    private func commit(_ m: Nano7MeasureSystem) {
        switch route {
        case .weight: if let a { f.settings.weightKg = m.kilograms(fromHalfUnits: a) }
        case .height:
            if let a { f.settings.heightCm = m == .metric ? Double(a) : m.centimetres(feet: a, inches: b ?? 0) }
        default:
            f.settings.dailyGoal = Nano7DailyGoal(isOn: goalOn, steps: a ?? 10_000)
        }
    }
}
