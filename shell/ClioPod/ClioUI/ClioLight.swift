import NanoOnWatchCore
import SwiftUI

/// The light layer: a six-stop top-to-bottom gradient with drifting bokeh drawn
/// in a Canvas at 30 fps. Content changes cross-fade both lights over 700 ms.
/// A paused player freezes the bokeh in place; 900 ms later the light loses 20%
/// saturation under an 8% `#D6ECFF` wash, thawing over 600 ms on resume.
struct ClioLight: View {
    var palette: ClioLightPalette
    var sourceID: String
    /// True when playback is paused, so the light freezes ("結冰").
    var paused: Bool = false
    var showsBokeh: Bool = true
    /// Nil uses the full-screen count (about 40 dots).
    var bokehCount: Int? = nil
    /// Set behind Now Playing and the home screen (`ClioNowPlayingBackdrop`):
    /// the light keeps the ambient clock's time and speed limits. Nil
    /// everywhere else, which keeps the light as it always was.
    var ambient: ClioAmbient? = nil
    /// A state the whole screen takes on while it lasts.
    var wash: ClioStateWash? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.clioSharedLight) private var shared
    @Environment(\.clioWindowLight) private var window
    @Environment(\.clioSlot) private var slot
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    private var reduceMotion: Bool { systemReduceMotion && !ClioDebug.ignoresReduceMotion }
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var frozenAmount: Double = 0
    @State private var pausedAt: Date?
    @State private var pausedAccumulated: TimeInterval = 0
    @State private var origin = Date()
    @State private var lastSnapshot: ClioLightSnapshot?

    private var resolved: ClioLightSnapshot {
        ClioLightSnapshot(palette: palette, sourceID: sourceID).resolved(dark: colorScheme == .dark)
    }

    private var key: String {
        resolved.sourceID + "|" + resolved.stops.joined(separator: ",") + "|" + (contrast == .increased ? "hc" : "nc")
    }

    /// The light being faded out from, kept opaque underneath, and how far
    /// the new light on top has come in (0...1000 on `fade`). The old light
    /// never thins, so nothing behind the screen shows through mid-change.
    @State private var under: ClioLightSnapshot?
    @State private var fade = ClioMotionState()

    private func layer(_ snapshot: ClioLightSnapshot) -> some View {
        let p = snapshot.palette ?? palette
        // A tenth darker than the sampled light, so small words keep 4.5:1
        // even where a bright dot drifts under them.
        return ClioLightLayer(palette: p.darkening(by: contrast == .increased ? 0.22 : 0.10),
                              sourceID: snapshot.sourceID,
                              showsBokeh: showsBokeh, bokehCount: bokehCount,
                              paused: paused, reduceMotion: reduceMotion,
                              pausedAt: pausedAt, pausedAccumulated: pausedAccumulated,
                              origin: origin, ambient: ambient)
    }

    var body: some View {
        if let shared, let slot {
            // Side by side with other pages: one light lies behind them all.
            Color.clear
                .onChange(of: ClioSharedLight.Entry(palette: palette, sourceID: sourceID, paused: paused, wash: wash),
                          initial: true) { _, entry in
                    shared.entries[slot.depth] = entry
                }
        } else {
            light
        }
    }

    private var light: some View {
        ZStack {
            ClioMotionView(motion: fade) { now in
                let f = min(1, max(0, fade.value("f", at: now) / 1000))
                ZStack {
                    if let under, f < 1 {
                        layer(under)
                    }
                    layer(resolved)
                        .opacity(under == nil ? 1 : f)
                }
            }
            .saturation(1 - 0.2 * frozenAmount)
            ClioColor.frostIce
                .opacity(0.08 * frozenAmount)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            ZStack {
                if let wash {
                    wash.color.opacity(0.9).transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.5), value: wash)
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
        // Dots of its own count: a light inside a page, not the page's.
        .onChange(of: key, initial: true) { if bokehCount == nil { window?.show(resolved.palette ?? palette) } }
        .onChange(of: key) { old, _ in
            let f = fade.value("f") / 1000
            // Changing again mid-fade: keep whichever light covers more.
            if under == nil || f >= 0.5 {
                under = lastSnapshot
            }
            lastSnapshot = resolved
            // Reduce Motion still fades a song's new colour in (a fade is not
            // motion); elsewhere it changes at once, as before.
            if reduceMotion && ambient == nil {
                fade.set("f", 1000)
                under = nil
                return
            }
            fade.set("f", under == nil ? 1000 : (f >= 0.5 ? 0 : f * 1000))
            fade.animate("f", to: 1000,
                         spring: ClioSpring(response: ambient?.crossfade ?? ClioMotion.lightCrossfadeDuration))
        }
        .onAppear { lastSnapshot = resolved; fade.set("f", 1000) }
        .animation(reduceMotion ? ClioMotion.reduced : (paused ? ClioMotion.freeze : ClioMotion.thaw), value: frozenAmount)
        .onAppear {
            if paused && pausedAt == nil {
                pausedAt = Date()
                frozenAmount = 1
            }
        }
        .onChange(of: paused) { _, isPaused in
            if isPaused {
                pausedAt = Date()
                frozenAmount = 1
            } else {
                if let pausedAt { pausedAccumulated += Date().timeIntervalSince(pausedAt) }
                pausedAt = nil
                frozenAmount = 0
            }
        }
        .accessibilityHidden(true)
    }
}

