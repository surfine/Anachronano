import NanoOnWatchCore
import SwiftUI

// MARK: - Corner glass (the only place Liquid Glass appears)

/// Glyphs and words on corner glass take the label colour, like system glass
/// buttons: dark on light glass, light on dark glass. Liquid Glass switches
/// its own appearance over bright or dark content, and Reduce Transparency
/// and Increase Contrast turn it into a solid surface; the label colour stays
/// readable in every case, where a fixed white does not.
struct ClioGlassGlyph: ViewModifier {
    func body(content: Content) -> some View {
        // Color.primary is the label colour itself. The hierarchical `.primary`
        // would take the parent's white instead (Now Playing, the mini player).
        content.foregroundStyle(Color.primary)
    }
}

extension View {
    func clioGlassGlyph() -> some View { modifier(ClioGlassGlyph()) }
}

// MARK: - Buoys (12-20 I1, I2, I4)

/// The two sizes of buoy: every control that floats over content is a 44 pt
/// circle; the main action of a screen (play) is one size up.
enum ClioBuoySize {
    case regular, primary
    var side: CGFloat { self == .regular ? ClioLayout.cornerControlSize : 56 }
}

/// When a buoy shows its word beside the glyph.
enum ClioBuoyReveal {
    /// Only while held (and for VoiceOver).
    case onHold
    /// Also for a moment the first time it appears in a launch, and whenever
    /// its word changes (a state change: "tagged", "paused").
    case onFirstAppear
    /// Always: the glyph alone would not say what it does (allow, a count).
    case always
}

/// A buoy under the finger sinks a little and the glass brightens; let go,
/// it rises back to rest without overshooting. Nothing in ClioPod bounces:
/// a press is answered firmly, and the spring can be interrupted mid-way.
struct ClioBuoyPress: ButtonStyle {
    var onPress: ((Bool) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1)
            .brightness(configuration.isPressed ? 0.08 : 0)
            .animation(configuration.isPressed ? .spring(duration: 0.16, bounce: 0)
                                               : .spring(duration: 0.3, bounce: 0),
                       value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, now in onPress?(now) }
    }
}

/// Words a buoy has already shown once since launch (`ClioBuoyReveal.onFirstAppear`).
@MainActor private enum ClioBuoyMemory {
    static var shown: Set<String> = []
}

/// The one floating control: a circle of glass. When it needs to say what it
/// does it stretches into a capsule with its word, like a drop drawn out, and
/// pulls back into a circle. Hold it to read the word without pressing it.
struct ClioBuoy: View {
    let systemName: String?
    let label: String
    var size: ClioBuoySize = .regular
    var reveal: ClioBuoyReveal = .onHold
    var primaryAction = false
    /// Apple TV: this control's place in the remote's focus.
    var focusID: String? = nil
    var action: () -> Void

    @State private var expanded = false
    @State private var swallow = false
    @State private var collapse: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    private var word: String { ClioType.containsCJK(label) ? label : label.lowercased() }
    private var open: Bool { reveal == .always || systemName == nil || expanded }

    /// Optical centering for asymmetric SF Symbols whose visual mass sits off
    /// the geometric bounding-box centre (protruding arrows, lids, triangles).
    private func opticalOffset(for symbol: String) -> CGSize {
        switch symbol {
        case "square.and.arrow.down", "square.and.arrow.up":
            CGSize(width: 0, height: -2)
        case "trash", "trash.fill":
            CGSize(width: 0, height: -1)
        case "play.fill":
            open ? .zero : CGSize(width: 1, height: 0)
        case "gobackward.15", "arrow.counterclockwise":
            CGSize(width: 0, height: -0.5)
        case "heart", "heart.fill":
            CGSize(width: 0, height: 0.5)
        default:
            .zero
        }
    }

