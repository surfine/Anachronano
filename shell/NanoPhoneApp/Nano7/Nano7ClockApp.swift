import NanoOnWatchCore
import SwiftUI
import UIKit

// The nano 7 Clock app (user guide 2015, chapter 9): the clock face, then swipe left
// to the stopwatch and again to the timer. Firmware bitmaps throughout; positions
// measured on the firmware's own face previews (SilverImagesDB 1035–1159) and on the
// emulator captures of the stopwatch and clock (docs/coldboot-evidence/). Logic in
// Core `Nano7ClockKit.swift`; state in `Nano7ClockModel`.

enum Nano7ClockRoute: Hashable {
    case stopwatch, timer, timerEnd
}

struct Nano7ClockApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let clock: Nano7ClockModel
    let canvasHeight: Double
    @AppStorage("nano7.body.color") private var bodyColorID = Nano7BodyColor.defaultID

    var body: some View {
        Nano7Stack(router: router, stack: router.clockStack, canvasHeight: canvasHeight) {
            page(0) { Nano7ClockFacePage(clock: clock, bodyID: bodyColorID) }
        } screen: { route in
            switch route {
            case .stopwatch: page(1) { Nano7StopwatchPage(clock: clock, playback: playback) }
            case .timer: page(2) { Nano7TimerPage(router: router, clock: clock, playback: playback) }
            case .timerEnd: Nano7TimerEndScreen(router: router, clock: clock, playback: playback)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.black)
        .overlay {
            if clock.timerDone {
                Nano7MessageBox(message: Nano7Assets.shared.string(0x0dad_0c34, "Timer Done"),
                                button: Nano7Assets.shared.string(0x0dad_0c35, "OK")) { clock.dismissTimerDone() }
            }
        }
    }

    /// One of the three pages: page dots at the bottom (`n7_0193` white, `n7_0192`
    /// grey; emulator: y 418, x 102 + 14n), swipe left to the next page.
    private func page<C: View>(_ index: Int, @ViewBuilder content: () -> C) -> some View {
        ZStack(alignment: .topLeading) {
            content()
            HStack(spacing: 7) {
                ForEach(0..<3, id: \.self) { N7Image(index: $0 == index ? 193 : 192) }
            }
            .offset(x: 102, y: 418)
            .allowsHitTesting(false)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .contentShape(.rect)
        .simultaneousGesture(
            DragGesture(minimumDistance: 12).onEnded { v in
                // Guide: "Swipe left to see the stopwatch controls … twice to see the timer."
                guard index < 2, v.translation.width < -40,
                      abs(v.translation.width) > abs(v.translation.height) else { return }
                router.push(index == 0 ? Nano7ClockRoute.stopwatch : .timer)
            }
        )
    }
}

// MARK: - Clock face

struct Nano7ClockFacePage: View {
    let clock: Nano7ClockModel
    let bodyID: String
    @State private var controls = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Nano7ClockFaceView(kind: clock.settings.face, bodyID: bodyID, date: Self.now(context.date),
                                   use24Hour: clock.use24Hour, worldClocks: clock.settings.worldClocks,
                                   steps: clock.stepsToday)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_0b42, "Clock")))
            .accessibilityValue(Text(Nano7Clock.string(Date())))
            .accessibilityHint(Text(Nano7Assets.shared.string(controls ? 0x0dad_0c2b : 0x0dad_0c2a,
                                                                 "Double-tap to show clock controls")))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { toggleControls() }
            if controls { controlBar }
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
        .contentShape(.rect)
        // Guide: "tap the clock face, then tap the left or right arrows that appear".
        .onTapGesture { toggleControls() }
        .onAppear { clock.refreshSteps() }
        .onChange(of: clock.settings.face) { clock.refreshSteps() }
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.2)) { controls.toggle() }
    }

    static func now(_ date: Date) -> Date {
        #if DEBUG
        // `-nano7ClockTime 36570`: seconds after midnight (10:09:30), for screenshots.
        if let s = UserDefaults.standard.object(forKey: "nano7ClockTime") as? String, let t = Double(s) {
            return Calendar.current.startOfDay(for: date).addingTimeInterval(t)
        }
        #endif
        return date
    }

    /// Emulator: a dark bar over y 381–432 with block arrows at both ends and "1 of 6".
    private var controlBar: some View {
        let faces = PlayerClockFaceKind.allCases
        let i = clock.settings.face.rawValue
        return ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(white: 24 / 255, opacity: 0.92), Color(white: 6 / 255, opacity: 0.92)],
                           startPoint: .top, endPoint: .bottom)
                .frame(width: 240, height: 51)
                .offset(y: 381)
            Text(String(format: Nano7Assets.shared.string(0x0dad_0c2e, "%d of %d"), i + 1, faces.count))
                .nano7Text(bold: true, size: 20, color: .white)
                .frame(width: 240)
                .offset(y: 395 + Nano7TextMetrics.capTopToBoxTop(size: 20))
                .allowsHitTesting(false)
            // Emulator (docs/coldboot-evidence/20261203-touch4-native-clock.png): the arrow
            // cores at x 10–34 and 205–229, y 396–417 are the photo viewer's arrows
            // `n7_1473`／`1474` (same 25×22 silhouette; cores at 22,26 and 25,26 inside).
            arrow(left: true) { clock.settings.face = faces[(i + faces.count - 1) % faces.count] }
                .offset(x: -12, y: 370)
                .accessibilityLabel(Nano7Assets.shared.string(0x0dad_0c2d, "Previous Clock"))
            arrow(left: false) { clock.settings.face = faces[(i + 1) % faces.count] }
                .offset(x: 180, y: 370)
                .accessibilityLabel(Nano7Assets.shared.string(0x0dad_0c2c, "Next Clock"))
        }
        .transition(.opacity)
    }

    private func arrow(left: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            N7Image(index: left ? 1473 : 1474)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

extension Color {
    init(rgb c: PlayerFaceTone.RGB) {
        self.init(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }
}

/// One clock face, 240×432, for a body colour and a moment.
struct Nano7ClockFaceView: View {
    let kind: PlayerClockFaceKind
    let bodyID: String
    let date: Date
    let use24Hour: Bool
    let worldClocks: [String]
    let steps: Int?

    private var calendar: Calendar { .autoupdatingCurrent }
    private var accent: Int? { PlayerFaceTone.accentSlot(bodyID) }
    private var slot: Int { PlayerFaceTone.colorSlot(bodyID) }

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch kind {
            case .analog: analogLight
            case .analogColor: analogColor
            case .digital: digital
            case .digitalLarge: digitalLarge
            case .led: led
            case .world: world
            }
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
        .clipped()
    }

    // MARK: Text

    private var language: String { Nano7Assets.shared.language }

    /// "Sunday, Apr 24" (preview text) / "4月24日 星期日".
    private func dateText(_ d: Date, zone: TimeZone? = nil) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: language == "zh_TW" ? "zh_TW" : "en_US")
        if let zone { f.timeZone = zone }
        f.setLocalizedDateFormatFromTemplate("EEEEMMMd")
        return f.string(from: d)
    }

    private func amPM(_ d: Date, zone: TimeZone? = nil) -> String {
        var cal = calendar
        if let zone { cal.timeZone = zone }
        let pm = cal.component(.hour, from: d) >= 12
        let f = DateFormatter()
        f.locale = Locale(identifier: language == "zh_TW" ? "zh_TW" : "en_US")
        return pm ? f.pmSymbol : f.amSymbol
    }

    private func centred(_ s: String, size: CGFloat, capTop: CGFloat, color: Color, bold: Bool = false) -> some View {
        Text(s)
            .nano7Text(bold: bold, size: size, color: color)
            .lineLimit(1)
            .fixedSize()
            .frame(width: 240)
            .offset(y: capTop + Nano7TextMetrics.capTopToBoxTop(size: size))
    }

    // MARK: Analog

    /// Hands are 34×161 with the pivot at (17, 128) (measured on preview 1036: the
    /// hour hand reaches 63 from the centre and 11 behind, the minute hand 114 and 11).
    private func hand(_ index: Int, angle: Double, tint: Color? = nil, size: CGSize = CGSize(width: 34, height: 161),
                      pivot: CGPoint = CGPoint(x: 17, y: 128), centre: CGPoint = CGPoint(x: 120, y: 216)) -> some View {
        Group {
            if let ui = Nano7Assets.shared.image(index) {
                if let tint {
                    Image(uiImage: ui).resizable().renderingMode(.template).foregroundStyle(tint)
                } else {
                    Image(uiImage: ui).resizable()
                }
            } else { Color.clear }
        }
        .frame(width: size.width, height: size.height)
        .rotationEffect(.degrees(angle), anchor: UnitPoint(x: pivot.x / size.width, y: pivot.y / size.height))
        .offset(x: centre.x - pivot.x, y: centre.y - pivot.y)
    }

    private func analogHands(hour: Int, minute: Int, second: Int, secondTint: Color?, cap: Int) -> some View {
        let a = PlayerClockHands.angles(date, calendar: calendar)
        return ZStack(alignment: .topLeading) {
            hand(hour, angle: a.hour)
            hand(minute, angle: a.minute)
            hand(second, angle: a.second, tint: secondTint)
            N7Image(index: cap).offset(x: 117, y: 213)
        }
    }

    /// The white face with the body's accent (black face for Slate and Space Gray):
    /// previews 1035–1045. Dial `n7_0976` is white with see-through numerals, so the
    /// accent under it colours them.
    private var analogLight: some View {
        let ink: Color = accent.map { Color(rgb: PlayerFaceTone.accentInk[$0]) } ?? .white
        let dateInk: Color = accent == 0 ? Color(white: 59 / 255) : ink
        return ZStack(alignment: .topLeading) {
            (accent == nil ? Color.black : Color.white)
            centred(dateText(date), size: 20, capTop: 41, color: dateInk)
            if accent == nil {
                N7Image(index: 971).offset(x: 5, y: 101)
            } else {
                Circle().fill(ink).frame(width: 226, height: 226).offset(x: 7, y: 103)
                N7Image(index: 976).offset(x: 5, y: 101)
            }
            if !use24Hour { centred(amPM(date), size: 18, capTop: 380, color: dateInk) }
            analogHands(hour: accent == nil ? 977 : 972, minute: accent == nil ? 978 : 973, second: 974,
                        secondTint: nil, cap: 975)
        }
    }

    /// The face in the body's colour: previews 1059–1070.
    private var analogColor: some View {
        ZStack(alignment: .topLeading) {
            Color(rgb: PlayerFaceTone.colorBackgrounds[slot])
            centred(dateText(date), size: 20, capTop: 41, color: .white)
            N7Image(index: 971).offset(x: 5, y: 101)
            if !use24Hour { centred(amPM(date), size: 18, capTop: 380, color: .white) }
            analogHands(hour: 977, minute: 978, second: 974,
                        secondTint: Color(rgb: PlayerFaceTone.colorSecondHands[slot]), cap: 981)
        }
    }

    // MARK: Digital

    private var hm: (h: Int, m: Int) {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0, c.minute ?? 0)
    }

    /// "10:09" in `n7_0947`… (50×71, "1" 38 wide, colon `n7_0957` 18 wide), centred at
    /// y 158; date below, cap top 253 (preview 1098–1109).
    private var digital: some View {
        let text = PlayerTimeText.hhmm(hour24: hm.h, minute: hm.m, use24Hour: use24Hour, padHour: false)
        let indices = text.map { $0 == ":" ? 957 : 947 + Int(String($0))! }
        let widths = indices.map { Nano7Assets.shared.image($0)?.size.width ?? 50 }
        let total = widths.reduce(0, +)
        return ZStack(alignment: .topLeading) {
            Color(rgb: PlayerFaceTone.colorBackgrounds[slot])
            HStack(spacing: 0) { ForEach(Array(indices.enumerated()), id: \.offset) { N7Image(index: $0.element) } }
                .offset(x: (240 - total) / 2, y: 158)
            centred(dateText(date) + (use24Hour ? "" : "  " + amPM(date)), size: 21, capTop: 253, color: .white)
        }
    }

    /// Hours over minutes in `n7_0960`… (94×138) at x 20 / 126, y 74 / 246; date on
    /// top (previews 1111–1121).
    private var digitalLarge: some View {
        let h = PlayerTimeText.hour(hm.h, use24Hour: use24Hour)
        let black = accent == nil
        return ZStack(alignment: .topLeading) {
            Color(rgb: PlayerFaceTone.largeBackground(bodyID))
            centred(dateText(date), size: 24, capTop: 22, color: Color(white: black ? 232 / 255 : 247 / 255))
            N7Image(index: 960 + h / 10).offset(x: 20, y: 74)
            N7Image(index: 960 + h % 10).offset(x: 126, y: 74)
            N7Image(index: 960 + hm.m / 10).offset(x: 20, y: 246)
            N7Image(index: 960 + hm.m % 10).offset(x: 126, y: 246)
        }
    }

    // MARK: LED

    /// The dot-matrix face (previews 1135–1145): weekday and date on top, time, the
    /// shoe and today's steps at the bottom (steps from the iPhone's motion sensor).
    private var led: some View {
        let c = PlayerFaceTone.ledColor(bodyID)
        let comps = calendar.dateComponents([.weekday, .month, .day], from: date)
        let h = PlayerTimeText.hour(hm.h, use24Hour: use24Hour)
        let month = comps.month ?? 1, day = comps.day ?? 1
        // Date right-aligned at 232: digits 31 wide on a 30 pitch, the dash 17 wide.
        var dateParts: [(Int, CGFloat, CGFloat)] = [] // (image, x, y)
        var x: CGFloat = 232
        for d in String(day).reversed().map({ Int(String($0))! }) {
            x -= day >= 10 && dateParts.isEmpty ? 31 : (dateParts.isEmpty ? 31 : 30)
            dateParts.append((PlayerLEDGlyph.date(d, color: c), x, 17))
        }
        x -= 17
        dateParts.append((PlayerLEDGlyph.dash(color: c), x, 33))
        for d in String(month).reversed().map({ Int(String($0))! }) {
            x -= dateParts.last?.0 == PlayerLEDGlyph.dash(color: c) ? 31 : 30
            dateParts.append((PlayerLEDGlyph.date(d, color: c), x, 17))
        }
        let stepText = steps.map(String.init) ?? ""
        return ZStack(alignment: .topLeading) {
            Color.black
            N7Image(index: PlayerLEDGlyph.day(comps.weekday ?? 1, color: c)).offset(x: 10, y: 17)
            ForEach(Array(dateParts.enumerated()), id: \.offset) { N7Image(index: $0.element.0).offset(x: $0.element.1, y: $0.element.2) }
            if h >= 10 || use24Hour { N7Image(index: PlayerLEDGlyph.time(h / 10, color: c)).offset(x: 4, y: 167) }
            N7Image(index: PlayerLEDGlyph.time(h % 10, color: c)).offset(x: 56, y: 167)
            N7Image(index: PlayerLEDGlyph.colon(color: c)).offset(x: 110, y: 185)
            N7Image(index: PlayerLEDGlyph.time(hm.m / 10, color: c)).offset(x: 129, y: 167)
            N7Image(index: PlayerLEDGlyph.time(hm.m % 10, color: c)).offset(x: 181, y: 167)
            N7Image(index: PlayerLEDGlyph.shoe(color: c)).offset(x: 2, y: 369)
            ForEach(Array(stepText.enumerated()), id: \.offset) { i, ch in
                N7Image(index: PlayerLEDGlyph.steps(Int(String(ch))!, color: c))
                    .offset(x: 230 - 15 * CGFloat(stepText.count - i), y: 389)
            }
        }
    }

    // MARK: World clock

    private static func cityName(_ id: String) -> String {
        Nano7WorldCities.name(id)
    }

    /// Preview 1159: the home city on a 212 dial (`n7_1008`, centre 120,117), two
    /// more on 94 dials (`n7_1013`, centres 61/179, 325), names and "Sunday, AM" under each.
    private var world: some View {
        let zones = worldClocks.prefix(2).map { TimeZone(identifier: $0) ?? .current }
        return ZStack(alignment: .topLeading) {
            Color.white
            N7Image(index: 1008).offset(x: 14, y: 11)
            worldHands(zone: .current, centre: CGPoint(x: 120, y: 117), large: true)
            label(Self.cityName(TimeZone.current.identifier), sub: subtitle(.current), x: 0, width: 240,
                  capTop: 233, sizes: (20, 14))
            ForEach(Array(zones.enumerated()), id: \.offset) { i, z in
                let cx: CGFloat = i == 0 ? 61 : 179
                N7Image(index: 1013).offset(x: cx - 47, y: 278)
                worldHands(zone: z, centre: CGPoint(x: cx, y: 325), large: false)
                label(Self.cityName(z.identifier), sub: subtitle(z), x: cx - 60, width: 120, capTop: 383, sizes: (16, 13))
            }
        }
    }

    private func subtitle(_ z: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: language == "zh_TW" ? "zh_TW" : "en_US")
        f.timeZone = z
        f.setLocalizedDateFormatFromTemplate("EEEE")
        // Firmware format "%s, %s" (C strings): swap to %@ before formatting Swift strings.
        let format = Nano7Assets.shared.string(0x0dad_0c54, "%@, %@").replacingOccurrences(of: "%s", with: "%@")
        return use24Hour ? f.string(from: date) : String(format: format, f.string(from: date), amPM(date, zone: z))
    }

    private func label(_ name: String, sub: String, x: CGFloat, width: CGFloat, capTop: CGFloat,
                       sizes: (CGFloat, CGFloat)) -> some View {
        ZStack(alignment: .topLeading) {
            Text(name).nano7Text(bold: false, size: sizes.0, color: Color(white: 76 / 255))
                .lineLimit(1).minimumScaleFactor(0.6)
                .frame(width: width).offset(y: capTop + Nano7TextMetrics.capTopToBoxTop(size: sizes.0))
            Text(sub).nano7Text(bold: false, size: sizes.1, color: Color(white: 129 / 255))
                .lineLimit(1).minimumScaleFactor(0.6)
                .frame(width: width).offset(y: capTop + sizes.0 + 4 + Nano7TextMetrics.capTopToBoxTop(size: sizes.1))
        }
        .offset(x: x)
    }

    private func worldHands(zone: TimeZone, centre: CGPoint, large: Bool) -> some View {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zone
        let a = PlayerClockHands.angles(date, calendar: cal)
        return ZStack(alignment: .topLeading) {
            if large {
                hand(1004, angle: a.hour, size: CGSize(width: 26, height: 142), pivot: CGPoint(x: 13, y: 112), centre: centre)
                hand(1005, angle: a.minute, size: CGSize(width: 22, height: 143), pivot: CGPoint(x: 11, y: 112), centre: centre)
                hand(1006, angle: a.second, size: CGSize(width: 22, height: 142), pivot: CGPoint(x: 11, y: 112), centre: centre)
                N7Image(index: 1007).offset(x: centre.x - 3, y: centre.y - 3)
            } else {
                hand(1009, angle: a.hour, size: CGSize(width: 10, height: 63), pivot: CGPoint(x: 5, y: 49), centre: centre)
                hand(1010, angle: a.minute, size: CGSize(width: 10, height: 63), pivot: CGPoint(x: 5, y: 49), centre: centre)
                hand(1011, angle: a.second, size: CGSize(width: 10, height: 63), pivot: CGPoint(x: 5, y: 49), centre: centre)
                N7Image(index: 1012).offset(x: centre.x - 2, y: centre.y - 2)
            }
        }
    }
}