/// How the light behaves behind Now Playing and the home screen.
struct ClioAmbient: Equatable {
    var clock: AmbientClock
    /// The clock has come to a stop: nothing to redraw.
    var frozen: Bool
    /// Covered by another screen or in the background: nothing to redraw.
    var hidden: Bool
    /// Screen widths a second the fastest dot may move.
    var speedLimit: Double
    var bokehOpacity: Double = 1
    /// One seed for every song, so the dots stay where they are when the
    /// song changes and only their colour moves to the new cover's.
    var bokehSeed = "ambient"
    /// A song's new colour comes in over this long.
    var crossfade: TimeInterval = 2
    /// The fold of an open iPhone Duo, across the light: no dot stays on it.
    var foldX: ClosedRange<CGFloat>? = nil
}

/// One light layer (gradient + Canvas). The outer `ClioLight` cross-fades two
/// of these when the content's light changes.
private struct ClioLightLayer: View {
    let palette: ClioLightPalette
    let sourceID: String
    let showsBokeh: Bool
    let bokehCount: Int?
    let paused: Bool
    let reduceMotion: Bool
    let pausedAt: Date?
    let pausedAccumulated: TimeInterval
    let origin: Date
    let ambient: ClioAmbient?

    private var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    private var hasCrystals: Bool {
        sourceID == ClioLightName.night.rawValue || sourceID == ClioLightName.mist.rawValue
    }

    var body: some View {
        let stops = palette.stops.enumerated().map { index, rgb in
            Gradient.Stop(color: ClioColor.color(rgb),
                          location: ClioLightPalette.stopPositions[index])
        }
        let still = ambient.map { $0.frozen || $0.hidden } ?? paused
        let staticMode = reduceMotion || lowPower || still || !showsBokeh
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: staticMode)) { context in
            let time: TimeInterval = {
                if let ambient {
                    // The clock eases to a stop, so the dots slow down rather
                    // than stop dead; Reduce Motion and Low Power hold them.
                    return reduceMotion || lowPower ? 0 : ambient.clock.time(at: context.date)
                }
                let now = paused ? (pausedAt ?? context.date) : context.date
                let raw = now.timeIntervalSince(origin) - pausedAccumulated
                return staticMode && !paused ? 0 : max(0, raw)
            }()
            ZStack {
                LinearGradient(gradient: Gradient(stops: stops),
                               startPoint: .top, endPoint: .bottom)
                if showsBokeh {
                    let count = bokehCount ?? ClioBokehGenerator.fullScreenCount
                    Canvas { ctx, size in
                        ClioLightDrawing.drawBokeh(ctx: &ctx, size: size, palette: palette,
                                                   sourceID: ambient?.bokehSeed ?? sourceID, count: count, time: time,
                                                   opacity: ambient?.bokehOpacity ?? 1,
                                                   speedLimit: ambient?.speedLimit,
                                                   fold: ambient?.foldX)
                        if hasCrystals {
                            ClioLightDrawing.drawCrystals(ctx: &ctx, size: size,
                                                          sourceID: sourceID, time: time)
                        }
                    }
                }
            }
        }
    }
}

/// Static light for widgets, Live Activities and watch smart-stack widgets:
/// same six stops and still bokeh (6 dots for small, 10 for medium/large) with
/// no animation and no TimelineView.
struct ClioStaticLight: View {
    let snapshot: ClioLightSnapshot
    var bokehCount: Int = 0

    var body: some View {
        let palette = snapshot.palette ?? ClioLightName.dawn.palette
        let stops = palette.stops.enumerated().map { index, rgb in
            Gradient.Stop(color: ClioColor.color(rgb),
                          location: ClioLightPalette.stopPositions[index])
        }
        ZStack {
            LinearGradient(gradient: Gradient(stops: stops), startPoint: .top, endPoint: .bottom)
            if bokehCount > 0 {
                Canvas { ctx, size in
                    ClioLightDrawing.drawBokeh(ctx: &ctx, size: size, palette: palette,
                                               sourceID: snapshot.sourceID, count: bokehCount, time: 0)
                }
            }
        }
    }
}