    var body: some View {
        Button {
            // A hold that showed the word is a look, not a press.
            if swallow { swallow = false; return }
            action()
        } label: {
            HStack(alignment: .center, spacing: 6) {
                if let systemName {
                    let glyphOffset = opticalOffset(for: systemName)
                    Image(systemName: systemName)
                        .font(open
                              ? .system(size: 15, weight: .medium)
                              : (size == .primary ? ClioType.icon.weight(.semibold) : ClioType.icon))
                        .offset(glyphOffset)
                        .contentTransition(.symbolEffect(.replace))
                }
                if open {
                    Text(word)
                        .font(ClioType.secondary15())
                        .lineLimit(1)
                        .fixedSize()
                        .clioTransition(.opacity.combined(with: .scale(scale: 0.6, anchor: .leading)))
                }
            }
            .clioGlassGlyph()
            .padding(.leading, open ? (systemName == nil ? 16 : 14) : 0)
            .padding(.trailing, open ? 16 : 0)
            // Closed it is exactly as wide as it is tall, so the capsule is a
            // circle; open it grows sideways from that circle.
            .frame(width: open ? nil : size.side, height: size.side)
            .frame(minWidth: size.side)
            .contentShape(.capsule)
            .glassEffect(.regular, in: .capsule)
        }
        .environment(\.colorScheme, .dark)
        .buttonStyle(ClioBuoyPress(onPress: { down in if down { swallow = false } }))
        #if os(iOS)
        .hoverEffect(.lift)
        #endif
        #if os(tvOS)
        .modifier(ClioTVRowFocus(id: focusID, binding: tvRowFocus))
        .overlay {
            if let focusID, tvFocusedID == focusID {
                Capsule().strokeBorder(.white.opacity(0.9), lineWidth: 3)
            }
        }
        #endif
        .handGestureShortcutIfAvailable(primaryAction)
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in
            guard systemName != nil, reveal != .always else { return }
            swallow = true
            show(for: 1.6)
        })
        .animation(reduceMotion ? ClioMotion.reduced : .spring(duration: 0.4, bounce: 0), value: open)
        .onAppear {
            guard reveal == .onFirstAppear, systemName != nil, !ClioBuoyMemory.shown.contains(label) else { return }
            ClioBuoyMemory.shown.insert(label)
            show(for: 2.4, after: 0.5)
        }
        .onChange(of: label) { _, _ in
            if reveal == .onFirstAppear { show(for: 1.8) }
        }
        .accessibilityLabel(Text(label))
        // UI tests check every buoy: closed, as wide as it is tall.
        .accessibilityIdentifier("clio.buoy")
    }

    private func show(for seconds: Double, after delay: Double = 0) {
        collapse?.cancel()
        collapse = Task { @MainActor in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            expanded = true
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            expanded = false
        }
    }
}

extension View {
    /// Double Tap on Apple Watch; nothing on iPhone.
    @ViewBuilder
    func handGestureShortcutIfAvailable(_ enabled: Bool) -> some View {
        #if os(watchOS)
        self.handGestureShortcut(.primaryAction, isEnabled: enabled)
        #else
        self
        #endif
    }
}

/// Icon-only buoy (kept for existing call sites).
struct ClioGlassIconButton: View {
    let systemName: String
    let label: String
    var reveal: ClioBuoyReveal = .onHold
    /// Apple TV: this control's place in the remote's focus.
    var focusID: String? = nil
    var action: () -> Void

    var body: some View {
        ClioBuoy(systemName: systemName, label: label, reveal: reveal, focusID: focusID, action: action)
    }
}

/// A buoy whose word shows the first time and on every change; with no
/// glyph it always shows its word.
struct ClioGlassCapsuleButton: View {
    let systemName: String?
    let title: String
    var keepsTitle = false
    /// Apple TV: this control's place in the remote's focus.
    var focusID: String? = nil
    var action: () -> Void

    var body: some View {
        ClioBuoy(systemName: systemName, label: title,
                 reveal: keepsTitle ? .always : .onFirstAppear, focusID: focusID, action: action)
    }
}

/// Previous, Play/Pause, Next as three separate buoys along the bottom, as on
/// Apple Watch: previous in the bottom-left corner, play in the middle and one
/// size up, next in the bottom-right corner (12-20 I2).
struct ClioGlassTransport: View {
    let isPlaying: Bool
    var primaryAction: Bool = false
    var onPrevious: () -> Void
    var onPlayPause: () -> Void
    var onNext: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(alignment: .center, spacing: 0) {
                ClioBuoy(systemName: "backward.fill", label: String(localized: "Previous"), action: onPrevious)
                Spacer(minLength: 8)
                ClioBuoy(systemName: isPlaying ? "pause.fill" : "play.fill",
                         label: isPlaying ? String(localized: "Pause") : String(localized: "Play"),
                         size: .primary, primaryAction: primaryAction, action: onPlayPause)
                Spacer(minLength: 8)
                ClioBuoy(systemName: "forward.fill", label: String(localized: "Next"), action: onNext)
            }
        }
    }
}

