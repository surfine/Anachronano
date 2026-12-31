import SwiftUI
#if os(iOS)
import UIKit

/// Going deeper by coming closer: what was tapped grows from its place into
/// the next page's header, faint and cut off by the top of the screen, and the
/// next page's rows come up from the depth. The header is the way back; on a
/// tap it shrinks into the place it came from.
///
/// The flying word and the page that leaves are pictures moved by Core
/// Animation, so they stay smooth while the next page is being built.
@MainActor @Observable
final class ClioZoom {
    static let shared = ClioZoom()

    enum Kind { case word, row, cover }

    /// How a page's rows come in, read by the page as it appears.
    struct Arrival {
        var from: ClioDepthPose
        var to = ClioDepthPose.here
        var animation: Animation
    }

    static let forward: TimeInterval = 29.0 / 60
    static let back: TimeInterval = 19.0 / 60
    static let homeFade: TimeInterval = 14.0 / 60

    private(set) var arrival: Arrival?
    /// The rows in front are a picture now; the page itself waits, unseen.
    private(set) var rowsHidden = false
    /// The header is still on its way.
    private(set) var landing = false
    /// The header came back from in front of the reader.
    private(set) var headerReturns = false
    private(set) var homeShown: Double = 1

    /// The library sets this just before it opens an album.
    @ObservationIgnored var opensCover = false
    @ObservationIgnored private var trail: [Origin] = []
    @ObservationIgnored fileprivate var header: Header?
    /// Going back, where in its list the row stood when it was tapped: what is
    /// in the header shrinks into it, so the list must not have moved.
    @ObservationIgnored private(set) var returnAnchor: UnitPoint?
    /// The cover in the header, as it was in its row.
    @ObservationIgnored fileprivate var coverPicture: UIImage?

    private struct Origin { var kind: Kind; var rect: CGRect?; var row: UnitPoint? }
    fileprivate struct Header { var image: UIImage?; var frame: CGRect; var isCover: Bool; var scroll: CGFloat = 0 }

    // MARK: Going deeper

    func open(in stack: UINavigationController, word: String? = nil, fromHome: Bool,
              _ change: @escaping () -> Void) async {
        let host = Host(over: stack)
        let source = ClioZoomPlace.touched(word: word, cover: opensCover)
        opensCover = false
        let kind: Kind = source.map { $0.size == 0 ? .cover : $0.isBig ? .word : .row } ?? .word
        landing = true
        headerReturns = false

        if let header, !fromHome { host.pass(header) }
        // Big words and covers are simply gone; a list goes past the reader.
        if kind == .row, !fromHome { host.leave(rowsOf: stack, to: .passed, duration: Self.forward, strength: 60) }
        header = nil

        var rect: CGRect?
        if let source {
            if source.size == 0 {
                rect = source.frame
                coverPicture = ClioGiant.picture(of: source.frame, in: stack.view.window)
                host.land(cover: coverPicture, from: source.frame)
            } else {
                let giant = ClioGiant.word(source.text, width: host.bounds.width)
                let start = giant.frame(like: source)
                rect = start
                host.land(giant.image, from: start, to: giant.frame(in: host.bounds, baseline: baseline(in: stack)),
                          opacity: 0.6)
            }
        }
        trail.append(Origin(kind: kind, rect: rect, row: (source?.row?.frame).flatMap { host.anchor(of: $0) }))

        if fromHome { homeShown = 0 } else { rowsHidden = true }
        try? await Task.sleep(for: .milliseconds(20))
        arrival = kind == .cover
            ? Arrival(from: .album, to: .albumHere, animation: settle(Self.forward))
            : Arrival(from: .deep, animation: settle(Self.forward))
        host.swap(stack, change)
        try? await Task.sleep(for: .milliseconds(20))
        rowsHidden = false
        try? await Task.sleep(for: .seconds(Self.forward - 0.02))
        await host.finish { self.landing = false }
        arrival = nil
        if fromHome { homeShown = 1 }
    }

    // MARK: Going back

