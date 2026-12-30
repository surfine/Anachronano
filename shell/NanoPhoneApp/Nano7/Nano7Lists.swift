import NanoOnWatchCore
import QuartzCore
import SwiftUI

// List pieces shared by the nano 7 screens: the pressed-row colours, the grouped
// (Settings) list and the one-time swipe hint. Measurements: Core `Nano7GroupedList`,
// `Nano7Selection`, docs/NANO7-PHONE-SKIN.md "階段 B".

extension Color {
    init(n7 c: (r: Int, g: Int, b: Int)) {
        self.init(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }
}

/// The selected-row fill: light line, 56-pixel blue gradient, dark line (emulator capture).
struct Nano7SelectionFill: View {
    var body: some View {
        VStack(spacing: 0) {
            Color(n7: Nano7Selection.topLine).frame(height: 1)
            LinearGradient(colors: [Color(n7: Nano7Selection.top), Color(n7: Nano7Selection.bottom)],
                           startPoint: .top, endPoint: .bottom)
            Color(n7: Nano7Selection.bottomLine).frame(height: 1)
        }
    }
}

/// Whether a pressed row may show its selection (false while a swipe back moves the
/// screen), and the tap gate itself.
struct Nano7SwipeActiveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var nano7SwipeActive: Bool {
        get { self[Nano7SwipeActiveKey.self] }
        set { self[Nano7SwipeActiveKey.self] = newValue }
    }
}

/// The Settings background: vertical pinstripes, 7-pixel period (measured).
struct Nano7Pinstripes: View {
    var body: some View {
        Canvas { ctx, size in
            for x in 0..<Int(ceil(size.width)) {
                let c = Nano7GroupedList.pinstripe[x % 7]
                ctx.fill(Path(CGRect(x: Double(x), y: 0, width: 1, height: size.height)),
                         with: .color(Color(red: Double(c.0) / 255, green: Double(c.1) / 255, blue: Double(c.2) / 255)))
            }
        }
    }
}

/// One row of a grouped list, as in the original's Settings: bold 19 title at x 17,
/// optional grey subtitle, firmware chevron `n7_0003` (white `n7_0004` when selected) or
/// checkmark `n7_0109` (white `n7_0110`), or centred title (button rows like
/// "Reset Settings").
struct Nano7GroupedRowContent {
    enum Accessory: Equatable { case chevron, checkmark, none, toggle(Bool) }
    var title: String
    var subtitle: String?
    var accessory: Accessory = .chevron
    var centred = false
    var enabled = true
}

extension Nano7GroupedRowContent {
    /// VoiceOver's words for the row (user guide ch.11: each item is read by its
    /// name; the firmware's own words are the row's title and subtitle).
    var accessibilityLabel: String {
        if let subtitle, !subtitle.isEmpty { return "\(title), \(subtitle)" }
        return title
    }

    /// A switch row reads its state as the firmware's On / Off (0x0dad110b / 0x0dad110a).
    var accessibilityValue: String {
        guard case let .toggle(on) = accessory else { return "" }
        return on ? Nano7Assets.shared.string(0x0dad_110b, "On") : Nano7Assets.shared.string(0x0dad_110a, "Off")
    }

    var accessibilityTraits: AccessibilityTraits {
        accessory == .checkmark ? .isSelected : []
    }
}

/// A group: white rounded box, grey border, rows separated by 216-grey lines. Each row
/// is a button; `action` nil makes a row that only shows a value.
struct Nano7Group: View {
    let rows: [(content: Nano7GroupedRowContent, action: (() -> Void)?)]
    let router: Nano7Router

    var body: some View {
        let r = Nano7GroupedList.cornerRadius
        let shape = RoundedRectangle(cornerRadius: r, style: .circular)
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                let position: Nano7RowPosition = rows.count == 1 ? .single : i == 0 ? .top : i == rows.count - 1 ? .bottom : .middle
                Nano7GroupedRow(content: row.content, position: position, router: router, action: row.action)
            }
        }
        .frame(width: Nano7GroupedList.groupWidth - 2)
        .background(Color.white, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color(white: Nano7GroupedList.borderGray), lineWidth: 1).padding(-1))
        .frame(width: 240)
    }
}