/// An action inside the content (not floating): a word with an underline, as
/// iOS draws text buttons with Button Shapes on (12-20 I9). Big menu words and
/// pivot titles are navigation and are not underlined.
struct ClioFilledButton: View {
    let title: String
    var systemName: String? = nil
    /// Apple TV: this button's place in the remote's focus. Without one it
    /// keeps the plain press style, and the remote's focus on it is not drawn.
    var focusID: String? = nil
    var action: () -> Void

    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemName {
                    Image(systemName: systemName).font(ClioType.smallIcon)
                }
                Text(ClioType.containsCJK(title) ? title : title.lowercased())
                    .font(ClioType.body17())
                    .underline(true, color: .white.opacity(0.55))
                    .lineLimit(1)
            }
            .clioOnLight(.focus)
            // The system's focus plate is light: the word on it is ink.
            .environment(\.clioOnFocusPlate, focusID != nil && tvFocusedID == focusID)
            .frame(minHeight: 44)
            .contentShape(.rect)
        }
        .modifier(ClioTVPressStyle(hasFocus: focusID != nil))
        .modifier(ClioTVRowFocus(id: focusID, binding: tvRowFocus))
        .accessibilityLabel(Text(title))
    }
}

extension EnvironmentValues {
    /// True while the finger is down on the enclosing `ClioPressWord` button.
    @Entry var clioPressed = false
}

/// Big words: under the finger the word comes up to full white and shrinks a
/// little toward its leading edge; on release it springs back.
struct ClioPressWord: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ClioTilt(pressed: configuration.isPressed, fade: false) {
            configuration.label
                .environment(\.clioPressed, configuration.isPressed)
        }
    }
}

struct ClioPressFade: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ClioTilt(pressed: configuration.isPressed, fade: true) {
            configuration.label
        }
    }
}

extension View {
    /// Apple TV: the focus cue there is the system's own focus effect (the
    /// lift and the glow), so the row keeps the system button style. A custom
    /// style paints over it. The phone and the Mac keep the Metro press.
    @ViewBuilder func clioPressFadeStyle() -> some View {
        #if os(tvOS)
        self
        #else
        buttonStyle(ClioPressFade())
        #endif
    }

    /// The same for the big words.
    @ViewBuilder func clioPressWordStyle() -> some View {
        #if os(tvOS)
        self
        #else
        buttonStyle(ClioPressWord())
        #endif
    }

    /// Apple TV: the system's own button style, so the remote's focus draws
    /// the system's plate and lift. The plain style paints no plate of its
    /// own, and the phone and the Mac keep it.
    @ViewBuilder func clioPlainStyle() -> some View {
        #if os(tvOS)
        self
        #else
        buttonStyle(.plain)
        #endif
    }

    /// Apple TV: the row takes the remote's focus, and the word on the
    /// system's light plate turns to ink.
    func clioTVFocusRow(_ id: String, _ binding: FocusState<String?>.Binding?,
                        _ focusedID: String?) -> some View {
        self
            .modifier(ClioTVRowFocus(id: id, binding: binding))
            .environment(\.clioOnFocusPlate, focusedID == id)
    }
}

/// Apple TV: a control with a place in the remote's focus keeps the system's
/// own style, so the system draws its plate and lift. One without a place
/// keeps the plain press style, and the remote's focus on it is not drawn.
struct ClioTVPressStyle: ViewModifier {
    let hasFocus: Bool

    func body(content: Content) -> some View {
        #if os(tvOS)
        if hasFocus { content } else { content.buttonStyle(ClioPressFade()) }
        #else
        content.buttonStyle(ClioPressFade())
        #endif
    }
}