    func close(in stack: UINavigationController, toHome: Bool, _ change: @escaping () -> Void) async {
        let host = Host(over: stack)
        let origin = trail.popLast()
        if toHome { trail = [] }
        landing = true
        headerReturns = !toHome
        if header?.isCover == true {
            host.leave(rowsOf: stack, from: .albumLeaving, to: .albumSinking, duration: 10.0 / 60, strength: 100)
        } else {
            host.leave(rowsOf: stack, to: .sinking, duration: Self.back, strength: 60)
        }
        if let header { host.shrink(header, to: origin?.rect) }
        header = nil
        rowsHidden = true
        homeShown = 0
        returnAnchor = origin?.row
        try? await Task.sleep(for: .milliseconds(20))
        arrival = switch origin?.kind {
        case .cover: nil
        case .row: Arrival(from: .near, animation: settle(Self.back))
        case .word, nil: Arrival(from: .gone, animation: .linear(duration: Self.back))
        }
        host.swap(stack, change)
        try? await Task.sleep(for: .milliseconds(20))
        landing = false
        rowsHidden = false
        try? await Task.sleep(for: .seconds(Self.back - 0.02))
        if toHome {
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) { homeShown = 0.4 }
            await host.finish {}
            withAnimation(.linear(duration: Self.homeFade)) { homeShown = 1 }
        } else {
            await host.finish {}
        }
        arrival = nil
        returnAnchor = nil
        headerReturns = false
    }

    /// Home came back some other way.
    func forget() {
        trail = []
        header = nil
        homeShown = 1
    }

    private func settle(_ duration: TimeInterval) -> Animation { Animation(ClioSettleCurve(duration: duration)) }

    fileprivate func baseline(in stack: UINavigationController) -> CGFloat {
        ClioGiant.baseline(barBottom: max(stack.navigationBar.convert(stack.navigationBar.bounds, to: nil).maxY,
                                          (stack.view.window?.safeAreaInsets.top ?? 0) + 54))
    }
}

/// The header word as a picture: the same one flies and stays.
@MainActor
struct ClioGiant {
    let image: UIImage
    let ascent: CGFloat
    let size: CGFloat

    /// On the screen the figures come from, the word is 171 high for a width
    /// of 272, starts 35 left of the edge, and is seen at 40%.
    static let em: CGFloat = 171.0 / 272
    static let left: CGFloat = -35.0 / 272
    static let faint: Double = 0.4
    /// The cover: 315 wide, 21 left of the edge, its foot 5 under the baseline.
    static let coverSide: CGFloat = 315.4 / 272
    static let coverLeft: CGFloat = -21.0 / 272
    static let coverFoot: CGFloat = 5.0 / 272

    /// The word stands where ClioPod's own title stands, lower than on the
    /// original, which had no status bar over it.
    static func baseline(barBottom: CGFloat) -> CGFloat { barBottom + ClioLayout.titleBelowBar + 46 }

    private static var memo: [String: ClioGiant] = [:]

    static func font(_ text: String, size: CGFloat) -> UIFont {
        ClioType.registerFonts()
        let name = !ClioType.containsCJK(text) ? ClioType.Weight.regular.interPostScript
            : ClioType.simplifiedInterface ? ClioType.Weight.regular.pingFangSCPostScript
            : ClioType.Weight.regular.cjkPostScript
        return UIFont(name: name, size: size) ?? .systemFont(ofSize: size)
    }