enum Nano7RowPosition { case single, top, middle, bottom }

private struct Nano7GroupedRow: View {
    let content: Nano7GroupedRowContent
    let position: Nano7RowPosition
    let router: Nano7Router
    let action: (() -> Void)?

    var body: some View {
        // Emulator (Settings, General group): the first row has 56 pixels inside the
        // group's border, every other row a 216 line and 57 pixels.
        let height = Nano7GroupedRowLabel.contentHeight(position)
        Group {
            if let action, content.enabled {
                Button { router.tapRow(action) } label: { EmptyView() }
                    .buttonStyle(Nano7GroupedRowStyle(content: content, position: position))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(content.accessibilityLabel))
                    .accessibilityValue(Text(content.accessibilityValue))
                    .accessibilityAddTraits(content.accessibilityTraits)
            } else {
                Nano7GroupedRowLabel(content: content, position: position, selected: false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(content.accessibilityLabel))
                    .accessibilityValue(Text(content.accessibilityValue))
                    .accessibilityAddTraits(content.accessibilityTraits)
            }
        }
        .frame(height: height + (position == .top || position == .single ? 0 : 1))
    }
}

private struct Nano7GroupedRowStyle: ButtonStyle {
    let content: Nano7GroupedRowContent
    let position: Nano7RowPosition
    @Environment(\.nano7SwipeActive) private var swiping

    func makeBody(configuration: Configuration) -> some View {
        var pressed = configuration.isPressed
        #if DEBUG
        // `-nano7PressedRow "Display"`: that row drawn held down, for screenshots.
        if UserDefaults.standard.string(forKey: "nano7PressedRow") == content.title { pressed = true }
        #endif
        return Nano7GroupedRowLabel(content: content, position: position,
                                    selected: Nano7TapGate.showsSelection(isPressed: pressed, swiping: swiping))
            .contentShape(.rect)
    }
}

extension Nano7TapGate {
    static func showsSelection(isPressed: Bool, swiping: Bool) -> Bool {
        var g = Nano7TapGate()
        if swiping { g.swipeBegan() }
        return g.showsSelection(isPressed: isPressed)
    }
}

struct Nano7GroupedRowLabel: View {
    let content: Nano7GroupedRowContent
    let position: Nano7RowPosition
    let selected: Bool

    var body: some View {
        let hasLine = position == .middle || position == .bottom
        VStack(spacing: 0) {
            if hasLine {
                Color(white: PlayerListMetrics.separatorGray).frame(height: 1)
            }
            ZStack(alignment: .topLeading) {
                if selected { Nano7SelectionFill().padding(.top, hasLine ? -1 : 0) } else { Color.white }
                label
                accessory
            }
            .frame(height: Self.contentHeight(position), alignment: .topLeading)
            .clipped()
        }
        .opacity(content.enabled ? 1 : 0.4)
    }

    static func contentHeight(_ position: Nano7RowPosition) -> Double {
        position == .top || position == .single ? Nano7GroupedList.rowHeight - 2 : Nano7GroupedList.rowHeight - 1
    }