/// Metro's tilt, the press feedback of every row, word and tile: the item
/// leans away from the finger, as if pressed at that point, and sinks a
/// little. After Windows Phone's TiltEffect (Peter Torr, "Tilt effect for
/// Windows Phone controls"): the lean follows where the finger landed, and a
/// wide row leans less sideways so it does not swing. The item itself has no
/// gesture: the touch point comes from `ClioTouchPoint`, which watches the
/// window without taking part in touch handling. Reduce Motion: no tilt,
/// only the fade or the brighter word.
struct ClioTilt<Content: View>: View {
    let pressed: Bool
    let fade: Bool
    @ViewBuilder let content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var frame: CGRect = .zero
    @State private var lean = ClioLean.none

    var body: some View {
        content()
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
            .rotation3DEffect(.degrees(pressed ? lean.angle : 0), axis: (x: lean.x, y: lean.y, z: 0),
                              perspective: 0.5)
            .scaleEffect(pressed && !reduceMotion ? 0.975 : 1)
            .opacity(fade && pressed ? 0.7 : 1)
            .animation(pressed ? ClioMotion.snappy.speed(2) : ClioMotion.snappy, value: pressed)
            .onChange(of: pressed) { _, now in
                guard now, !reduceMotion else { return }
                lean = ClioLean(touch: ClioTouchPoint.lastDown, in: frame)
            }
    }
}

/// Rotation that pushes the touched point away from the viewer.
struct ClioLean: Equatable {
    var angle: Double
    var x: CGFloat
    var y: CGFloat

    static let none = ClioLean(angle: 0, x: 0, y: 1)
    /// Largest lean, in degrees, at the item's edge.
    static let maxAngle = 9.0

    init(angle: Double, x: CGFloat, y: CGFloat) {
        self.angle = angle
        self.x = x
        self.y = y
    }

    init(touch: CGPoint?, in frame: CGRect) {
        guard let touch, frame.width > 1, frame.height > 1, frame.insetBy(dx: -24, dy: -24).contains(touch) else {
            self = .none
            return
        }
        // -1…1 from the centre; a wide row's sideways lean is scaled down.
        let nx = max(-1, min(1, (touch.x - frame.midX) / (frame.width / 2))) * min(1, 160 / frame.width)
        let ny = max(-1, min(1, (touch.y - frame.midY) / (frame.height / 2)))
        let length = min(1, (nx * nx + ny * ny).squareRoot())
        guard length > 0.05 else {
            self = .none
            return
        }
        self.init(angle: Self.maxAngle * length, x: -ny / length, y: nx / length)
    }
}

/// Where the last finger came down, in window coordinates. Read by `ClioTilt`.
@MainActor
enum ClioTouchPoint {
    static var lastDown: CGPoint?
    /// The size of the window `lastDown` is measured in.
    static var windowSize: CGSize?
}

#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Notes where each touch lands and fails at once, so it never delays,
/// cancels or claims a touch: buttons, scrolling and the return swipe see
/// the touch exactly as without it.
final class ClioTouchWatcher: UIGestureRecognizer {
    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first {
            ClioTouchPoint.lastDown = touch.location(in: nil)
            ClioTouchPoint.windowSize = touch.window?.bounds.size
        }
        state = .failed
    }
}

/// Put once at the root: adds the watcher to the window.
struct ClioTouchWatcherInstaller: UIViewRepresentable {
    final class Host: UIView {
        /// One watcher for the app, however often the root view is rebuilt.
        private static let watcher = ClioTouchWatcher(target: nil, action: nil)
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { ClioWindowLight.shared.window = window }
            guard let window, Self.watcher.view !== window else { return }
            window.addGestureRecognizer(Self.watcher)
        }
    }

    func makeUIView(context: Context) -> Host {
        let view = Host()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: Host, context: Context) {}
}
#endif

// MARK: - Words and icons on the light

struct ClioLiveDot: View {
    var size: CGFloat = 6
    var body: some View {
        Circle()
            .fill(ClioColor.iceBlue)
            .frame(width: size, height: size)
            .shadow(color: ClioColor.iceBlue.opacity(0.6), radius: 4)
            .accessibilityHidden(true)
    }
}

/// Small text toggle inside the content (shuffle, repeat, lyrics), underlined
/// as an action: active is full white, inactive is glow.
/// The frame, 8 pt wider on each side: a short word's touch target.
nonisolated struct ClioWideHitShape: Shape {
    func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: -8, dy: 0)) }
}