    static func word(_ title: String, width: CGFloat) -> ClioGiant {
        let text = ClioType.containsCJK(title) ? title : title.lowercased()
        let key = "\(text)|\(width)"
        if let made = memo[key] { return made }
        let size = min(width, 460) * em
        let font = font(text, size: size)
        let string = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: UIColor.white, .kern: ClioType.stackTracking(text, size: size),
        ])
        // Most of it runs past the right edge, but it starts out small and
        // whole. A very long name is cut, and drawn a little coarser.
        let wide = min(ceil(string.size().width), width * 5)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = min(format.scale, 5000 / wide)
        let image = UIGraphicsImageRenderer(size: CGSize(width: wide, height: ceil(font.lineHeight)), format: format).image { _ in
            string.draw(at: .zero)
        }
        let made = ClioGiant(image: image, ascent: font.ascender, size: size)
        if memo.count > 6 { memo = [:] }
        memo[key] = made
        return made
    }

    func frame(in page: CGRect, baseline: CGFloat) -> CGRect {
        CGRect(x: min(page.width, 460) * Self.left, y: baseline - ascent, width: image.size.width, height: image.size.height)
    }

    /// The same word at the size and place of the small one on screen.
    func frame(like place: ClioZoomPlace) -> CGRect {
        let scale = place.size / size
        let small = Self.font(place.text, size: place.size)
        return CGRect(x: place.frame.minX, y: place.frame.minY + small.ascender - ascent * scale,
                      width: image.size.width * scale, height: image.size.height * scale)
    }

    static func coverFrame(in page: CGRect, baseline: CGFloat) -> CGRect {
        let width = min(page.width, 460), side = width * coverSide
        return CGRect(x: width * coverLeft, y: baseline + width * coverFoot - side, width: side, height: side)
    }

    static func picture(of frame: CGRect, in window: UIWindow?) -> UIImage? {
        guard let window, frame.width > 1 else { return nil }
        return UIGraphicsImageRenderer(size: frame.size).image { _ in
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: frame.size),
                         cornerRadius: ClioLayout.coverSmallRadius).addClip()
            window.drawHierarchy(in: window.bounds.offsetBy(dx: -frame.minX, dy: -frame.minY), afterScreenUpdates: false)
        }
    }
}

// MARK: The pictures in flight

extension ClioZoom {
    /// Lies over the stack for one change of page.
    @MainActor
    private final class Host: UIView {
        private weak var stack: UINavigationController?

        init(over stack: UINavigationController) {
            self.stack = stack
            super.init(frame: stack.view.bounds)
            isUserInteractionEnabled = false
            accessibilityElementsHidden = true
            clipsToBounds = true
            stack.view.addSubview(self)
        }

        required init?(coder: NSCoder) { fatalError() }

        /// The tapped thing grows into the header.
        func land(_ image: UIImage, from start: CGRect, to end: CGRect, opacity: Double) {
            fly(image, from: start, to: end, opacity: (opacity, ClioGiant.faint), duration: ClioZoom.forward, strength: 60)
        }

        func land(cover image: UIImage?, from start: CGRect) {
            guard let image, let stack else { return }
            let end = ClioGiant.coverFrame(in: bounds, baseline: ClioZoom.shared.baseline(in: stack))
            fly(image, from: start, to: end, opacity: (1, ClioGiant.faint), duration: ClioZoom.forward, strength: 50)
        }

        /// The old header goes on past the reader: 2.4 times as large again.
        func pass(_ header: Header) {
            guard let image = header.image, header.scroll < 200 else { return }
            let unit = bounds.width / ClioDepthPose.width, f = header.frame
            let grow = header.isCover ? 1.62 : 2.43
            let end = CGRect(x: f.minX - (header.isCover ? 60 : 202) * unit,
                             y: f.minY - f.height * (grow - 1) * 0.8 - (header.isCover ? 60 : 182) * unit,
                             width: f.width * grow, height: f.height * grow)
            fly(image, from: f, to: end, opacity: (ClioGiant.faint, 0), duration: ClioZoom.forward, strength: 60)
        }

        /// The header goes back into the place it came from; with none known,
        /// into a small word low at the left, as the original does.
        func shrink(_ header: Header, to place: CGRect?) {
            guard let image = header.image, header.scroll < 200 else { return }
            let unit = bounds.width / ClioDepthPose.width
            let end = place ?? CGRect(x: 0, y: 190 * unit, width: header.frame.width / 6, height: header.frame.height / 6)
            fly(image, from: header.frame, to: end, opacity: (ClioGiant.faint, header.isCover ? 1 : 0.6),
                duration: ClioZoom.back, strength: 50)
        }

        /// The rows of the page in front, as a picture that moves off in depth.
        func leave(rowsOf stack: UINavigationController, from: ClioDepthPose = .here, to: ClioDepthPose,
                   duration: TimeInterval, strength: Double) {
            guard let page = stack.topViewController?.view, let rows = Self.scroll(in: page),
                  let picture = rows.snapshotView(afterScreenUpdates: false) else { return }
            let frame = rows.convert(rows.bounds, to: self)
            picture.frame = frame
            insertSubview(picture, at: 0)
            let size = bounds.size
            move(picture.layer, duration: duration, strength: strength) { t in
                let pose = ClioDepthPose.between(from, to, t)
                let (scale, offset) = pose.place(in: size)
                let center = CGPoint(x: frame.midX * scale + offset.width, y: frame.midY * scale + offset.height)
                return (center, scale, pose.opacity)
            }
        }