/// World clock cities: time zone ids grouped under the firmware's regions
/// (0x0dad0c22–0x0dad0c29), names in Traditional Chinese where the firmware has the city.
enum Nano7WorldCities {
    struct Region: Hashable {
        let key: UInt32
        let english: String
    }

    static let regions: [Region] = [
        Region(key: 0x0dad_0c22, english: "Africa"), Region(key: 0x0dad_0c23, english: "Asia"),
        Region(key: 0x0dad_0c24, english: "Atlantic"), Region(key: 0x0dad_0c25, english: "Australia"),
        Region(key: 0x0dad_0c26, english: "Europe"), Region(key: 0x0dad_0c27, english: "North America"),
        Region(key: 0x0dad_0c28, english: "Pacific"), Region(key: 0x0dad_0c29, english: "South America"),
    ]

    private static let southAmerica: Set<String> = [
        "Asuncion", "Bogota", "Caracas", "Cayenne", "Guyana", "La_Paz", "Lima", "Montevideo", "Paramaribo",
        "Santiago", "Sao_Paulo", "Recife", "Manaus", "Fortaleza", "Belem", "Bahia", "Cuiaba", "Campo_Grande",
        "Porto_Velho", "Boa_Vista", "Rio_Branco", "Araguaina", "Maceio", "Noronha", "Santarem", "Eirunepe",
        "Guayaquil", "Punta_Arenas",
    ]