struct ClioTextToggle: View {
    let title: String
    var active: Bool = false
    /// Names that are not ClioPod's words (a device: "AirPods Pro") keep their case.
    var keepsCase: Bool = false
    /// Apple TV: this control's place in the remote's focus.
    var focusID: String? = nil
    var action: () -> Void

    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    var body: some View {
        Button(action: action) {
            Text(keepsCase || ClioType.containsCJK(title) ? title : title.lowercased())
                .font(ClioType.secondary15())
                // An action in the content carries an underline (12-20 I9);
                // on, it is full white with a solid line, off it is glow.
                .underline(true, color: .white.opacity(active ? 0.9 : 0.4))
                .clioOnLight(active ? .focus : .glow)
                // The system's focus plate is light: the word on it is ink.
                .environment(\.clioOnFocusPlate, focusID != nil && tvFocusedID == focusID)
                // A short word ("pass") takes only its own width in the row;
                // its touch area reaches 8 pt past each side, into the gap.
                .frame(minHeight: 44)
                .contentShape(ClioWideHitShape())
        }
        .modifier(ClioTVPressStyle(hasFocus: focusID != nil))
        .modifier(ClioTVRowFocus(id: focusID, binding: tvRowFocus))
        .accessibilityAddTraits(active ? [.isSelected, .isButton] : .isButton)
    }
}

// MARK: - Lists

/// A square cover loaded from the web, cropped to fill. The seeded stand-in
/// shows while it loads and when it cannot load, so a row never jumps.
struct ClioURLCover: View {
    let url: URL
    let seed: String
    var cornerRadius: CGFloat = ClioLayout.coverSmallRadius
    /// A station logo, not a cover: drawn whole (never cropped) on a plate of
    /// its own background colour, so wide and transparent logos sit in the
    /// square instead of spilling out of it.
    var logo = false

    @State private var loaded: ClioRemoteImage?

