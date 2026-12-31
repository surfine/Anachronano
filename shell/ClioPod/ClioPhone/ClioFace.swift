import NanoOnWatchCore
import SwiftUI

/// ClioPod's own screens.
struct ClioFace: View {
    private let runtime = ClioRuntime.shared
    @AppStorage(ClioAppText.appLanguageKey) private var appLanguage = ""

    var body: some View {
        ClioRootView(runtime: runtime)
            .equatable()
            .environment(\.locale, appLanguage.isEmpty ? .autoupdatingCurrent : Locale(identifier: appLanguage))
            .id(appLanguage)
    }
}

/// What runs behind the screens, whichever face is on: the start of the
/// runtime, links from outside, and coming to the front or leaving it.
struct ClioEngine: ViewModifier {
    private let runtime = ClioRuntime.shared
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task {
                await runtime.start()
                await ClioQuickActions.performPending()
            }
            .onOpenURL { url in
                Task { await runtime.handleIncoming(url) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await runtime.becameActive() }
                } else if phase == .background {
                    ClioQuickActions.refresh()
                    runtime.refreshWidgets()
                    #if !PUBLIC_EDITION
                    ClioPassShelfWriter.refresh()
                    #endif
                    Task { await ClioSpotlight.refresh() }
                }
            }
    }
}

/// The Playback menu. It asks `runtime.player`, not the song itself, which
/// changes every second.
struct ClioPlaybackCommands: View {
    let runtime: ClioRuntime

    var body: some View {
        Button(runtime.player.isPlaying ? String(localized: "Pause") : String(localized: "Play")) {
            runtime.playback.togglePlayPause()
        }
        .keyboardShortcut(.space, modifiers: [])

        Button(String(localized: "Next")) {
            runtime.playback.skipForward()
        }
        .keyboardShortcut(.rightArrow, modifiers: .command)

        Button(String(localized: "Previous")) {
            runtime.playback.previous()
        }
        .keyboardShortcut(.leftArrow, modifiers: .command)

        Divider()

        Button(String(localized: "save this moment")) {
            Task {
                if let moment = await runtime.saveMoment() {
                    runtime.toast = String(localized: "Kept: \(ClioMomentText.name(moment))")
                }
            }
        }
        .keyboardShortcut("b", modifiers: .command)
        .disabled(!runtime.player.canSaveMoment)

        Button(runtime.showNowPlaying ? String(localized: "Close") : String(localized: "Now Playing")) {
            runtime.toggleNowPlayingAtOnce()
        }
        .keyboardShortcut("n", modifiers: [.command, .shift])
    }
}
