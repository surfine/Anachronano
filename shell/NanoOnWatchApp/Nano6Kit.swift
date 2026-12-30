import CoreText
import NanoOnWatchCore
import struct NanoOnWatchCore.MusicTrack
import SwiftUI
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

// The nano 6's own controls, put together from its bitmaps. Positions and font sizes are
// read off the 1:1 pictures in the user guide (docs/NANO6-SCREENS.md, `Nano6Layout`).

enum Nano6Color {
    /// Text of a chosen option, and the selected row's text on the guide's list pages.
    static let blue = Color(hex: 0x3A6EBA)
    /// A row's second line.
    static let grey = Color(hex: 0x808080)
    static let line = Color(hex: 0xE3E3E3)
    /// Headings on the striped pages.
    static let heading = Color(hex: 0x4C566C)
    static let red = Color(hex: 0xB00000)
}

extension Font {
    static func nano(_ size: CGFloat) -> Font { face("Helvetica", size) }
    static func nanoBold(_ size: CGFloat) -> Font { face("Helvetica-Bold", size) }

    /// The nano has one weight of Chinese: beside bold Latin letters it stays regular
    /// (guide figures p.19, p.36).
    private static func face(_ name: String, _ size: CGFloat) -> Font {
        let chinese = UIFontDescriptor(fontAttributes: [.name: "PingFangTC-Regular"])
        return Font(UIFont(descriptor: UIFontDescriptor(fontAttributes: [
            .name: name, UIFontDescriptor.AttributeName(rawValue: kCTFontCascadeListAttribute as String): [chinese],
        ]), size: size))
    }
}

/// A bitmap whose middle stretches: the caps keep their pixels.
struct Nano6Slice: View {
    let name: String
    var side: CGFloat = 0
    var ends: CGFloat = 0
    var tiled = false

    var body: some View {
        if let image = NanoAssetLoader.shared.uiImage(named: name) {
            Image(uiImage: image).resizable(
                capInsets: EdgeInsets(top: ends, leading: side, bottom: ends, trailing: side),
                resizingMode: tiled ? .tile : .stretch
            )
        }
    }
}

extension View {
    /// The view centred on a point of the original 240x240 screen.
    func at(_ x: Double, _ y: Double) -> some View { position(x: x, y: y) }

    /// Black where watchOS writes its time, the nano screen below it.
    func nano6TimeBand() -> some View { modifier(Nano6TimeBand()) }
}

private struct Nano6TimeBand: ViewModifier {
    @Environment(\.nanoCanvas) private var canvas
    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            Color.black.frame(height: canvas.screenTop)
            content.frame(width: 240, height: canvas.screenHeight, alignment: .top)
        }
    }
}

/// One line that fades out at its right end (the lists have no "…").
struct Nano6Line: View {
    let text: String
    let font: Font
    let color: Color
    let width: CGFloat

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .frame(width: width, alignment: .leading)
            .mask(alignment: .leading) {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 20)
                }
                .padding(.vertical, -6)
            }
    }
}

// MARK: Buttons

enum Nano6ButtonLook {
    /// In the strip under the title bar (35 high), and big ones (46 high).
    case bar, barBlue, barRed
    case grey, green, red, blue, orange, fitnessRed
    /// In an alert (41 high).
    case alert

    var height: CGFloat {
        switch self {
        case .bar, .barBlue, .barRed: 35
        case .alert: 41
        default: 46
        }
    }

    fileprivate var side: CGFloat { height == 46 ? 10 : 6 }

    fileprivate func bitmap(pressed: Bool) -> String {
        switch self {
        case .bar: pressed ? "n6_0175" : "n6_0174"
        case .barBlue: pressed ? "n6_0177" : "n6_0176"
        case .barRed: pressed ? "n6_0179" : "n6_0178"
        case .grey: pressed ? "n6_0181" : "n6_0180"
        case .blue: "n6_0182"
        case .red: pressed ? "n6_0184" : "n6_0183"
        case .green: pressed ? "n6_0186" : "n6_0185"
        case .orange: pressed ? "n6_1198" : "n6_1197"
        case .fitnessRed: pressed ? "n6_1200" : "n6_1199"
        case .alert: pressed ? "n6_0205" : "n6_0204"
        }
    }

    fileprivate var font: Font {
        switch self {
        case .bar, .barBlue, .barRed: .nanoBold(15)
        case .alert: .nanoBold(17)
        default: .nanoBold(20)
        }
    }
}

