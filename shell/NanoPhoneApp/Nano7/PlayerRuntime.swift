import Foundation
import NanoOnWatchCore
import Observation
import UIKit

/// The objects the app's screens and its App Intents share. Siri, Shortcuts and
/// widgets can run an intent while the app is in the background; the runtime builds
/// the same `PlayerPlayback` the UI shows, so every source still plays through its
/// existing path (device account, in-app account, imported files, Radio).
@MainActor
final class PlayerRuntime {
    static let shared = PlayerRuntime()

    let imported: ImportedSongStore
    let accounts: MusicAccountModel
    let radio: PlayerRadio
    let local: ImportedSongPlayer
    let playback: PlayerPlayback

    private init() {
        // ClioPod's App Intents, widgets and Control Center buttons act on the
        // same runtime the screens use.
        let clio = ClioRuntime.shared
        imported = clio.imported
        accounts = clio.accounts
        radio = clio.radio
        local = clio.local
        playback = clio.playback
        #if SELF_EDITION
        playback.staysInEpisode = { FaceSwitch.shared.face == .clio }
        #endif
    }

    // MARK: Music library for Siri, Shortcuts and entity queries

    /// Every song the Music app can play: the current account's library and the
    /// imported files, in the Songs list order, from the background index
    /// (ticket H; the index is built or read from cache on demand).
    func allSongs() async -> [MusicEntry] {
        await accounts.library.songs()
    }

    func entries(kind: MusicEntryKind) async -> [MusicEntry] {
        let backend = accounts.current
        let ready = backend.access == .ready
        switch kind {
        case .song:
            return await allSongs()
        case .playlist, .album:
            guard ready else { return [] }
            let list = (try? await backend.library(kind)) ?? []
            return PlayerEntityCatalog.entries(list, kind: kind)
        case .artist:
            let account = ready ? ((try? await backend.library(.artist)) ?? []) : []
            let extra = PlayerLibraryMerge.importedArtists(imported.library, excluding: Set(account.map(\.title)))
            return PlayerEntityCatalog.entries(account + extra, kind: .artist)
        }
    }

    /// The songs behind a playlist, album or artist entity.
    func songs(for entry: MusicEntry) async -> [MusicEntry] {
        switch entry.kind {
        case .song:
            return [entry]
        case .artist:
            if entry.id.hasPrefix("file-artist:") {
                return PlayerEntityCatalog.entries(PlayerLibraryMerge.importedSongs(artist: entry.title, in: imported.library),
                                                  kind: .song)
            }
            let all = await allSongs()
            return await Task.detached { PlayerEntityCatalog.songs(ofArtist: entry.title, in: all) }.value
        case .playlist, .album:
            let backend = accounts.current
            guard backend.access == .ready else { return [] }
            let children = (try? await backend.children(of: entry)) ?? []
            return children.filter { $0.kind == .song }
        }
    }

    func radioStations(matching query: String = "") -> [RadioStation] {
        PlayerEntityCatalog.radioStations(radio.state.presets, matching: query)
    }

    func radioStation(id: String) -> RadioStation? {
        PlayerEntityCatalog.radioStations(radio.state.presets).first { $0.id == id }
    }

    // MARK: Commands (all through PlayerPlayback)

    /// A button can start the app by itself, before any screen: what the system
    /// player holds arrives a moment later, and the episode or station that played
    /// last has to be put back. Without this, play started the whole library.
    private lazy var waking = Task { @MainActor in
        accounts.current.refreshSystemState()
        for _ in 0..<6 where playback.nowPlaying == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        _ = playback.restoreLast()
    }

    /// Widget and Control Center buttons.
    func run(_ command: PlayerSharedPlaybackCommand) async {
        await waking.value
        switch command {
        case .togglePlayPause:
            if playback.nowPlaying == nil { await startAllSongs() } else { playback.handle(.togglePlayPause) }
        case .nextTrack:
            playback.handle(.nextTrack)
        case .setPlaying(let on):
            if on {
                if playback.nowPlaying == nil { await startAllSongs() } else { playback.handle(.play) }
            } else {
                playback.handle(.pause)
            }
        }
    }

    /// Siri / Shortcuts.
    func play() async {
        await waking.value
        if playback.nowPlaying == nil { await startAllSongs() } else { playback.handle(.play) }
    }

    func pause() {
        playback.handle(.pause)
    }

    func next() {
        playback.handle(.nextTrack)
    }

    /// The nano's rule: past 3 s restarts, else the previous song (Core
    /// `NowPlayingRemote`, through `PlayerPlayback.handle`).
    func previous() {
        playback.handle(.previousTrack)
    }

    // MARK: Combo Key playback (補充 2「組合鍵」：使用者要求的擴充（非韌體）)

    /// Always the next song, never the 3-second restart rule.
    func comboNext() {
        guard playback.nowPlaying != nil else { return }
        playback.skipForward()
    }

    /// Always the previous song (音量加一下), not the 3-second restart.
    func comboPrevious() {
        guard playback.nowPlaying != nil else { return }
        playback.skipBackward()
    }

    /// Seeks the source Now Playing shows (system Music or the app's own
    /// player) by `seconds`, clamped to the track.
    func comboSkip(by seconds: TimeInterval) {
        guard let now = playback.nowPlaying else { return }
        let elapsed = playback.elapsedForDisplay(at: Date())
        var target = max(0, elapsed + seconds)
        if now.duration > 0 { target = min(target, now.duration) }
        playback.seek(to: target)
    }

    func comboPause() {
        playback.handle(.pause)
    }

    /// Resumes what is loaded; never starts the whole library like `play()`.
    func comboResume() {
        playback.handle(.play)
    }

    func shuffleAllSongs() async {
        let songs = await allSongs()
        guard !songs.isEmpty else { return }
        playback.playShuffled(songs)
    }

    func play(entry: MusicEntry) async {
        let songs = await songs(for: entry)
        guard !songs.isEmpty else { return }
        playback.play(songs, startAt: 0)
    }

    func playRadioStation(id: String) {
        guard let station = radioStation(id: id) else { return }
        playback.playRadio(station)
    }

    /// Siri / Shortcuts: the Clock app's stopwatch and timer (nano 7 screens
    /// unchanged; the intents act through the same `Nano7ClockModel` the UI uses).
    func startStopwatch() {
        ClioClockModel.shared.start()
    }

    func stopStopwatch() {
        ClioClockModel.shared.stop()
    }

    func setTimer(minutes: Int) {
        ClioClockModel.shared.startTimer(minutes: minutes)
    }

    /// Siri / Shortcuts: the Radio app's tag button (ShazamKit, no microphone).
    func tagCurrentRadioSong() async {
        await radio.tagCurrentSong()
    }

    /// 睡眠專注模式（使用者要求的擴充（非韌體））：走原機計時器的 Sleep iPod 機制。
    func applySleepFocus(minutes: Int) {
        #if SELF_EDITION
        Nano7ClockModel.shared.applySleepFocus(minutes: minutes)
        #endif
    }

    private func startAllSongs() async {
        let songs = await allSongs()
        guard !songs.isEmpty else { return }
        playback.play(songs, startAt: 0)
    }
}