    static func region(of id: String) -> String? {
        let parts = id.split(separator: "/")
        guard parts.count >= 2 else { return nil }
        switch parts[0] {
        case "Africa": return "Africa"
        case "Asia", "Indian": return "Asia"
        case "Atlantic": return "Atlantic"
        case "Australia": return "Australia"
        case "Europe": return "Europe"
        case "Pacific": return "Pacific"
        case "America":
            return parts[1] == "Argentina" || southAmerica.contains(String(parts[1])) ? "South America" : "North America"
        default: return nil
        }
    }

    static func cities(in region: String) -> [String] {
        TimeZone.knownTimeZoneIdentifiers.filter { self.region(of: $0) == region }
            .sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }

    /// "Los Angeles"; the firmware's own name when it has that city (both languages).
    @MainActor static func name(_ id: String) -> String {
        let english = id.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? id
        return localized[english]?[Nano7Assets.shared.language] ?? english
    }

    @MainActor private static let localized: [String: [String: String]] = {
        var out: [String: [String: String]] = [:]
        for row in Nano7Assets.shared.strings.values {
            if let en = row["en"], out[en] == nil { out[en] = row }
        }
        return out
    }()
}

// MARK: - Stopwatch

/// Emulator captures (docs/coldboot-evidence/20261202-mac-stopwatch-*.png): black title
/// bar, grey panel y 28–111, dark panel to 217 with the buttons at y 160, laps below.
struct Nano7StopwatchPage: View {
    let clock: Nano7ClockModel
    let playback: PlayerPlayback