    var body: some View {
        // The square is set first; the picture only fills it, so a wide
        // picture can never push the frame out.
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let loaded {
                    picture(loaded).transition(.opacity)
                } else {
                    ClioCoverView(seed: seed, cornerRadius: cornerRadius)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .accessibilityHidden(true)
            .task(id: url) {
                let image = await ClioRemoteImages.shared.image(for: url)
                withAnimation(ClioMotion.snappy) { loaded = image }
            }
    }

    @ViewBuilder
    private func picture(_ loaded: ClioRemoteImage) -> some View {
        if logo {
            ZStack {
                if let plate = loaded.plate {
                    plate
                } else {
                    ClioCoverView(seed: seed, cornerRadius: 0)
                }
                Image(clioImage: loaded.image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .padding(loaded.plate == nil ? 6 : 3)
            }
        } else {
            Image(clioImage: loaded.image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        }
    }
}

/// A picture fetched for a cover slot, with the colour of its corner when
/// that corner is opaque (the logo's own background).
struct ClioRemoteImage {
    let image: ClioImage
    let plate: Color?
}

/// Fetches and keeps cover and logo pictures. Pictures under 48 px a side
/// (site favicons) come back as nil, so the slot keeps its seeded cover
/// instead of showing a blown-up blur.
@MainActor
final class ClioRemoteImages {
    static let shared = ClioRemoteImages()
    private let cache = NSCache<NSURL, Box>()
    private var missing: Set<URL> = []

    private final class Box {
        let value: ClioRemoteImage
        init(_ value: ClioRemoteImage) { self.value = value }
    }

    func image(for url: URL) async -> ClioRemoteImage? {
        if let box = cache.object(forKey: url as NSURL) { return box.value }
        if missing.contains(url) { return nil }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
              let image = ClioImage(data: data),
              let cg = image.clioCGImage, min(cg.width, cg.height) >= 48 else {
            missing.insert(url)
            return nil
        }
        let result = ClioRemoteImage(image: image, plate: Self.cornerColor(cg))
        cache.setObject(Box(result), forKey: url as NSURL)
        return result
    }

    /// The top-left pixel, if it is opaque.
    private static func cornerColor(_ cg: CGImage) -> Color? {
        var pixel: [UInt8] = [0, 0, 0, 0]
        let drawn = pixel.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            // Draw the image so that its top-left pixel lands on the 1×1 canvas.
            context.draw(cg, in: CGRect(x: 0, y: -CGFloat(cg.height - 1), width: CGFloat(cg.width), height: CGFloat(cg.height)))
            return true
        }
        guard drawn, pixel[3] > 240 else { return nil }
        return Color(red: Double(pixel[0]) / 255, green: Double(pixel[1]) / 255, blue: Double(pixel[2]) / 255)
    }
}

extension View {
    /// Apply inside the button label so text, whitespace and accessories
    /// share one hit region, even with a custom press style.
    func clioRowTarget() -> some View {
        frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(.interaction, .rect)
    }
}

/// A list row: 22 pt medium main line, 14 pt regular secondary line, optional
/// 40 pt square cover with 6 pt corners, optional trailing glow value. No
/// divider, no card, no background.
struct ClioListRow: View {
    let title: String
    var subtitle: String? = nil
    var secondSubtitle: String? = nil
    var trailing: String? = nil
    /// The trailing word is what a tap does ("search"), not a fact: underlined
    /// like every action in the content (12-20 I9).
    var trailingIsAction = false
    var coverSeed: String? = nil
    /// A real cover (drawn by the caller); takes the place of the seeded stand-in.
    var cover: AnyView? = nil
    /// A cover on the web (podcast show art); the seeded stand-in shows until
    /// it loads, and stays if it cannot.
    var coverURL: URL? = nil
    /// `coverURL` is a station logo (drawn whole on its own colour).
    var coverIsLogo = false
    var leading: String? = nil
    /// The row belongs to a classical album or work page: titles in the serif
    /// face. Mixed lists (library, search, recently played) leave it false.
    var classical = false
    /// Apple TV: this row's place in the remote's focus.
    var focusID: String? = nil
    /// Mac: a single click selects the row without playing it. Nil runs the
    /// touch action, as a click on the phone does.
    var onSelect: (() -> Void)? = nil
    /// Mac: the row the keyboard is on. The plate says so, so the pointer and
    /// the keyboard never disagree about where one is.
    var isSelected = false
    var action: () -> Void

    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID
    #if os(macOS)
    @State private var hovered = false
    #endif

    /// Mac and TV rows take the design's fixed heights (the Mac 46, a track
    /// 32; the TV 94, a track 76); the phone keeps its padding.
    private var fixedHeight: CGFloat? {
        #if os(tvOS)
        leading != nil ? 76 : 94
        #elseif os(macOS)
        leading != nil ? 32 : 46
        #else
        nil
        #endif
    }

    private var coverSide: CGFloat {
        #if os(tvOS)
        70
        #elseif os(macOS)
        34
        #else
        44
        #endif
    }

    private var rowSpacing: CGFloat {
        #if os(tvOS)
        24
        #elseif os(macOS)
        10
        #else
        12
        #endif
    }

    private var leadingWidth: CGFloat {
        #if os(tvOS)
        40
        #elseif os(macOS)
        16
        #else
        26
        #endif
    }

    private var titleFont: Font {
        #if os(iOS)
        ClioType.row22(title, classical: classical)
        #else
        leading != nil ? ClioType.pageTrackTitle(title, classical: classical)
                       : ClioType.pageRow(title, classical: classical)
        #endif
    }

    private var rowBody: some View {
        HStack(alignment: .center, spacing: rowSpacing) {
            if let leading {
                Text(leading)
                    .font(ClioType.pageNote())
                    .clioOnLight(.glow)
                    .monospacedDigit()
                    .frame(minWidth: leadingWidth, alignment: .leading)
            }
            if let cover {
                cover
                    .frame(width: coverSide, height: coverSide)
                    .clioZoomCover()
            } else if let coverURL {
                ClioURLCover(url: coverURL, seed: coverSeed ?? coverURL.absoluteString,
                             cornerRadius: ClioLayout.coverSmallRadius, logo: coverIsLogo)
                    .frame(width: coverSide, height: coverSide)
            } else if let coverSeed {
                ClioCoverView(seed: coverSeed, cornerRadius: ClioLayout.coverSmallRadius)
                    .frame(width: coverSide, height: coverSide)
                    .clioZoomCover()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(titleFont)
                    .clioOnLight(.focus)
                    .multilineTextAlignment(.leading)
                    .lineLimit(fixedHeight == nil ? 2 : 1)
                    .clioZoomSource(title, size: 22, relativeTo: .title3)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(ClioType.pageSecondary(subtitle, classical: classical))
                        .clioOnLight(.secondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(1)
                }
                if let secondSubtitle, !secondSubtitle.isEmpty {
                    Text(secondSubtitle)
                        .font(ClioType.pageNote(secondSubtitle, classical: classical))
                        .clioOnLight(.glow)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing)
                    .font(ClioType.pageTrailing())
                    .underline(trailingIsAction, color: .white.opacity(0.4))
                    .clioOnLight(.glow)
                    .monospacedDigit()
                    .lineLimit(1)
            }
        }
        #if os(iOS)
        .padding(.vertical, 8)
        .clioRowTarget()
        #else
        .frame(height: fixedHeight, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        #endif
    }

    var body: some View {
        #if os(macOS)
        rowBody
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.white.opacity(0.13))
                        .padding(.horizontal, -10)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(.white.opacity(0.34), lineWidth: 1)
                                .padding(.horizontal, -10)
                        )
                        .transition(.opacity)
                } else if hovered {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.white.opacity(0.07))
                        .padding(.horizontal, -10)
                        .transition(.opacity)
                }
            }
            .onHover { hovered = $0 }
            .onTapGesture(count: 2) { action() }
            .onTapGesture { (onSelect ?? action)() }
            .accessibilityElement(children: .combine)
            .accessibilityLabel([title, subtitle].compactMap { $0 }.joined(separator: ", "))
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        #else
        Button(action: action) {
            rowBody
                .environment(\.clioOnFocusPlate, focusID != nil && tvFocusedID == focusID)
        }
            .clioPressFadeStyle()
            .clioZoomRow()
            .modifier(ClioTVRowFocus(id: focusID, binding: tvRowFocus))
            .accessibilityElement(children: .combine)
            .accessibilityLabel([title, subtitle].compactMap { $0 }.joined(separator: ", "))
        #endif
    }
}

