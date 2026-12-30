import NanoOnWatchCore
import QuartzCore
import SwiftUI
import UIKit

/// A control on the nano screen is being dragged (track position, index list): the swipe
/// back must not take that drag.
///
/// MERGE POINT (Nano7Shell.swift, left alone in this branch): `Nano7Router.swipeChanged`
/// needs `guard !Nano7ControlDrag.isActive else { return }` as its first line. Until
/// then a long rightward drag on the track position control can also start a swipe back
/// (as it could before this branch).
@MainActor
enum Nano7ControlDrag {
    static var isActive = false
}

/// One line of nano text that scrolls to show all of itself after a light right-to-left
/// swipe (Core `PlayerMarquee`). At rest it is truncated like any row title.
struct Nano7MarqueeText: View {
    let text: String
    let bold: Bool
    let size: CGFloat
    let color: Color
    var shadow: Color?
    let width: CGFloat
    var alignment: Alignment = .leading
    /// Bump to start one scroll.
    let trigger: Int
    /// Cut overflowing text at the box edge instead of adding an ellipsis (the nano's
    /// Podcast rows, manual p.20 figure).
    var clips = false
    @State private var textWidth: CGFloat = 0
    /// Width of six spaces in this font (Core `PixoMarquee.gapSpaces`).
    @State private var gap: CGFloat = PixoMarquee.fallbackGapPX
    @State private var offset: CGFloat = 0
    @State private var spaced: CGFloat = 0
    @State private var bare: CGFloat = 0
    @State private var scrolling = false

    var body: some View {
        ZStack(alignment: .leading) {
            if scrolling {
                // The text, the gap, and the text again (Core `PixoMarquee`).
                HStack(spacing: gap) { label.fixedSize(); label.fixedSize() }
                    .fixedSize().offset(x: offset)
            } else if clips {
                label.fixedSize()
            } else {
                label.lineLimit(1)
            }
        }
        .frame(width: width, alignment: scrolling ? .leading : alignment)
        .clipped()
        .background {
            label.fixedSize().hidden()
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { textWidth = $0 }
        }
        .background {
            // "x" + six spaces + "x" minus "xx": the gap, without relying on how trailing
            // spaces are measured.
            HStack(spacing: 0) {
                Text("x" + String(repeating: " ", count: PixoMarquee.gapSpaces) + "x")
                    .nano7Text(bold: bold, size: size, color: color).fixedSize()
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { spaced = $0 }
                Text("xx").nano7Text(bold: bold, size: size, color: color).fixedSize()
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { bare = $0 }
            }
            .hidden()
            .onChange(of: spaced - bare) { _, w in if w > 0 { gap = w } }
        }
        .onChange(of: trigger) { start() }
        #if DEBUG
        .onAppear {
            // `-nano7MarqueeAt 0.5`: every overflowing title drawn half way through its scroll.
            if let f = Double(UserDefaults.standard.string(forKey: "nano7MarqueeAt") ?? "") {
                DispatchQueue.main.async {
                    let travel = PlayerMarquee.travel(textWidth: textWidth, boxWidth: width, gap: gap)
                    guard travel > 0 else { return }
                    scrolling = true
                    offset = -travel * f
                }
            }
        }
        #endif
    }

    private var label: some View {
        Text(text).nano7Text(bold: bold, size: size, color: color, shadow: shadow)
    }

    private func start() {
        let travel = PlayerMarquee.travel(textWidth: textWidth, boxWidth: width, gap: gap)
        guard travel > 0, !scrolling else { return }
        scrolling = true
        offset = 0
        // Linear, one px per frame, 17 ms after the swipe. At the end the copy sits where
        // the text began, so going back to rest shows no jump and needs no pause.
        withAnimation(.linear(duration: PlayerMarquee.duration(travel: travel)).delay(PlayerMarquee.startDelay)) {
            offset = -travel
        } completion: {
            scrolling = false
            offset = 0
        }
    }
}