    var body: some View {
        let w = clock.stopwatch
        ZStack(alignment: .topLeading) {
            Color.black
            LinearGradient(colors: [Color(white: 99 / 255), Color(white: 51 / 255)], startPoint: .top, endPoint: .bottom)
                .frame(width: 240, height: 84).offset(y: 28)
            LinearGradient(colors: [Color(white: 17 / 255), Color(white: 25 / 255)], startPoint: .top, endPoint: .bottom)
                .frame(width: 240, height: 106).offset(y: 112)
            Nano7LapRows(laps: w.laps).offset(y: 219)
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !w.isRunning)) { context in
                ZStack(alignment: .topLeading) {
                    // Small: the current lap, right-aligned to 224, cap top 49.
                    Text(PlayerStopwatch.format(w.currentLap(at: context.date)))
                        .nano7Text(bold: true, size: 18, color: Color(white: 0.72), shadow: Color(white: 0, opacity: 0.4))
                        .fixedSize()
                        .frame(width: 224, alignment: .trailing)
                        .offset(y: 49 + Nano7TextMetrics.capTopToBoxTop(size: 18))
                    Nano7BigTime(text: PlayerStopwatch.format(w.elapsed(at: context.date)))
                        .offset(y: 89)
                }
            }
            Nano7DarkTitleBar(title: Nano7Assets.shared.string(0x0dad_119a, "Stopwatch"), playback: playback)
            Nano7FirmwareButton(title: Nano7Assets.shared.string(w.isRunning ? 0x0dad_1196 : 0x0dad_1195, w.isRunning ? "Stop" : "Start"),
                                style: w.isRunning ? .red : .green, width: 107) { clock.stopwatchStartStop() }
                .offset(x: 7, y: 159)
            Nano7FirmwareButton(title: Nano7Assets.shared.string(w.isRunning ? 0x0dad_1197 : 0x0dad_1198, w.isRunning ? "Lap" : "Reset"),
                                style: .grey, width: 108, enabled: w.isRunning || w.canReset) { clock.stopwatchLapReset() }
                .offset(x: 126, y: 159)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }
}