struct Nano6Button: View {
    let title: String
    var look: Nano6ButtonLook = .bar
    let width: CGFloat
    /// Off for what deletes or resets: Double Tap never does that.
    var allowsPress = true
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let button = Button(action: act) { Text(title) }
            .buttonStyle(Style(look: look, width: width, dimmed: !isEnabled))
        if allowsPress { button.nanoTarget(title, press: act) } else { button }
    }

    private func act() {
        guard isEnabled else { return }
        NanoAssetLoader.shared.playSound(named: "VoiceOver_Select.wav")
        action()
    }

    private struct Style: ButtonStyle {
        let look: Nano6ButtonLook
        let width: CGFloat
        let dimmed: Bool

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(look.font)
                .foregroundStyle(dimmed ? Color(hex: 0x5A5A5A) : .white)
                .shadow(color: .black.opacity(dimmed ? 0 : 0.5), radius: 0, y: -1)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.horizontal, 6)
                .frame(width: width, height: look.height)
                .background {
                    Nano6Slice(name: look.bitmap(pressed: configuration.isPressed), side: look.side)
                }
                .contentShape(.rect)
        }
    }
}

/// The strip under the title bar: two buttons, x 4–116 and 124–236.
struct Nano6ButtonBar<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) { content }
            .frame(width: 240, height: Nano6Layout.buttonBar)
            .background { Nano6Slice(name: "n6_0216") }
    }
}

// MARK: Switch and slider

struct Nano6Switch: View {
    let isOn: Bool

    var body: some View {
        // The strip is ON, knob, OFF (91 wide); a 57-wide window shows two of the three.
        NanoImage("n6_0131")
            .frame(width: 91, height: 33)
            .offset(x: isOn ? 0 : -34)
            .frame(width: 57, height: 33, alignment: .leading)
            .clipped()
            .overlay { NanoImage(isOn ? "n6_0140" : "n6_0138").frame(width: 57, height: 33) }
            .animation(.easeInOut(duration: 0.15), value: isOn)
            .accessibilityHidden(true)
    }
}

struct Nano6Slider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var width: CGFloat = 158

    private var fraction: Double { (value - range.lowerBound) / (range.upperBound - range.lowerBound) }

    var body: some View {
        let x = 13.5 + (width - 27) * min(1, max(0, fraction))
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                NanoImage("n6_0144").frame(width: 5, height: 9)
                Nano6Slice(name: "n6_0147").frame(width: max(0, x - 5), height: 9)
                Nano6Slice(name: "n6_0146").frame(width: max(0, width - x - 5), height: 9)
                NanoImage("n6_0143").frame(width: 5, height: 9)
            }
            NanoImage("n6_0148").frame(width: 27, height: 27).offset(x: x - 13.5)
        }
        .frame(width: width, height: 58)
        .contentShape(.rect)
        .nanoKeepsSwipe()
        .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged { drag in
            let f = min(1, max(0, (drag.location.x - 13.5) / (width - 27)))
            value = range.lowerBound + f * (range.upperBound - range.lowerBound)
        })
    }
}

// MARK: Pages

/// The striped page with white cards (the guide's Volume Limit and VoiceOver pages).
struct Nano6Stripes: View {
    var body: some View { Nano6Slice(name: "n6_0110", tiled: true) }
}

struct Nano6Card<Content: View>: View {
    var height: CGFloat = 58
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(width: 230, height: height)
            .background { Nano6Slice(name: "n6_0193", side: 11, ends: 20) }
    }
}

/// Nothing to list: the big grey sign of its kind over the light page.
struct Nano6Empty: View {
    let sign: String
    let title: String
    var detail: String? = nil

    var body: some View {
        VStack(spacing: 8) {
            NanoImage(sign).frame(width: 96, height: detail == nil ? 96 : 72)
            Text(title).font(.nanoBold(18)).foregroundStyle(Color(hex: 0x6E7680))
            if let detail {
                Text(detail).font(.nano(14)).foregroundStyle(Nano6Color.grey)
            }
        }
        .multilineTextAlignment(.center)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Nano6Slice(name: "n6_1169") }
        .accessibilityElement(children: .combine)
    }
}

/// `TInformationalOverlay` and the questions: the dark blue box with its buttons.
struct Nano6Alert<Buttons: View>: View {
    let title: String
    var message: String = ""
    @ViewBuilder let buttons: Buttons