/// Settings row: no group box and no separator. Item name is white, the current
/// value is glow; a switch is the system Liquid Glass switch tinted ice blue.
struct ClioSettingsRow: View {
    let title: String
    var subtitle: String? = nil
    var trailing: String? = nil
    var toggle: Binding<Bool>? = nil
    /// The row leaves ClioPod (a web or iCloud link): an outward arrow, not the
    /// chevron that means "one level deeper".
    var external: Bool = false
    /// Set for one of several options: the chosen one has a checkmark.
    var selected: Bool? = nil
    /// Apple TV: this row's place in the remote's focus.
    var focusID: String? = nil
    var action: (() -> Void)? = nil

    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    /// Zune's settings: a large name, its value on the line below. A row with
    /// its own description keeps the value on the right.
    private var valueBelow: String? {
        guard subtitle?.isEmpty ?? true, toggle == nil, let trailing, !trailing.isEmpty else { return nil }
        return trailing
    }

    var body: some View {
        let label = HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(ClioType.row22(title))
                    .clioOnLight(.focus)
                    .multilineTextAlignment(.leading)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(ClioType.secondary15(subtitle))
                        .clioOnLight(.secondary)
                        .multilineTextAlignment(.leading)
                } else if let valueBelow {
                    Text(valueBelow)
                        .font(ClioType.secondary15(valueBelow))
                        .clioOnLight(.secondary)
                        .multilineTextAlignment(.leading)
                }
            }
            Spacer(minLength: 8)
            if toggle == nil, valueBelow == nil, let trailing, !trailing.isEmpty {
                Text(trailing)
                    .font(ClioType.secondary15(trailing))
                    .clioOnLight(.glow)
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 11)
        .environment(\.clioOnFocusPlate, focusID != nil && tvFocusedID == focusID)

        if let toggle {
            Toggle(isOn: toggle) {
                label.clioRowTarget()
                    .onTapGesture { toggle.wrappedValue.toggle() }
                    .accessibilityHidden(true)
            }
            .toggleStyle(.switch)
            .tint(ClioColor.iceBlue)
            .accessibilityLabel(Text(title))
            #if os(tvOS)
            .modifier(ClioTVRowFocus(id: focusID, binding: tvRowFocus))
            #endif
        } else if let action {
            Button(action: action) {
                HStack(spacing: 12) {
                    label
                    Image(systemName: selected != nil ? "checkmark" : external ? "arrow.up.right" : "chevron.right")
                        .font(ClioType.smallIcon)
                        .clioOnLight(selected != nil ? .focus : .glow)
                        .opacity(selected == false ? 0 : 1)
                        .accessibilityHidden(true)
                }
                .clioRowTarget()
            }
            .clioPressFadeStyle()
            #if os(tvOS)
            .modifier(ClioTVRowFocus(id: focusID, binding: tvRowFocus))
            #endif
            .accessibilityAddTraits(external ? [.isButton, .isLink] : .isButton)
            .accessibilityAddTraits(selected == true ? .isSelected : [])
        } else {
            // Inside a Link: the same arrow as a row that opens one itself.
            HStack(spacing: 12) {
                label
                if external {
                    Image(systemName: "arrow.up.right")
                        .font(ClioType.smallIcon)
                        .clioOnLight(.glow)
                        .accessibilityHidden(true)
                }
            }
            .clioRowTarget()
        }
    }
}

