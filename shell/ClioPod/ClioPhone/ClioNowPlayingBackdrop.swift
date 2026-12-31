import AVFoundation
import MusicKit
import NanoOnWatchCore
import SwiftUI

// MARK: - Volume keys

/// Watches the system volume while Now Playing is on screen, so the volume bar
/// can take the progress bar's place for a moment when a volume key is pressed.
///
/// iOS reports volume changes only to an active audio session. While ClioPod's
/// own audio is not playing, the session is activated with `mixWithOthers`, which
/// never stops another app's playback, and put back as it was on `stop()`. ClioPod never sets the volume;
/// the keys keep working exactly as usual.
@MainActor @Observable
final class ClioVolumeWatch {
#if os(iOS)
    /// The volume bar shows until this time.
    private(set) var revealUntil = Date.distantPast
    private(set) var volume: Double = Double(AVAudioSession.sharedInstance().outputVolume)

    static let hold: TimeInterval = 1.5

    @ObservationIgnored private var observation: NSKeyValueObservation?
    @ObservationIgnored private var restore: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?
    @ObservationIgnored private var activated = false
    @ObservationIgnored private var hide: Task<Void, Never>?

    var revealed: Bool { Date() < revealUntil }

    func start(ownAudioPlaying: Bool) {
        guard observation == nil else { return }
        let session = AVAudioSession.sharedInstance()
        if !ownAudioPlaying {
            if session.category != .playback || !session.categoryOptions.contains(.mixWithOthers) {
                restore = (session.category, session.mode, session.categoryOptions)
                try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            activated = (try? session.setActive(true)) != nil
        }
        volume = Double(session.outputVolume)
        observation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            Task { @MainActor in self?.changed(to: Double(value)) }
        }
    }

    func stop(ownAudioPlaying: Bool) {
        observation?.invalidate()
        observation = nil
        hide?.cancel()
        revealUntil = .distantPast
        guard !ownAudioPlaying else { restore = nil; activated = false; return }
        let session = AVAudioSession.sharedInstance()
        // Deactivate first, then restore. Restoring a category that does not
        // mix while the session is still active interrupts the Music app for
        // a moment: the dip users heard each time Now Playing closed. The
        // session only ever mixed, so nobody needs to be told to resume.
        if activated {
            try? session.setActive(false)
        }
        if let (category, mode, options) = restore {
            try? session.setCategory(category, mode: mode, options: options)
        }
        restore = nil
        activated = false
    }

    private func changed(to value: Double) {
        guard abs(value - volume) > 0.0005 else { return }
        volume = value
        revealUntil = Date().addingTimeInterval(Self.hold)
        hide?.cancel()
        hide = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.hold))
            guard !Task.isCancelled, let self else { return }
            self.revealUntil = .distantPast
        }
    }
#else
    /// The Mac and Apple TV have no system volume a touch can set.
    private(set) var volume: Double = 0
    var revealed: Bool { false }
    func start(ownAudioPlaying: Bool) {}
    func stop(ownAudioPlaying: Bool) {}
#endif
}

/// The volume bar shown in the progress bar's place, on the same line: the
/// same width, height, track and thumb, so the two read as one control that
/// shows one of two things (12-20 J2). What tells them apart is the row
/// under the line: the times give way to a speaker at each end, where the
/// times were. Dragging it changes the system volume.
struct ClioRevealedVolumeBar: View {
    let volume: Double

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                #if targetEnvironment(simulator)
                ClioProgressBar(fraction: volume)
                #else
                ClioSystemVolumeView()
                #endif
            }
            .frame(height: ClioLayout.lineTouch)
            HStack {
                Image(systemName: "speaker.fill")
                Spacer()
                Image(systemName: "speaker.wave.3.fill")
            }
            .font(ClioType.note13())
            .imageScale(.small)
            .clioOnLight(.glow)
            .padding(.top, ClioLayout.lineLabelGap)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(String(localized: "Volume")))
    }
}

// MARK: - Backdrop