    @ViewBuilder
    private var label: some View {
        let x = Nano7GroupedList.textX - Nano7GroupedList.groupX - 1
        let ink: Color = selected ? .white : .black
        if content.centred {
            Text(content.title)
                .nano7Text(bold: true, size: 19, color: ink)
                .lineLimit(1)
                .frame(width: Nano7GroupedList.groupWidth - 2)
                .offset(y: 20 + Nano7TextMetrics.capTopToBoxTop(size: 19) - 1)
        } else if let subtitle = content.subtitle {
            // Measured on "Bluetooth / Off": cap tops 9 and 33 below the row's line.
            Text(content.title)
                .nano7Text(bold: true, size: 19, color: ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 190, alignment: .leading)
                .offset(x: x, y: 9 + Nano7TextMetrics.capTopToBoxTop(size: 19) - 1)
            Text(subtitle)
                .nano7Text(bold: false, size: 17, color: selected ? .white : Color(white: 0.5))
                .lineLimit(1)
                .frame(width: 190, alignment: .leading)
                .offset(x: x, y: 33 + Nano7TextMetrics.capTopToBoxTop(size: 17) - 1)
        } else {
            // "General": cap top 20 below the row's line.
            Text(content.title)
                .nano7Text(bold: true, size: 19, color: ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: 190, alignment: .leading)
                .offset(x: x, y: 20 + Nano7TextMetrics.capTopToBoxTop(size: 19) - 1)
        }
    }

    @ViewBuilder
    private var accessory: some View {
        // Chevron at x 221, 22 below the row's line (both groups measured).
        let x = 221 - Nano7GroupedList.groupX - 1
        switch content.accessory {
        case .chevron:
            N7Image(index: selected ? 4 : 3).offset(x: x, y: 21)
        case .checkmark:
            N7Image(index: selected ? 110 : 109).offset(x: x - 6, y: 21)
        case let .toggle(on):
            // Emulator: window at screen x 172, 11 below the row's line (Core `Nano7ToggleSlider`).
            Nano7Switch(on: on).offset(x: Nano7ToggleSlider.rowX - Nano7GroupedList.groupX - 1,
                                       y: Nano7ToggleSlider.rowY)
        case .none:
            EmptyView()
        }
    }
}

/// A grouped screen: title bar, pinstripes, groups with optional short headers.
struct Nano7GroupedScreen<Content: View>: View {
    let title: String
    let playback: PlayerPlayback
    @ViewBuilder let content: () -> Content
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        VStack(spacing: 0) {
            // Guide: "Go to the top of a list: Tap the status bar at the top of the screen."
            Nano7TitleBar(title: title, playback: playback)
                .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
            ScrollView {
                VStack(spacing: Nano7GroupedList.groupGap) {
                    content()
                }
                .padding(.top, Nano7GroupedList.topMargin)
                .padding(.bottom, Nano7GroupedList.groupGap)
                .frame(width: 240)
            }
            .scrollPosition($scroll)
            .scrollIndicators(.automatic)
            .background(Nano7Pinstripes())
        }
    }
}

/// A group header in the iOS grouped-list style the nano's lists come from: short text,
/// grey-blue with a white shadow. The original's first Settings screen has no header;
/// this one only names the iPhone group.
struct Nano7GroupHeader: View {
    let text: String

    var body: some View {
        Text(text)
            .nano7Text(bold: true, size: 17, color: Color(red: 0.30, green: 0.34, blue: 0.42), shadow: .white)
            .frame(width: 240 - 2 * Nano7GroupedList.textX, alignment: .leading)
            .frame(width: 240)
            .padding(.top, 2)
            .padding(.bottom, -4)
    }
}

// MARK: - The one-time hint

/// "Swipe to the right to go back." over the first app opened, until Dismiss
/// (emulator capture: box x 8–232, y 151–279 on the 432 screen; body (72,85,117),
/// glossy top, "Dismiss" button y 224–263). Drawn, no firmware bitmap matched it.
struct Nano7SwipeHintView: View {
    let canvasHeight: Double
    let dismiss: () -> Void