/// The big thin time: Helvetica 60 (cap height 43 as on the capture), white to light grey.
struct Nano7BigTime: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Nano7Assets.shared.font(bold: false, size: 60))
            .foregroundStyle(LinearGradient(colors: [Color(white: 0.98), Color(white: 0.76)], startPoint: .top, endPoint: .bottom))
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 236)
            .offset(x: 2, y: Nano7TextMetrics.capTopToBoxTop(size: 60))
    }
}

/// Lap rows, 43 high: "lap 1" grey on the left, the split right-aligned to 229.
struct Nano7LapRows: View {
    let laps: [PlayerStopwatch.Lap]

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(0..<max(5, laps.count), id: \.self) { i in
                    ZStack(alignment: .topLeading) {
                        LinearGradient(colors: [Color(red: 21 / 255, green: 23 / 255, blue: 24 / 255),
                                                Color(red: 39 / 255, green: 41 / 255, blue: 43 / 255)],
                                       startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.5))
                        Color(red: 73 / 255, green: 75 / 255, blue: 76 / 255).frame(height: 1).offset(y: 42)
                        if i < laps.count {
                            Text(String(format: Nano7Assets.shared.string(0x0dad_1199, "lap %d"), laps[i].number))
                                .nano7Text(bold: true, size: 17, color: Color(white: 0.6))
                                .offset(x: 14, y: 16 + Nano7TextMetrics.capTopToBoxTop(size: 17))
                            Text(PlayerStopwatch.format(laps[i].time))
                                .nano7Text(bold: true, size: 17, color: Color(white: 0.6))
                                .fixedSize()
                                .frame(width: 229, alignment: .trailing)
                                .offset(y: 16 + Nano7TextMetrics.capTopToBoxTop(size: 17))
                        }
                    }
                    .frame(width: 240, height: 43, alignment: .topLeading)
                }
            }
        }
        .scrollIndicators(.hidden)
        .frame(width: 240, height: 213 - 18)
    }
}