        /// The anchor that has `scrollTo` put a row where it is now.
        func anchor(of row: CGRect) -> UnitPoint? {
            guard let page = stack?.topViewController?.view, let list = Self.scroll(in: page) else { return nil }
            let seen = list.convert(list.bounds, to: nil).inset(by: list.adjustedContentInset)
            guard seen.height > row.height + 1 else { return nil }
            return UnitPoint(x: 0.5, y: (row.minY - seen.minY) / (seen.height - row.height))
        }

        /// Changes the page under the pictures. The light behind cross-fades;
        /// everything that moves is up here and stays out of the fade.
        func swap(_ stack: UINavigationController, _ change: () -> Void) {
            if let page = stack.topViewController?.view,
               let under = stack.view.subviews.first(where: { $0 !== self && page.isDescendant(of: $0) }) {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.25
                under.layer.add(fade, forKey: "clio.zoom")
            }
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still, change)
        }

        func finish(_ landed: () -> Void) async {
            landed()
            removeFromSuperview()
        }

        private func fly(_ image: UIImage, from start: CGRect, to end: CGRect, opacity: (Double, Double),
                         duration: TimeInterval, strength: Double) {
            let view = UIImageView(image: image)
            view.frame = CGRect(origin: .zero, size: end.width > start.width ? end.size : start.size)
            let width = view.frame.width
            addSubview(view)
            move(view.layer, duration: duration, strength: strength) { t in
                func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
                return (CGPoint(x: mix(start.midX, end.midX), y: mix(start.midY, end.midY)),
                        mix(start.width, end.width) / width, opacity.0 + (opacity.1 - opacity.0) * t)
            }
        }

        /// Samples the move at 60 points; the last stays.
        private func move(_ layer: CALayer, duration: TimeInterval, strength: Double,
                          _ at: (Double) -> (CGPoint, CGFloat, Double)) {
            let steps = (0...60).map { at(ClioSettleCurve.progress(Double($0) / 60, strength: strength)) }
            func keys(_ path: String, _ values: [Any]) -> CAKeyframeAnimation {
                let animation = CAKeyframeAnimation(keyPath: path)
                animation.values = values
                return animation
            }
            let all = CAAnimationGroup()
            all.animations = [keys("position", steps.map { NSValue(cgPoint: $0.0) }),
                              keys("transform.scale", steps.map(\.1)), keys("opacity", steps.map(\.2))]
            all.duration = duration
            let last = steps[60]
            layer.position = last.0
            layer.setAffineTransform(CGAffineTransform(scaleX: last.1, y: last.1))
            layer.opacity = Float(last.2)
            layer.add(all, forKey: "clio.zoom")
        }

        private static func scroll(in view: UIView) -> UIScrollView? {
            var best: UIScrollView?
            var queue = [view]
            while let next = queue.popLast() {
                if let scroll = next as? UIScrollView {
                    if scroll.bounds.height > best?.bounds.height ?? 0 { best = scroll }
                } else {
                    queue += next.subviews
                }
            }
            return best
        }
    }
}

// MARK: On the pages

/// How far a page is scrolled. Only the header reads it, so scrolling redraws
/// nothing else.
@MainActor @Observable
final class ClioScrolled { var by: CGFloat = 0 }

/// A page's rows coming through depth, and its big header.
struct ClioZoomPage: ViewModifier {
    let title: String
    var cover: AnyView?
    /// How far the rows are scrolled: the header goes up with them.
    let scroll: ClioScrolled
    @Environment(\.clioHeaderBack) private var back
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var arrival: ClioZoom.Arrival?
    @State private var progress: Double?

    private var zooms: Bool { back != nil && ClioPageChange.shared.zooms }