/// ⏮ / ⏭ on Now Playing: a tap skips (or restarts), touch and hold scans (Core `PlayerScan`).
struct Nano7ScanButton<Label: View>: View {
    let direction: PlayerScan.Direction
    let playback: PlayerPlayback
    let accessibilityLabel: String
    let tap: () -> Void
    @ViewBuilder let label: () -> Label
    @State private var scan: PlayerScan?
    @State private var loop: Task<Void, Never>?

    var body: some View {
        label()
            .brightness(scan != nil ? -0.25 : 0)
            .contentShape(.rect)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard scan == nil else { return }
                        let n = playback.musicNowPlaying
                        let s = PlayerScan(direction: direction, startPosition: n?.elapsed ?? 0,
                                          duration: n?.duration ?? 0, pressedAt: CACurrentMediaTime())
                        scan = s
                        loop = Task { @MainActor in
                            while !Task.isCancelled {
                                try? await Task.sleep(for: .seconds(PlayerScan.tick))
                                guard !Task.isCancelled, s.duration > 0,
                                      let p = s.position(at: CACurrentMediaTime()) else { continue }
                                playback.seek(to: p)
                            }
                        }
                    }
                    .onEnded { _ in
                        loop?.cancel()
                        loop = nil
                        if let s = scan, s.releaseIsTap(at: CACurrentMediaTime()) { tap() }
                        scan = nil
                    }
            )
            .accessibilityElement()
            .accessibilityLabel(accessibilityLabel)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
    }
}

/// The index list down the right edge of a long list, and the large letter shown over
/// the list while a finger is on it (Core `PlayerSectionIndex`). The look (grey 9-point
/// letters, a dark rounded square with a white letter) is inferred: no capture of the
/// original's index list exists.
struct Nano7IndexBar: View {
    static let width: CGFloat = 16
    let height: CGFloat
    @Binding var active: String?
    let onLetter: (String) -> Void

    var body: some View {
        let letters = PlayerSectionIndex.letters
        VStack(spacing: 0) {
            ForEach(letters, id: \.self) { l in
                Text(l)
                    .font(Nano7Assets.shared.font(bold: true, size: 9))
                    .foregroundStyle(Color(white: 0.4))
                    .frame(width: Self.width, height: height / CGFloat(letters.count))
            }
        }
        .frame(width: Self.width, height: height)
        .background(Capsule().fill(Color.black.opacity(active == nil ? 0 : 0.15)))
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    Nano7ControlDrag.isActive = true
                    let l = PlayerSectionIndex.letter(atY: v.location.y, height: height)
                    guard l != active else { return }
                    active = l
                    onLetter(l)
                }
                .onEnded { _ in
                    Nano7ControlDrag.isActive = false
                    active = nil
                }
        )
        .accessibilityHidden(true)
    }
}

/// The large letter over the list while the index is touched.
struct Nano7IndexLetter: View {
    let letter: String

    var body: some View {
        Text(letter)
            .font(Nano7Assets.shared.font(bold: true, size: 56))
            .foregroundStyle(.white)
            .frame(width: 84, height: 84)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.black.opacity(0.6)))
            .allowsHitTesting(false)
    }
}

/// A light right-to-left swipe on a list row (Core `PlayerMarquee.isLightSwipe`), as a
/// UIKit pan that runs alongside the list's own scrolling. A SwiftUI `DragGesture` on a
/// row inside a `ScrollView` stops the list from scrolling (seen on iOS 27).
struct Nano7LightSwipe: UIGestureRecognizerRepresentable {
    /// The move qualified as a light swipe (the row must not open on this touch).
    let began: () -> Void
    /// The finger lifted after a light swipe.
    let ended: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var qualified = false
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let r = UIPanGestureRecognizer()
        r.delegate = context.coordinator
        r.cancelsTouchesInView = false
        return r
    }

    func handleUIGestureRecognizerAction(_ r: UIPanGestureRecognizer, context: Context) {
        let t = r.translation(in: r.view)
        let c = context.coordinator
        switch r.state {
        case .changed:
            if !c.qualified, PlayerMarquee.isLightSwipe(dx: t.x, dy: t.y) {
                c.qualified = true
                began()
            }
        case .ended:
            if c.qualified { ended() }
            c.qualified = false
        case .cancelled, .failed:
            c.qualified = false
        default:
            break
        }
    }
}