/// The black title bar of the Clock pages (emulator: black, white bold title centred,
/// white battery).
struct Nano7DarkTitleBar: View {
    let title: String
    let playback: PlayerPlayback

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.frame(width: 240, height: 27)
            Text(title)
                .nano7Text(bold: true, size: 17, color: .white)
                .lineLimit(1)
                .frame(width: 240)
                .offset(y: 7 + Nano7TextMetrics.capTopToBoxTop(size: 17))
            Nano7PlayStateIcon(playback: playback).offset(x: 184, y: -1)
            Nano7WhiteBattery().offset(x: 209, y: 7)
        }
        .frame(width: 240, height: 27, alignment: .topLeading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(.isHeader)
    }
}

/// A firmware button: 3-slice caps `n7_0154`… (21×46, 10-pixel ends), bold white title.
struct Nano7FirmwareButton: View {
    enum Style {
        case green, red, grey, blue
        var normal: Int { switch self { case .green: 159; case .red: 157; case .grey: 154; case .blue: 156 } }
        var pressed: Int { switch self { case .green: 160; case .red: 158; case .grey: 163; case .blue: 162 } }
    }

    let title: String
    let style: Style
    let width: CGFloat
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(Nano7FirmwareButtonStyle(title: title, style: style, width: width, enabled: enabled))
            .disabled(!enabled)
            .accessibilityLabel(Text(title))
    }
}

private struct Nano7FirmwareButtonStyle: ButtonStyle {
    let title: String
    let style: Nano7FirmwareButton.Style
    let width: CGFloat
    let enabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        let index = configuration.isPressed ? style.pressed : style.normal
        ZStack {
            if let ui = Nano7Assets.shared.image(index) {
                Image(uiImage: ui.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 10, bottom: 0, right: 10),
                                                 resizingMode: .stretch))
                    .resizable(capInsets: EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10), resizingMode: .stretch)
            }
            Text(title)
                .nano7Text(bold: true, size: 19, color: enabled ? .white : Color(white: 0.55),
                           shadow: Color(white: 0, opacity: enabled ? 0.45 : 0))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 8)
        }
        .frame(width: width, height: 46)
        .contentShape(.rect)
    }
}

// MARK: - Timer

/// The timer page (no capture of the original): the firmware's wheel frame (`n7_1016`
/// background, `n7_1031` wheel, `n7_1030` divider, `n7_1033` shading on top) for hours
/// and minutes, "When Timer Ends", then Start; while running, the remaining time in
/// the firmware's grey digits (`n7_1019`…, colon `n7_1029`) with Cancel and Pause.
struct Nano7TimerPage: View {
    let router: Nano7Router
    let clock: Nano7ClockModel
    let playback: PlayerPlayback

    private var t: Nano7SettingsText { Nano7SettingsText(language: Nano7Assets.shared.language) }