    var body: some View {
        ZStack {
            Nano6Slice(name: "n6_0163")
            VStack(spacing: 2) {
                Text(title).font(.nanoBold(17))
                if !message.isEmpty { Text(message).font(.nano(17)) }
                HStack(spacing: 8) { buttons }.padding(.top, 12)
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 0, y: -1)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.7)
            .padding(EdgeInsets(top: 16, leading: 13, bottom: 23, trailing: 13))
            .frame(width: 228)
            .background {
                VStack(spacing: 0) {
                    Nano6Slice(name: "n6_0165").frame(height: 26)
                    Nano6Slice(name: "n6_0166")
                    HStack(spacing: 0) {
                        NanoImage("n6_0167").frame(width: 14, height: 19)
                        Nano6Slice(name: "n6_0168").frame(height: 19)
                        NanoImage("n6_0169").frame(width: 14, height: 19)
                    }
                }
            }
        }
    }
}

/// Page dots, 7 wide, 13.7 apart.
struct Nano6Dots: View {
    let count: Int
    let page: Int

    var body: some View {
        HStack(spacing: 6.7) {
            ForEach(0..<count, id: \.self) { NanoImage($0 == page ? "n6_1215" : "n6_1216").frame(width: 7, height: 7) }
        }
        .accessibilityHidden(true)
    }
}

// MARK: Rows

enum Nano6RowSign {
    /// A category's 29x29 sign (grey; the white one is the next number).
    case icon(Int)
    /// A 58x58 picture.
    case picture(String)
    case track(MusicTrack?, placeholder: String)
    case photo(PhotoContent)
    case fitness(Int)
}

/// How a whole list looks: the white lists, or the red fitness cards.
enum Nano6ListLook { case white, fitness }

extension EnvironmentValues {
    @Entry var nano6List = Nano6ListLook.white
    /// First and last of a card's rows, for its round corners.
    @Entry var nano6CardEnds: (first: Bool, last: Bool) = (true, true)
}

/// The label as it is, darker under the finger. Unlike `.plain` it does not fade while the
/// swipe back holds the page's buttons.
struct NanoPlainStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
    }
}

/// Rows show pressed as the nano does: blue with white text (red in Fitness).
struct Nano6RowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.environment(\.nano6Pressed, configuration.isPressed)
    }
}

extension EnvironmentValues { @Entry var nano6Pressed = false }

