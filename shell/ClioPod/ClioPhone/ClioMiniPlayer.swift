import NanoOnWatchCore
import SwiftUI

/// The song playing, at the bottom of every screen: cover, title, play and
/// pause. A tap opens Now Playing, which grows from here (zoom) and shrinks
/// back here when it is dragged down or closed; a sideways swipe changes the
/// song. It is not shown when nothing plays.
struct ClioMiniPlayer: View {
    @Bindable var runtime: ClioRuntime
    var namespace: Namespace.ID
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var light: ClioLightPalette?
    /// The title's sideways offset while a swipe changes the song.
    @State private var swipeX: CGFloat = 0
    /// The finger's place where the title was when the swipe began.
    @State private var swipeFrom: CGFloat?
    /// A sideways swipe is under way: the lift that ends it is not a tap.
    @State private var swiping = false

    private static let inset: CGFloat = 6
    private static let radius: CGFloat = 18
    static let transitionID = "clio.nowPlaying"

    var body: some View {
        if let track = runtime.playback.nowPlaying, runtime.playback.source != .video {
            // A classical movement: the work, then the movement and composer.
            let shown = track.compactClassical
            HStack(spacing: 10) {
                Button {
                    guard !swiping else { return }
                    runtime.showNowPlaying = true
                } label: {
                    HStack(spacing: 10) {
                        ClioNowPlayingCover(info: track, localArtwork: runtime.playback.localArtwork,
                                            artwork: runtime.systemArtwork,
                                            seed: ClioArtwork.seed(title: track.title, artist: track.artist,
                                                                   album: track.album),
                                            radius: Self.radius - Self.inset)
                            .frame(width: 44, height: 44)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(shown.title)
                                .font(ClioType.label(size: 19, text: shown.title, classical: track.isClassical))
                            if !shown.artist.isEmpty {
                                Text(shown.artist)
                                    .font(ClioType.secondary(size: 12, text: shown.artist, classical: track.isClassical))
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                        }
                        .offset(x: swipeX)
                        .opacity(1 - min(0.6, Double(abs(swipeX)) / 160))
                    }
                    .lineLimit(1)
                    .clioRowTarget()
                }
                .buttonStyle(ClioPressFade())
                .accessibilityLabel(Text([shown.title, shown.artist].filter { !$0.isEmpty }.joined(separator: ", ")))
                .accessibilityHint(Text(String(localized: "Opens Now Playing")))
                .accessibilityAction(named: Text(String(localized: "Next"))) { runtime.playback.skipForward() }
                .accessibilityAction(named: Text(String(localized: "Previous"))) { runtime.playback.previous() }
                #if !os(tvOS)
                .simultaneousGesture(swipe)
                #endif
                Button {
                    runtime.playback.togglePlayPause()
                } label: {
                    Image(systemName: track.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .medium))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 44, height: 44)
                        .overlay {
                            if track.duration > 0 {
                                ClioMiniProgressRing(runtime: runtime, track: track, palette: light)
                            }
                        }
                        .contentShape(.rect)
                }
                .buttonStyle(ClioPressFade())
                #if os(iOS)
                // The Mac shell's keyboard handles the space bar itself.
                .keyboardShortcut(.space, modifiers: [])
                #endif
                .accessibilityLabel(Text(track.isPlaying ? String(localized: "Pause") : String(localized: "Play")))
            }
            .foregroundStyle(.white)
            .padding(Self.inset)
            .clipShape(.rect(cornerRadius: Self.radius))
            .glassEffect(.regular, in: .rect(cornerRadius: Self.radius))
            .environment(\.colorScheme, .dark)
            .matchedTransitionSource(id: Self.transitionID, in: namespace)
            .padding(.horizontal, ClioLayout.corner)
            .padding(.top, 8)
            .padding(.bottom, ClioLayout.cornerInsetY)
            .task(id: track.title + "|" + track.artist + "|" + track.album) {
                light = await runtime.coverLight(for: track).palette
            }
        }
    }

    /// Sideways: the title follows the finger; past a quarter of the way, or
    /// thrown, the next (left) or previous (right) song plays. The Apple TV has
    /// no finger to swipe with: its remote skips from the shell.
    #if !os(tvOS)
    private var swipe: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                let dx = value.translation.width, dy = value.translation.height
                guard abs(dx) > abs(dy) else { return }
                swiping = true
                let from = swipeFrom ?? dx
                swipeFrom = from
                swipeX = dx - from
            }
            .onEnded { value in
                let dx = value.translation.width, dy = value.translation.height
                swipeFrom = nil
                defer {
                    // After the button has seen the same lift.
                    Task { @MainActor in swiping = false }
                    withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.release(velocity: Double(value.velocity.width),
                                                                          distance: Double(-swipeX))) {
                        swipeX = 0
                    }
                }
                guard abs(dx) > abs(dy) else { return }
                let projected = ClioGesture.project(x: Double(dx), v: Double(value.velocity.width))
                guard abs(projected) > 80 else { return }
                if projected < 0 { runtime.playback.skipForward() } else { runtime.playback.previous() }
            }
    }
    #endif
}

/// The ring shares the button's centre but leaves its full touch target intact.
private struct ClioMiniProgressRing: View {
    let runtime: ClioRuntime
    let track: NowPlayingInfo
    let palette: ClioLightPalette?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let strong = contrast == .increased
        let width: CGFloat = strong ? 3 : 2
        let tint = ClioColor.color((palette ?? ClioLightName.dawn.palette).stops[2])
        TimelineView(.animation(minimumInterval: 0.5, paused: !track.isPlaying)) { tick in
            let elapsed = runtime.playback.elapsedForDisplay(at: tick.date)
            let fraction = min(1, max(0, elapsed / track.duration))
            ZStack {
                Circle().stroke(.white.opacity(strong ? 0.32 : 0.19), lineWidth: width)
                if fraction > 0 {
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(strong ? Color.white : tint.mix(with: .white, by: 0.55),
                                style: StrokeStyle(lineWidth: width, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
            }
            .frame(width: 36 - width, height: 36 - width)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