    var body: some View {
        let timer = clock.timer
        ZStack(alignment: .topLeading) {
            Color.black
            LinearGradient(colors: [Color(white: 17 / 255), Color(white: 25 / 255)], startPoint: .top, endPoint: .bottom)
                .frame(width: 240, height: 180).offset(y: 252)
            switch timer.phase {
            case .idle:
                Nano7TimerWheels(clock: clock).offset(y: 27)
                whenEnds.offset(y: 262)
                Nano7FirmwareButton(title: Nano7Assets.shared.string(0x0dad_0c3b, "Start"), style: .green, width: 226,
                                    enabled: timer.canStart) { clock.startTimer() }
                    .offset(x: 7, y: 330)
            case .running, .paused:
                remaining.offset(y: 27)
                whenEnds.offset(y: 262).allowsHitTesting(false).opacity(0.6)
                Nano7FirmwareButton(title: Nano7Assets.shared.string(0x0dad_0c3d, "Cancel"), style: .grey, width: 107) {
                    clock.cancelTimer()
                }
                .offset(x: 7, y: 330)
                if case .paused = timer.phase {
                    Nano7FirmwareButton(title: Nano7Assets.shared.string(0x0dad_0c3f, "Resume"), style: .green, width: 108) {
                        clock.resumeTimer()
                    }
                    .offset(x: 126, y: 330)
                } else {
                    Nano7FirmwareButton(title: Nano7Assets.shared.string(0x0dad_0c3e, "Pause"), style: .blue, width: 108) {
                        clock.pauseTimer()
                    }
                    .offset(x: 126, y: 330)
                }
            }
            Nano7DarkTitleBar(title: Nano7Assets.shared.string(0x0dad_0c31, "Timer"), playback: playback)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }

    private var endName: String {
        switch clock.timer.end {
        case .sleep: Nano7Assets.shared.string(0x0dad_0c32, "Sleep iPod")
        case let .sound(s): Nano7Assets.shared.string(s.stringKey, s.rawValue)
        }
    }

    /// "When Timer Ends" with the choice, as a row of the dark panel.
    private var whenEnds: some View {
        Button { router.push(Nano7ClockRoute.timerEnd) } label: {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8).fill(Color(white: 0.16))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(white: 0.32), lineWidth: 1))
                    .frame(width: 226, height: 52)
                Text(Nano7Assets.shared.string(0x0dad_0c33, "When Timer Ends"))
                    .nano7Text(bold: true, size: 17, color: .white)
                    .offset(x: 12, y: 9 + Nano7TextMetrics.capTopToBoxTop(size: 17))
                Text(endName)
                    .nano7Text(bold: false, size: 15, color: Color(white: 0.65))
                    .offset(x: 12, y: 31 + Nano7TextMetrics.capTopToBoxTop(size: 15))
                N7Image(index: 4).offset(x: 206, y: 20)
            }
            .frame(width: 226, height: 52, alignment: .topLeading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(Nano7Assets.shared.string(0x0dad_0c33, "When Timer Ends")), \(endName)"))
        .offset(x: 7)
    }

    private var remaining: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
            let s = PlayerCountdownTimer.format(clock.timer.remaining(at: context.date))
            let indices = s.map { $0 == ":" ? 1029 : 1019 + Int(String($0))! }
            let total = indices.reduce(CGFloat(0)) { $0 + (Nano7Assets.shared.image($1)?.size.width ?? 40) }
            ZStack(alignment: .topLeading) {
                N7Image(index: 1016, width: 240, height: 225)
                HStack(spacing: 0) { ForEach(Array(indices.enumerated()), id: \.offset) { N7Image(index: $0.element) } }
                    .offset(x: (240 - total) / 2, y: 82)
                Text(Nano7Assets.shared.string(0x0dad_0c40, "remaining"))
                    .nano7Text(bold: true, size: 17, color: Color(white: 0.7))
                    .frame(width: 240)
                    .offset(y: 160 + Nano7TextMetrics.capTopToBoxTop(size: 17))
            }
            .frame(width: 240, height: 225, alignment: .topLeading)
        }
    }
}

/// Hours and minutes wheels in the firmware frame (inferred arrangement).
struct Nano7TimerWheels: View {
    let clock: Nano7ClockModel
    @State private var hours: Int?
    @State private var minutes: Int?