/// Canvas drawing shared by the animated light and the static widget light.
enum ClioLightDrawing {
    /// `speedLimit` (screen widths a second) slows the dots' whole clock so
    /// the fastest stays inside it; nil keeps their own pace.
    static func drawBokeh(ctx: inout GraphicsContext, size: CGSize,
                          palette: ClioLightPalette, sourceID: String,
                          count: Int, time: TimeInterval,
                          opacity: Double = 1, speedLimit: Double? = nil,
                          fold: ClosedRange<CGFloat>? = nil) {
        let specs = ClioBokehGenerator.specs(seed: sourceID, count: count)
        let w = size.width
        let h = size.height
        guard w > 0, h > 0 else { return }
        let scale = speedLimit.map { AmbientDrift.dotTimeScale(specs, aspect: Double(h / w), limit: $0) } ?? 1
        for b in specs {
            let diameter = b.diameterPercent / 100 * w
            let t = time * scale
            let cycle = b.fadeInSeconds + b.fadeOutSeconds + 4
            let phaseTime = ((t / cycle + b.phase).truncatingRemainder(dividingBy: 1) + 1)
                .truncatingRemainder(dividingBy: 1) * cycle
            let envelope: Double
            if phaseTime < b.fadeInSeconds {
                envelope = smooth(phaseTime / b.fadeInSeconds)
            } else if phaseTime < b.fadeInSeconds + 4 {
                envelope = 1
            } else {
                let out = (phaseTime - b.fadeInSeconds - 4) / b.fadeOutSeconds
                envelope = 1 - smooth(min(1, max(0, out)))
            }
            let twinkle = 0.86 + 0.14 * sin(t * 0.8 + b.phase * 6.283)
            let alpha = b.opacity * envelope * twinkle * opacity
            guard alpha > 0.002 else { continue }
            let angle = t / b.driftPeriodSeconds * 2 * .pi + b.phase * 2 * .pi
            var x = (b.xPercent + b.driftXPercent * sin(angle)) / 100 * w
            if let fold {
                // An open iPhone Duo: each dot keeps to the half its place is
                // in, squeezed onto that panel, and never sits on the fold.
                let margin = diameter * 0.35
                let mid = (fold.lowerBound + fold.upperBound) / 2
                if b.xPercent / 100 * w < mid {
                    let end = max(0, fold.lowerBound - margin)
                    x = min(end, x * end / max(1, mid))
                } else {
                    let start = min(w, fold.upperBound + margin)
                    x = max(start, start + (x - mid) * (w - start) / max(1, w - mid))
                }
            }
            let y = (b.yPercent + b.driftYPercent * cos(angle)) / 100 * h
            let color = ClioColor.color(palette.bokehColor(at: min(1, max(0, b.yPercent / 100))))
            let rect = CGRect(x: x - diameter / 2, y: y - diameter / 2,
                              width: diameter, height: diameter)
            let shading = GraphicsContext.Shading.radialGradient(
                Gradient(stops: [
                    .init(color: color.opacity(alpha), location: 0),
                    .init(color: color.opacity(alpha), location: 0.46),
                    .init(color: color.opacity(0), location: 0.70),
                ]),
                center: CGPoint(x: x, y: y), startRadius: 0, endRadius: diameter / 2)
            ctx.fill(Path(ellipseIn: rect), with: shading)
        }
    }

    /// Sparse 1–2 pt ice crystals for night and mist lights, drifting slowly.
    static func drawCrystals(ctx: inout GraphicsContext, size: CGSize,
                             sourceID: String, time: TimeInterval) {
        let specs = ClioBokehGenerator.specs(seed: sourceID + "-crystals", count: 16)
        for (i, s) in specs.enumerated() {
            let angle = time / s.driftPeriodSeconds * 2 * .pi + s.phase * 6.283
            let x = CGFloat((s.xPercent + 3 * sin(angle)) / 100) * size.width
            let y = CGFloat((s.yPercent + 2 * cos(angle * 0.7)) / 100) * size.height
            let radius: CGFloat = i % 3 == 0 ? 1.0 : 0.75
            let alpha = 0.18 + 0.14 * (0.5 + 0.5 * sin(time * 0.5 + s.phase * 6.283))
            ctx.fill(Path(ellipseIn: CGRect(x: x - radius, y: y - radius,
                                            width: radius * 2, height: radius * 2)),
                     with: .color(.white.opacity(alpha)))
        }
    }

    private static func smooth(_ x: Double) -> Double {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }
}

// MARK: - State wash (12-20 I10)

/// A state the whole screen takes on while it lasts. The light is the
/// content's colour; a state replaces it outright, the way a watchOS timer
/// turns the whole screen orange when it is done, instead of adding a badge.
/// Deep enough for white words on it, by day and by night.
enum ClioStateWash: Equatable {
    /// A timer has run out.
    case timerDone
    /// Radio is listening for the song to tag.
    case listening
    /// A workout is paused.
    case paused

    var color: Color {
        switch self {
        case .timerDone: Color(clioHex: 0xC9720F)
        case .listening: Color(clioHex: 0x3F83C4)
        case .paused: Color(clioHex: 0x6F7C89)
        }
    }
}