struct Nano6RowBody<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var sign: Nano6RowSign? = nil
    var color: Color? = nil
    var isDimmed = false
    var showsDot = false
    /// Where the text has to end.
    var textEnd = Nano6Layout.textEnd
    @ViewBuilder let trailing: (_ pressed: Bool) -> Trailing
    @Environment(\.nano6Pressed) private var pressed
    @Environment(\.nano6List) private var look
    @Environment(\.nano6CardEnds) private var ends

    private var textX: Double {
        switch sign {
        case nil: look == .fitness ? 17 : Nano6Layout.textX
        case .icon: Nano6Layout.iconTextX
        case .fitness: 54
        default: Nano6Layout.pictureTextX + (showsDot ? 7 : 0)
        }
    }

    var body: some View {
        let hasLine = subtitle?.isEmpty == false
        let main = pressed ? Color.white : color ?? (look == .fitness ? Color(hex: 0x3A3A3A) : .black)
        let titleBase = hasLine ? Nano6Layout.titleBaseline : Nano6Layout.singleBaseline
        ZStack(alignment: .topLeading) {
            background
            signView
            Nano6Line(text: title, font: .nanoBold(19.5), color: main, width: textEnd - textX)
                .alignmentGuide(.top) { $0[.firstTextBaseline] - titleBase }
                .offset(x: textX)
                .opacity(isDimmed ? 0.4 : 1)
            if hasLine, let subtitle {
                Nano6Line(text: subtitle, font: .nano(18), color: pressed ? .white : Nano6Color.grey, width: textEnd - textX)
                    .alignmentGuide(.top) { $0[.firstTextBaseline] - Nano6Layout.subtitleBaseline }
                    .offset(x: textX)
                    .opacity(isDimmed ? 0.4 : 1)
            }
            trailing(pressed)
                .frame(width: 240 - (look == .fitness ? 11 : 5), height: Nano6Layout.row, alignment: .trailing)
        }
        .frame(width: 240, height: Nano6Layout.row)
        .clipped()
        .contentShape(.rect)
    }

    @ViewBuilder private var background: some View {
        switch look {
        case .white:
            Group {
                if pressed { Nano6Slice(name: "n6_0967") } else { Color.white }
            }
            .overlay(alignment: .bottom) { Nano6Color.line.frame(height: 1) }
        case .fitness:
            let shape = UnevenRoundedRectangle(topLeadingRadius: ends.first ? 9 : 0, bottomLeadingRadius: ends.last ? 9 : 0,
                                               bottomTrailingRadius: ends.last ? 9 : 0, topTrailingRadius: ends.first ? 9 : 0)
            shape
                .fill(LinearGradient(colors: pressed ? [Color(hex: 0xE0301E), Color(hex: 0xA00F05)] : [.white, Color(hex: 0xF2F2F2)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(alignment: .bottom) { if !ends.last { Color(hex: 0xDCDCDC).frame(height: 1) } }
                .padding(.horizontal, 5)
        }
    }

    @ViewBuilder private var signView: some View {
        switch sign {
        case nil: EmptyView()
        case let .icon(n):
            NanoImage(String(format: "n6_%04d", pressed ? n + 1 : n)).frame(width: 29, height: 29).offset(x: 8, y: 14.5)
        case let .fitness(n):
            NanoImage(String(format: "n6_%04d", n)).frame(width: 36, height: 36).offset(x: 11, y: 11)
        case let .picture(name): NanoImage(name).frame(width: 58, height: 58)
        case let .track(track, placeholder):
            TrackArtwork(track: track, placeholder: placeholder).frame(width: 58, height: 58).clipped()
        case let .photo(content):
            PhotoContentImage(content: content, thumbnail: true).frame(width: 58, height: 58).clipped()
        }
        if showsDot { NanoImage(pressed ? "n6_0972" : "n6_0973").frame(width: 21, height: 13).offset(x: 51, y: 24) }
    }
}

struct Nano6Chevron: View {
    let pressed: Bool
    @Environment(\.nano6List) private var look
    var body: some View {
        NanoImage(pressed ? "n6_0004" : look == .fitness ? "n6_1173" : "n6_0003").frame(width: 8, height: 13)
    }
}

/// A row with a switch.
struct NanoToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    @Environment(\.nanoCrown) private var crown

    var body: some View {
        Nano6RowBody(title: title, textEnd: 172) { _ in Nano6Switch(isOn: isOn) }
            .onTapGesture {
                crown?.touched()
                NanoAssetLoader.shared.playSound(named: "VoiceOver_Select.wav")
                isOn.toggle()
            }
            .nanoTarget(title) { isOn.toggle() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
            .accessibilityAddTraits(.isToggle)
            .accessibilityValue(Text(isOn ? "1" : "0"))
            .accessibilityAction { isOn.toggle() }
    }
}

/// One of several options; the chosen one is blue with a check mark.
struct SettingsCheckRow: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @Environment(\.nanoCrown) private var crown

    private func select() {
        crown?.touched()
        NanoAssetLoader.shared.playSound(named: "VoiceOver_Select.wav")
        action()
    }

    var body: some View {
        Button(action: select) {
            Nano6RowBody(title: title, color: selected ? Nano6Color.blue : nil) { pressed in
                if selected { NanoImage(pressed ? "n6_0129" : "n6_0128").frame(width: 14, height: 13).padding(.trailing, 4) }
            }
        }
        .buttonStyle(Nano6RowStyle())
        .nanoTarget(title, press: select)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Text without an action.
struct InfoRow: View {
    let label: String
    var value: String? = nil

    var body: some View {
        Nano6RowBody(title: label, subtitle: value, textEnd: 236) { _ in EmptyView() }
            .accessibilityElement(children: .combine)
    }
}

struct SectionHeaderRow: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.nano(17))
            .foregroundStyle(Nano6Color.heading)
            .frame(width: 218, height: 34, alignment: .leading)
            .frame(width: 240)
            .background { Nano6Stripes() }
    }
}

/// A list page: title bar and white rows.
struct Nano6ListPage<Content: View>: View {
    let store: PlayerOSStore
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: title)
            ScrollView { VStack(spacing: 0) { content } }
                .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

/// A striped page with cards.
struct Nano6StripedPage<Content: View>: View {
    let store: PlayerOSStore
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: title)
            content
            Spacer(minLength: 0)
        }
        .nanoScreenFrame(alignment: .top)
        .background { Nano6Stripes() }
    }
}