    var body: some View {
        let top = (canvasHeight - 432) / 2 + 151
        ZStack(alignment: .topLeading) {
            Color.clear.contentShape(.rect)
            box.offset(x: 8, y: top)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
    }

    private var box: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .circular)
        return ZStack(alignment: .topLeading) {
            shape.fill(Color(red: 72 / 255, green: 85 / 255, blue: 117 / 255))
            // The gloss: lighter band over the top 24 rows, fading down.
            LinearGradient(colors: [Color(red: 157 / 255, green: 164 / 255, blue: 181 / 255),
                                    Color(red: 103 / 255, green: 113 / 255, blue: 140 / 255)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 22)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 7, topTrailingRadius: 7))
                .padding(.horizontal, 2)
                .offset(y: 2)
            shape.strokeBorder(Color(red: 218 / 255, green: 220 / 255, blue: 226 / 255), lineWidth: 2)
            Text(Nano7Assets.shared.string(0x0dad_0b4c, "Swipe to the right to\ngo back"))
                .nano7Text(bold: false, size: 16, color: .white, shadow: Color(white: 0, opacity: 0.5))
                .multilineTextAlignment(.center)
                .frame(width: 225)
                .offset(y: 22)
            Button(action: dismiss) { EmptyView() }
                .buttonStyle(Nano7HintButtonStyle(title: Nano7Assets.shared.string(0x0dad_0aeb, "Dismiss")))
                .accessibilityLabel(Text(Nano7Assets.shared.string(0x0dad_0aeb, "Dismiss")))
                .offset(x: 10, y: 73)
        }
        .frame(width: 225, height: 129)
        .shadow(color: .black.opacity(0.35), radius: 3, y: 2)
    }
}

struct Nano7HintButtonStyle: ButtonStyle {
    let title: String

    func makeBody(configuration: Configuration) -> some View {
        // Normal: (239,240,243) top line, (203,207,215) → (135,144,167), lower half
        // (81,92,119) → (98,109,140). Pressed: about half as bright (emulator s06).
        let k = configuration.isPressed ? 0.5 : 1.0
        let shape = RoundedRectangle(cornerRadius: 5, style: .circular)
        ZStack {
            VStack(spacing: 0) {
                LinearGradient(colors: [Color(white: 0.8 * k), Color(red: 135 / 255 * k, green: 144 / 255 * k, blue: 167 / 255 * k)],
                               startPoint: .top, endPoint: .bottom)
                LinearGradient(colors: [Color(red: 81 / 255 * k, green: 92 / 255 * k, blue: 119 / 255 * k),
                                        Color(red: 98 / 255 * k, green: 109 / 255 * k, blue: 140 / 255 * k)],
                               startPoint: .top, endPoint: .bottom)
            }
            .clipShape(shape)
            shape.strokeBorder(Color(red: 14 / 255, green: 23 / 255, blue: 47 / 255), lineWidth: 1)
            Text(title)
                .nano7Text(bold: true, size: 17, color: .white, shadow: Color(white: 0, opacity: 0.5))
        }
        .frame(width: 205, height: 40)
        .contentShape(.rect)
    }
}

/// The firmware switch (`TSilverToggleSliderView`; numbers and evidence in Core
/// `Nano7ToggleSlider`): the track `n7_0111` (I/O `n7_0113` in other languages) seen
/// through a 57×33 window, with the caps frame `n7_0117` on top (the knob-left frame
/// `n7_0118` when it rests off). A change slides the track 41 px, linear, 82 ms.
struct Nano7Switch: View {
    let on: Bool
    /// The position drawn; trails `on` while the slide runs.
    @State private var shown: Bool?
    @State private var sliding = false

    var body: some View {
        let pos = shown ?? on
        ZStack(alignment: .topLeading) {
            N7Image(index: Nano7ToggleSlider.trackBitmap(language: Nano7Assets.shared.language))
                .offset(x: Nano7ToggleSlider.trackOffset(on: pos))
            N7Image(index: !pos && !sliding ? 118 : 117)
        }
        .frame(width: Nano7ToggleSlider.windowWidth, height: Nano7ToggleSlider.height, alignment: .topLeading)
        .clipped()
        .onChange(of: on) { _, new in
            sliding = true
            withAnimation(.nano7(Nano7ToggleSlider.slide)) { shown = new } completion: { sliding = false }
        }
        // The switch is drawn inside its row, whose label and On/Off value carry it.
        .accessibilityHidden(true)
    }
}