    private let row: CGFloat = 40

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 1016, width: 240, height: 225)
            N7Image(index: 1031).offset(x: 16, y: 16)
            wheel(count: 24, selection: $hours, unit: hours == 1 ? 0x0dad_0c37 : 0x0dad_0c36, unitFallback: "hours")
                .offset(x: 16, y: 16)
            wheel(count: 60, selection: $minutes, unit: minutes == 1 ? 0x0dad_0c39 : 0x0dad_0c38, unitFallback: "mins")
                .offset(x: 124, y: 16)
            N7Image(index: 1030).offset(x: 116, y: 16)
            N7Image(index: 1033).allowsHitTesting(false)
        }
        .frame(width: 240, height: 225, alignment: .topLeading)
        .onAppear {
            hours = clock.timer.hours
            minutes = clock.timer.minutes
        }
        .onChange(of: hours) { commit() }
        .onChange(of: minutes) { commit() }
    }

    private func commit() {
        guard let hours, let minutes else { return }
        clock.timer.set(hours: hours, minutes: minutes)
    }

    private func wheel(count: Int, selection: Binding<Int?>, unit: UInt32, unitFallback: String) -> some View {
        ZStack(alignment: .topLeading) {
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { v in
                        Text("\(v)")
                            .nano7Text(bold: true, size: 24, color: .white, shadow: Color(white: 0, opacity: 0.5))
                            .frame(width: 44, height: row, alignment: .trailing)
                            .frame(width: 100, alignment: .leading)
                            .id(v)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: selection, anchor: .center)
            .contentMargins(.vertical, (209 - row) / 2, for: .scrollContent)
            .scrollIndicators(.hidden)
            .frame(width: 100, height: 209)
            Text(Nano7Assets.shared.string(unit, unitFallback))
                .nano7Text(bold: true, size: 15, color: .white, shadow: Color(white: 0, opacity: 0.5))
                .offset(x: 50, y: 104 - 2 + Nano7TextMetrics.capTopToBoxTop(size: 15))
                .allowsHitTesting(false)
        }
        .frame(width: 100, height: 209, alignment: .topLeading)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(Nano7Assets.shared.string(unit, unitFallback)))
        .accessibilityValue(Text("\(selection.wrappedValue ?? 0)"))
        .accessibilityAdjustableAction { direction in
            let v = selection.wrappedValue ?? 0
            switch direction {
            case .increment: selection.wrappedValue = min(count - 1, v + 1)
            case .decrement: selection.wrappedValue = max(0, v - 1)
            @unknown default: break
            }
        }
    }
}

/// "When Timer Ends": Sleep iPod, then the alert sounds; tap one (it plays), then
/// Set (guide: "Tap an alert sound, then tap Set").
struct Nano7TimerEndScreen: View {
    let router: Nano7Router
    let clock: Nano7ClockModel
    let playback: PlayerPlayback
    @State private var choice: PlayerTimerEnd?

    var body: some View {
        let current = choice ?? clock.timer.end
        ZStack(alignment: .topLeading) {
            Nano7GroupedScreen(title: Nano7Assets.shared.string(0x0dad_0c3a, "When Timer Ends"), playback: playback) {
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: Nano7Assets.shared.string(0x0dad_0c32, "Sleep iPod"),
                                            accessory: current == .sleep ? .checkmark : .none),
                     { clock.stopPreview(); choice = .sleep }),
                ], router: router)
                Nano7Group(rows: PlayerAlertSound.listed.map { s in
                    (Nano7GroupedRowContent(title: Nano7Assets.shared.string(s.stringKey, s.rawValue),
                                            accessory: current == .sound(s) ? .checkmark : .none),
                     { choice = .sound(s); clock.preview(s) })
                }, router: router)
                Color.clear.frame(height: 60)
            }
            Nano7ButtonBar(cancel: { clock.stopPreview(); router.back() }, set: {
                clock.stopPreview()
                if let choice { clock.timer.end = choice }
                router.back()
            })
            .offset(y: 432 - 60)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
        .onDisappear { clock.stopPreview() }
    }
}

/// Cancel and Set at the bottom (firmware 0x0dad0b52, 0x0dad0b53; layout inferred).
struct Nano7ButtonBar: View {
    let cancel: () -> Void
    let set: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(white: 0.35, opacity: 0.95), Color(white: 0.12, opacity: 0.95)],
                           startPoint: .top, endPoint: .bottom)
            Nano7FirmwareButton(title: Nano7Assets.shared.string(0x0dad_0b52, "Cancel"), style: .grey, width: 107, action: cancel)
                .offset(x: 7, y: 7)
            Nano7FirmwareButton(title: Nano7Assets.shared.string(0x0dad_0b53, "Set"), style: .blue, width: 108, action: set)
                .offset(x: 126, y: 7)
        }
        .frame(width: 240, height: 60, alignment: .topLeading)
    }
}

/// The nano's message box (same drawing as the swipe hint), e.g. "Timer Done" / OK.
struct Nano7MessageBox: View {
    let message: String
    let button: String
    let action: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.35)
            box.offset(x: 8, y: 151)
        }
        .frame(width: 240, height: 432, alignment: .topLeading)
    }

    private var box: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .circular)
        return ZStack(alignment: .topLeading) {
            shape.fill(Color(red: 72 / 255, green: 85 / 255, blue: 117 / 255))
            LinearGradient(colors: [Color(red: 157 / 255, green: 164 / 255, blue: 181 / 255),
                                    Color(red: 103 / 255, green: 113 / 255, blue: 140 / 255)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 22)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7))
                .padding(.horizontal, 2)
                .offset(y: 2)
            shape.strokeBorder(Color(red: 218 / 255, green: 220 / 255, blue: 226 / 255), lineWidth: 2)
            Text(message)
                .nano7Text(bold: true, size: 18, color: .white, shadow: Color(white: 0, opacity: 0.5))
                .multilineTextAlignment(.center)
                .frame(width: 225)
                .offset(y: 28)
            Button(action: action) { EmptyView() }
                .buttonStyle(Nano7HintButtonStyle(title: button))
                .accessibilityLabel(Text(button))
                .offset(x: 10, y: 73)
        }
        .frame(width: 225, height: 129)
        .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
    }
}