    func body(content: Content) -> some View {
        let zoom = ClioZoom.shared
        // Read once, as the page appears; after that the page keeps its own.
        let now = arrival ?? (progress == nil && zooms ? zoom.arrival : nil)
        content
            .modifier(ClioDepthEffect(progress: progress ?? (now == nil ? 1 : 0),
                                      from: now?.from ?? .here, to: now?.to ?? .here))
            .opacity(zooms && zoom.rowsHidden && progress == 1 ? 0 : 1)
            // Over the rows, clear of the soft edge they pass under. The two
            // never meet: the header leaves with the scrolling.
            .overlay {
                if zooms { ClioGiantHeader(title: title, cover: cover, scroll: scroll) }
            }
            .onAppear {
                guard progress == nil else { return }
                guard let now, !reduceMotion else { progress = 1; return }
                arrival = now
                progress = 0
                withAnimation(now.animation) { progress = 1 }
            }
    }
}

private struct ClioGiantHeader: View {
    let title: String
    let cover: AnyView?
    let scroll: ClioScrolled
    @State private var returned = true

    var body: some View {
        GeometryReader { geo in
            let bar = geo.frame(in: .global)
            let page = CGRect(x: 0, y: 0, width: bar.width, height: bar.height)
            let line = ClioGiant.baseline(barBottom: bar.minY)
            let giant = ClioGiant.word(title, width: bar.width)
            let frame = cover == nil ? giant.frame(in: page, baseline: line) : ClioGiant.coverFrame(in: page, baseline: line)
            Group {
                if let cover {
                    cover
                } else {
                    Image(uiImage: giant.image).resizable()
                }
            }
            .frame(width: frame.width, height: frame.height)
            .scaleEffect(returned ? 1 : 2.43, anchor: UnitPoint(x: 0, y: 0.8))
            .offset(x: returned ? 0 : -202 * bar.width / 272, y: returned ? 0 : -182 * bar.width / 272)
            .opacity(!returned || ClioZoom.shared.landing ? 0 : 1 - min(1, max(0, (scroll.by - 24) / 48)))
            .opacity(ClioPageChange.shared.headerPressed ? 1 : ClioGiant.faint)
            .animation(ClioPageChange.shared.headerPressed ? .linear(duration: 0.01).delay(0.3) : .linear(duration: 0.25),
                       value: ClioPageChange.shared.headerPressed)
            .offset(x: frame.minX, y: frame.minY - bar.minY - scroll.by)
            .onAppear {
                note(giant.image, frame)
                if ClioZoom.shared.headerReturns {
                    returned = false
                    withAnimation(Animation(ClioSettleCurve(duration: ClioZoom.back, strength: 50))) { returned = true }
                }
            }
            .onChange(of: scroll.by) { note(giant.image, frame) }
            .onChange(of: title) { note(giant.image, frame) }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func note(_ image: UIImage, _ frame: CGRect) {
        ClioZoom.shared.header = .init(image: cover == nil ? image : ClioZoom.shared.coverPicture,
                                       frame: frame.offsetBy(dx: 0, dy: -scroll.by),
                                       isCover: cover != nil, scroll: scroll.by)
    }
}

extension View {
    /// The page's rows and header take part in `ClioZoom`.
    func clioZoomPage(title: String, cover: AnyView? = nil, scroll: ClioScrolled = ClioScrolled()) -> some View {
        modifier(ClioZoomPage(title: title, cover: cover, scroll: scroll))
    }
}
#else
/// The Mac and Apple TV pages change in place: no flying word or cover, and
/// the same names every shared page calls.
@MainActor @Observable
final class ClioZoom {
    static let shared = ClioZoom()

    enum Kind { case word, row, cover }

    private(set) var rowsHidden = false
    private(set) var landing = false
    private(set) var headerReturns = false
    private(set) var homeShown: Double = 1

    /// The library sets this just before it opens an album.
    @ObservationIgnored var opensCover = false
    /// Going back, where in its list the row stood when it was tapped.
    @ObservationIgnored private(set) var returnAnchor: UnitPoint?

    /// Home came back some other way.
    func forget() { homeShown = 1 }
}

/// How far a page is scrolled (`ClioPageBar` reads it).
@MainActor @Observable
final class ClioScrolled { var by: CGFloat = 0 }

extension View {
    /// Passthrough: there is no zoom page transition on the Mac or TV.
    func clioZoomPage(title: String, cover: AnyView? = nil, scroll: ClioScrolled = ClioScrolled()) -> some View {
        self
    }
}
#endif