/// The art behind Now Playing, and behind the home screen while a song
/// plays (`home`). With a cover (song cover, podcast show art, station logo),
/// the same cover fills the screen, blurred, the way Zune HD set the artist
/// behind its Now Playing; the sharp cover is the card in front. Without
/// one, ClioPod's light.
///
/// The light lives with the music (docs/cliopod/ambient-light.html): the
/// blurred cover drifts and breathes in scale (1.00–1.06) over a minute or
/// more, twice as slowly for a classical work, with a few faint dots in
/// front; a synced lyric line brightens it by 6%; pausing eases it to a stop
/// over 0.9 s and resuming eases it back over 0.6 s; a new song's cover comes
/// in over 2 s on top of the old one, which stays whole underneath. The wash
/// on top is as dark as the brightest part of the cover needs for white text
/// to keep 4.5:1. Still under Reduce Motion, Low Power, in the background
/// and while covered by another screen.
struct ClioNowPlayingBackdrop: View {
    let info: NowPlayingInfo?
    let localArtwork: ClioImage?
    let artwork: Artwork?
    let palette: ClioLightPalette
    let sourceID: String
    let paused: Bool
    /// Start times of the synced lyric lines; empty without synced lyrics.
    var lineStarts: [TimeInterval] = []
    /// Song position at a moment, for the breath.
    var elapsed: (@MainActor (Date) -> TimeInterval)? = nil
    /// Behind the home screen: fainter and slower, under the words.
    var home = false
    /// Another screen is over this one.
    var covered = false

    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion && !ClioDebug.ignoresReduceMotion }
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.clioPivotShift) private var pivotShift

    @State private var clock = AmbientClock(start: Date())
    @State private var frozen = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    /// The cover on screen, and the one it is replacing (whole, underneath).
    @State private var shown: ClioBackdropArt?
    @State private var outgoing: ClioBackdropArt?
    @State private var arrival: Double = 1
    /// Relative luminance of the brightest part of the blurred cover; 1
    /// (white) until it is known, so the words are never under-darkened.
    @State private var brightest: Double = 1

    private var remoteURL: URL? {
        guard let url = info?.artworkURL, url.scheme?.hasPrefix("http") == true else { return nil }
        return url
    }

    private var current: ClioBackdropArt? {
        guard localArtwork != nil || artwork != nil || remoteURL != nil else { return nil }
        // The kind of art is part of the key: a cover that loads after the
        // song has started still replaces what stood in for it.
        let kind = localArtwork != nil ? "image" : artwork != nil ? "artwork" : remoteURL?.absoluteString ?? ""
        return ClioBackdropArt(key: sourceID + "|" + kind, image: localArtwork, artwork: artwork, url: remoteURL)
    }

    private var classical: Bool { info?.classicalInfo != nil }

    private var hidden: Bool { covered || scenePhase != .active }

    /// Nothing moves: the timeline stops and only fades remain.
    private var still: Bool { reduceMotion || lowPower || hidden || frozen }

    private var speedLimit: Double {
        AmbientDrift.speedLimit * (classical ? 0.5 : 1) * (home ? 2.0 / 3 : 1)
    }

    private var shadeRGB: ClioRGB { palette.stops.last ?? ClioRGB(red: 0.08, green: 0.08, blue: 0.08) }

    private func ambient(fold: ClosedRange<CGFloat>?) -> ClioAmbient {
        ClioAmbient(clock: clock, frozen: frozen, hidden: hidden, speedLimit: speedLimit,
                    bokehOpacity: home ? 0.6 : 1, foldX: fold)
    }

    /// The fold of an open iPhone Duo as an x range (none when closed or in
    /// tabletop, where the fold runs across).
    private static func foldX(_ geo: GeometryProxy) -> ClosedRange<CGFloat>? {
        guard let frame = ClioDivision.active(in: geo), !ClioDivision.isTabletop(in: geo) else { return nil }
        return frame.minX...frame.maxX
    }

    var body: some View {
        GeometryReader { geo in
            light(fold: Self.foldX(geo))
        }
        // The farthest layer of the panorama: while a finger drags between
        // pages it moves a tenth as far as the page, a little enlarged so
        // its edge never shows.
        .scaleEffect(pivotShift == 0 ? 1 : 1.03)
        .offset(x: -pivotShift * 0.9)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            shown = current
            if paused {
                clock.set(running: false, at: Date())
                frozen = true
            }
        }
        .onChange(of: current?.key) { _, _ in arrive(current) }
        .onChange(of: paused) { _, isPaused in
            let now = Date()
            clock.set(running: !isPaused, at: now)
            frozen = false
            guard isPaused else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(AmbientClock.freezeDuration + 0.05))
                if paused && clock.isStill(at: Date()) { frozen = true }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .task(id: sourceID) { brightest = await Self.brightness(image: localArtwork, artwork: artwork) }
    }

    private func light(fold: ClosedRange<CGFloat>?) -> some View {
        TimelineView(.animation(minimumInterval: ClioDebug.ambientLevel >= 1 ? 1.0 / 15 : 1.0 / 30,
                                paused: still || (shown == nil && lineStarts.isEmpty))) { tick in
            let t = reduceMotion || lowPower ? 0 : clock.time(at: tick.date)
            let breath = breath(at: tick.date)
            ZStack {
                ZStack {
                    ClioLight(palette: palette, sourceID: sourceID, paused: paused,
                              showsBokeh: shown == nil, bokehCount: home ? 24 : nil, ambient: ambient(fold: fold))
                    if let shown {
                        ZStack {
                            if let outgoing { cover(outgoing, at: t) }
                            cover(shown, at: t).opacity(arrival)
                        }
                        .opacity(home ? 0.55 : 1)
                        .saturation(paused ? 0.8 : 1)
                        .overlay(ClioColor.frostIce.opacity(paused ? 0.08 : 0))
                        .animation(reduceMotion ? ClioMotion.reduced : (paused ? ClioMotion.freeze : ClioMotion.thaw),
                                   value: paused)
                        .transition(.opacity)
                        // In front of the cover: a third of the dots at half strength.
                        if ClioDebug.ambientLevel == 0 {
                        Canvas { ctx, size in
                            ClioLightDrawing.drawBokeh(ctx: &ctx, size: size, palette: palette,
                                                       sourceID: "ambient", count: ClioBokehGenerator.fullScreenCount / 3,
                                                       time: t, opacity: home ? 0.3 : 0.5, speedLimit: speedLimit,
                                                       fold: fold)
                        }
                        }
                    }
                }
                .brightness(breath)
                wash
            }
        }
    }

    /// The wash: the cover's own darkest colour, deeper toward the bottom,
    /// and at least as dark as white text needs on this cover (breath included).
    private var wash: some View {
        let shade = ClioColor.color(shadeRGB)
        let base = solid ? [0.75, 0.85, 0.95] : (home ? [0.5, 0.6, 0.8] : [0.45, 0.6, 0.85])
        // Home: the cover at 55% over the light, under words as dim as 62% white.
        let need = shown == nil ? 0 : AmbientContrast.washOpacity(
            brightest: home ? homeBrightest : brightest, shade: shadeRGB,
            dots: AmbientContrast.dotOpacity * (home ? 0.3 : 0.5),
            textAlpha: home ? ClioTextBrightness.glow.alpha(increasedContrast: false) : 1)
        return Group {
            if shown != nil {
                LinearGradient(stops: [
                    .init(color: shade.opacity(max(base[0], need)), location: 0),
                    .init(color: shade.opacity(max(base[1], need)), location: 0.55),
                    .init(color: shade.opacity(max(base[2], need)), location: 1),
                ], startPoint: .top, endPoint: .bottom)
            }
        }
    }

    /// On the home screen the cover is at 55% over the light: the brightest
    /// it can be is that mix, as relative luminance.
    private var homeBrightest: Double {
        func encode(_ l: Double) -> Double { l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055 }
        func decode(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let light = palette.stops.map(\.relativeLuminance).max() ?? 0
        return decode(0.55 * encode(brightest) + 0.45 * encode(light))
    }

    private func breath(at date: Date) -> Double {
        guard !reduceMotion, !lineStarts.isEmpty, let elapsed else { return 0 }
        return AmbientBreath.level(lineStarts: lineStarts, at: elapsed(date))
    }

    /// The blurred cover at light time `t`: a slow scale and sideways pan.
    private func cover(_ art: ClioBackdropArt, at t: TimeInterval) -> some View {
        let period = AmbientDrift.period(classical: classical, home: home)
        let scale = AmbientDrift.scale(at: t, period: period)
        let pan = AmbientDrift.panX(at: t, period: period)
        return GeometryReader { geo in
            let side = max(geo.size.width, geo.size.height)
            art.view(side: side)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .blur(radius: 48, opaque: true)
                .scaleEffect(scale)
                .offset(x: pan * geo.size.width)
        }
    }

    /// A new cover comes in on top of the old one, which stays whole until
    /// it is covered, so nothing behind the screen ever shows through.
    private func arrive(_ next: ClioBackdropArt?) {
        guard next?.key != shown?.key else { return }
        guard let next, shown != nil else {
            withAnimation(.easeInOut(duration: 0.8)) { shown = next }
            return
        }
        outgoing = shown
        shown = next
        arrival = 0
        withAnimation(.easeInOut(duration: 2)) {
            arrival = 1
        } completion: {
            if arrival == 1 { outgoing = nil }
        }
    }

    /// The brightest part of the cover after the blur, as relative luminance:
    /// the brightest cell of a 6 × 6 reduction of the image, or the brightest
    /// colour MusicKit ships with a system cover. 1 when neither is known.
    nonisolated static func brightness(image: ClioImage?, artwork: Artwork?) async -> Double {
        #if canImport(UIKit)
        let cg = image?.cgImage
        #else
        let cg: CGImage? = image.flatMap { img in
            var rect = CGRect(origin: .zero, size: img.size)
            return img.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        #endif
        if let cg {
            let side = 6
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
                guard let ctx = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                ctx.interpolationQuality = .medium
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
                return true
            }
            if drawn {
                var brightest = 0.0
                for i in stride(from: 0, to: pixels.count, by: 4) {
                    let rgb = ClioRGB(red: Double(pixels[i]) / 255, green: Double(pixels[i + 1]) / 255,
                                      blue: Double(pixels[i + 2]) / 255)
                    brightest = max(brightest, rgb.relativeLuminance)
                }
                return brightest
            }
        }
        if let artwork {
            let colors = [artwork.backgroundColor, artwork.primaryTextColor, artwork.secondaryTextColor]
                .compactMap { $0?.converted(to: CGColorSpaceCreateDeviceRGB(), intent: .defaultIntent, options: nil) }
            let lums = colors.compactMap { color -> Double? in
                guard let c = color.components, c.count >= 3 else { return nil }
                return ClioRGB(red: c[0], green: c[1], blue: c[2]).relativeLuminance
            }
            // The background fills most of a blurred cover; its text colours
            // are small, so a blur softens them halfway toward the background.
            if let background = lums.first {
                return lums.dropFirst().reduce(background) { max($0, (background + $1) / 2) }
            }
        }
        return 1
    }
}

/// One cover behind Now Playing.
struct ClioBackdropArt: Equatable {
    let key: String
    let image: ClioImage?
    let artwork: Artwork?
    let url: URL?

    static func == (a: Self, b: Self) -> Bool { a.key == b.key }

    @ViewBuilder
    func view(side: CGFloat) -> some View {
        if let image {
            Image(clioImage: image).resizable().aspectRatio(contentMode: .fill)
        } else if let artwork {
            ArtworkImage(artwork, width: side, height: side)
        } else if let url {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color.clear
                }
            }
        }
    }
}