/// The 2 pt line shared by progress and volume: translucent white track, white
/// fill and a 12 pt white thumb, so both read as sliders (HIG: a slider has a
/// track and a thumb). The 20 pt frame is the drag band; the line sits in its
/// middle.
struct ClioProgressBar: View {
    let fraction: Double
    var showsThumb: Bool = true
    var isDragging: Bool = false

    static let thumbSize: CGFloat = 12
    static let dragThumbSize: CGFloat = 20

    var body: some View {
        GeometryReader { geo in
            let raw = fraction.isFinite ? fraction : 0
            let f = min(1, max(0, raw))
            let w = max(1, geo.size.width)
            // Dragged past an end, the thumb may go a few points further.
            let over = (raw - f) * w
            let thumb = isDragging ? Self.dragThumbSize : Self.thumbSize
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.32)).frame(height: 2)
                Capsule().fill(Color.white).frame(width: max(0, w * f), height: 2)
                if showsThumb {
                    Circle().fill(Color.white)
                        .frame(width: thumb, height: thumb)
                        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                        .offset(x: min(max(0, w * f - thumb / 2), w - thumb) + over)
                }
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
        .frame(height: 20)
        .animation(ClioMotion.snappy, value: isDragging)
        .accessibilityHidden(true)
    }
}

/// The one search field: a capsule with the magnifying glass, the field and a
/// cross. Music, podcasts, lyrics and transcripts all search in it.
struct ClioFieldShell<Field: View>: View {
    /// The magnifying glass; not for a field that only takes a name.
    var searches = true
    /// Shows the cross; nil while there is nothing to clear.
    var onClear: (() -> Void)?
    @ViewBuilder let field: () -> Field

    var body: some View {
        HStack(spacing: 10) {
            if searches {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
                    .accessibilityHidden(true)
            }
            field()
                .frame(maxWidth: .infinity)
            if let onClear {
                Button(action: onClear) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.trailing, -14)
                .accessibilityLabel(Text(String(localized: "Clear")))
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .background(.white.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.75))
    }
}

/// A field on the light for a page of its own.
struct ClioInputField: View {
    let placeholder: String
    @Binding var text: String
    var searches = true
    var onSubmit: (() -> Void)? = nil

    var body: some View {
        ClioFieldShell(searches: searches, onClear: text.isEmpty ? nil : { text = "" }) {
            TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(.white.opacity(0.55)))
                .font(ClioType.body17())
                #if !os(macOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .submitLabel(searches ? .search : .done)
                .onSubmit { onSubmit?() }
                .clioOnLight(.focus)
                .tint(.white)
        }
    }
}

/// A sheet page: the system sheet is already glass, so controls inside it are
/// filled and never use `.glassEffect`. The dark appearance keeps white text
/// readable on the system material.
struct ClioSheetPage<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    let closeTitle: String
    let onClose: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(ClioType.largeRow30(title))
                            .clioOnLight(.focus)
                            .lineLimit(1)
                        if let subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(ClioType.note13())
                                .clioOnLight(.glow)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    // The sheet's own buoy, as system sheets close with a glass checkmark.
                    ClioBuoy(systemName: "checkmark", label: closeTitle, action: onClose)
                }
                content()
            }
            .padding(20)
        }
        .scrollIndicators(.hidden)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }
}
