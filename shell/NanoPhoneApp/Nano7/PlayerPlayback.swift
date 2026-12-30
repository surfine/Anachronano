import Foundation
import NanoOnWatchCore
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// One player for the nano screens: Apple Music songs go to the chosen account's
/// backend, imported files to `ImportedSongPlayer`. Starting one pauses the other.
/// The lock screen, Control Center, earphones and interruptions reach it through
/// `PlayerNowPlayingBridge`, so they act exactly like the nano's own buttons.
@MainActor
@Observable
final class PlayerPlayback {
    enum Source { case account, imported, radio, podcast, video }

    let accounts: MusicAccountModel
    let local: ImportedSongPlayer
    let radio: PlayerRadio
    /// Podcasts and Videos (docs: 影片、Podcast、照片：基礎層). Same rules as imported songs.
    let podcast = PlayerPodcastPlayer()
    let video = PlayerVideoPlayer()
    private(set) var source: Source = .account
    private(set) var lastError: String?
    /// Now Playing's second row (firmware `HandleAudioRepeat`, `HandleAudioShuffle`).
    private(set) var repeatMode: PlayerRepeatMode = .off
    private(set) var shuffle = false
    /// The list last played from an account (for "3 of 14").
    @ObservationIgnored private var accountQueue: [MusicEntry] = []
    /// App playback volume 0...1, adjusted from the watch. iOS has no public API
    /// to set system volume, so this applies to the app's own players: imported
    /// songs (AVPlayer.volume) and the in-app MusicKit JS account. The device
    /// account plays through ApplicationMusicPlayer and stays at system volume.
    private(set) var volume: Double = 1.0

    /// The user wants sound (pressed play, has not paused). Interruptions and route
    /// changes decide from this, not from the players' state, which may already show
    /// the system's own pause by the time the notification arrives.
    @ObservationIgnored private(set) var playIntent = false
    @ObservationIgnored private var interruption = PlaybackInterruptionPolicy()
    /// Now Playing info and remote commands on every platform (MPNowPlayingInfoCenter):
    /// the lock screen and Control Center on iOS and the TV, Control Center and the
    /// media keys on the Mac.
    @ObservationIgnored private var bridge: PlayerNowPlayingBridge?
    #if os(iOS)
    @ObservationIgnored private var widgetPublisher: PlayerWidgetPublisher?
    #endif
    /// 補充 1: pure ownership rules from NanoOnWatchCore decide which source Now
    /// Playing shows and when the other player pauses or stops.
    @ObservationIgnored private var follow = PlaybackFollowPolicy()
    @ObservationIgnored private var ownWatch: Task<Void, Never>?
    @ObservationIgnored private var systemAnchor: (elapsed: TimeInterval, date: Date)?
    /// Last system time report. A repeated stale second must not reset the anchor.
    @ObservationIgnored private var lastSystemElapsed: TimeInterval?
    /// Own players report time twice a second. Between reports the bar follows the clock.
    @ObservationIgnored private var ownAnchor: (elapsed: TimeInterval, date: Date, title: String)?

    /// Songs just asked for, until the account's player names them. That takes
    /// from a moment to seconds (the first song may come over the network), and
    /// meanwhile the player still reports the song before, or nothing.
    private struct Start {
        /// The song asked for; nil when the player picks it (shuffle).
        var entry: MusicEntry?
        /// What the player reported when it was asked.
        var before: String?
        /// The player has taken the request.
        var accepted = false
        /// False once paused while waiting.
        var playing = true
    }

    private var start: Start?
    @ObservationIgnored private var startNumber = 0
    @ObservationIgnored private var startLimit: Task<Void, Never>?

    /// Music was asked for and is not there yet: a screen waits instead of
    /// saying that nothing plays.
    var isStarting: Bool { source == .account && start != nil }

    /// The song asked for, shown as playing until the player names it.
    var startingSong: MusicEntry? { source == .account ? start?.entry : nil }

    init(accounts: MusicAccountModel, local: ImportedSongPlayer, radio: PlayerRadio) {
        self.accounts = accounts
        self.local = local
        self.radio = radio
        #if SELF_EDITION
        accounts.web?.player.onRemote = { [weak self] in _ = self?.handle($0) }
        #endif
        bridge = PlayerNowPlayingBridge(playback: self)
        #if os(iOS)
        widgetPublisher = PlayerWidgetPublisher(playback: self)
        #endif
        // The radio and the music never play together (user guide p.30: playing other
        // media clears paused radio).
        radio.onStart = { [weak self] in
            guard let self else { return }
            if accounts.current.nowPlaying?.isPlaying == true { accounts.current.pause() }
            local.pause()
            podcast.pause()
            video.pause()
            apply(.ownStarted(.radio))
            playIntent = true
            interruption.userActed()
        }
        accounts.current.setNowPlayingObserver { [weak self] info in
            self?.systemNowPlayingChanged(info)
        }
        watchOwnStops()
    }

    /// Elapsed time for the progress bar. System playback advances from the last
    /// observed system time using wall-clock time instead of polling the system
    /// player; own players already report their own elapsed time.
    func elapsedForDisplay(at date: Date) -> TimeInterval {
        if source == .account, startingSong == nil, let info = accounts.current.nowPlaying {
            if info.isPlaying {
                // A relaunch can show the song before the next system time report.
                // Count from the time on hand until that report arrives.
                if systemAnchor == nil { systemAnchor = (info.elapsed, date) }
                if let anchor = systemAnchor {
                    let advanced = anchor.elapsed + date.timeIntervalSince(anchor.date)
                    return max(0, min(info.duration, advanced))
                }
            }
            return info.elapsed
        }
        guard let info = nowPlaying else {
            ownAnchor = nil
            return 0
        }
        if !info.isPlaying {
            ownAnchor = (info.elapsed, date, info.title)
            return info.elapsed
        }
        if let anchor = ownAnchor, anchor.title == info.title {
            let expected = anchor.elapsed + date.timeIntervalSince(anchor.date)
            // A seek or a new report more than a second away replaces the clock.
            if abs(info.elapsed - expected) > 1.25 {
                ownAnchor = (info.elapsed, date, info.title)
                return info.elapsed
            }
            return max(0, min(info.duration > 0 ? info.duration : expected, expected))
        }
        ownAnchor = (info.elapsed, date, info.title)
        return info.elapsed
    }

    // MARK: Following the system Music player (補充 1)

    private static func followSource(for source: Source) -> PlaybackFollowSource {
        switch source {
        case .account: .system
        case .imported: .imported
        case .radio: .radio
        case .podcast: .podcast
        case .video: .video
        }
    }

    private static func ownFollowSource(for source: Source) -> PlaybackFollowSource? {
        switch source {
        case .account: nil
        case .imported: .imported
        case .radio: .radio
        case .podcast: .podcast
        case .video: .video
        }
    }

    private static func playbackSource(for source: PlaybackFollowSource) -> Source {
        switch source {
        case .imported: .imported
        case .radio: .radio
        case .podcast: .podcast
        case .video: .video
        case .system, .none: .account
        }
    }

    private func apply(_ event: PlaybackFollowEvent) {
        let actions = follow.handle(event)
        let displayed = Self.playbackSource(for: follow.state.displayed)
        if source != displayed {
            if source == .podcast || source == .radio { ClioLastPlayed.forget() }
            source = displayed
        }
        for action in actions { run(action) }
    }

    private func run(_ action: PlaybackFollowAction) {
        switch action {
        case .pauseSystem:
            accounts.current.pause()
        case let .stopOwn(own):
            switch own {
            case .imported: local.pause()
            case .radio: radio.turnOff()
            case .podcast: podcast.pause()
            case .video: video.stop()
            case .system, .none: break
            }
        }
    }

    @ObservationIgnored private var pendingSystemStart: Task<Void, Never>?

    private func systemNowPlayingChanged(_ info: NowPlayingInfo?) {
        // A MusicKit metadata update can still carry the pre-pause state.
        // Confirm a competing start once, without extending the delay on each update.
        if source != .account, info?.isPlaying == true {
            if pendingSystemStart == nil {
                pendingSystemStart = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                    guard let self else { return }
                    accounts.current.refreshSystemState()
                    pendingSystemStart = nil
                    if accounts.current.nowPlaying?.isPlaying == true {
                        acceptSystemState(accounts.current.nowPlaying)
                    }
                }
            }
            return
        }
        pendingSystemStart?.cancel()
        pendingSystemStart = nil
        acceptSystemState(info)
    }

    private func acceptSystemState(_ info: NowPlayingInfo?) {
        // A report that still carries the old second must not rewind the clock
        // the bar is already counting from.
        let repeated = info?.isPlaying == true && systemAnchor != nil
            && lastSystemElapsed.map { abs((info?.elapsed ?? 0) - $0) < 0.2 } == true
        if !repeated {
            systemAnchor = info.map { ($0.elapsed, Date()) }
        }
        lastSystemElapsed = info?.elapsed
        settleStart(info)
        apply(.system(hasItem: info != nil, isPlaying: info?.isPlaying ?? false))
        if source == .account, let modes = accounts.current.currentPlaybackModes() {
            if repeatMode != modes.repeat { repeatMode = modes.repeat }
            if shuffle != modes.shuffle { shuffle = modes.shuffle }
        }
    }

    // MARK: Starting (a song asked for shows at once)

    private static func mark(_ info: NowPlayingInfo?) -> String? {
        info.map { "\($0.title)|\($0.artist)|\($0.album)" }
    }

    /// Returns the start's number: only the latest one may end or fail.
    private func beginStart(_ entry: MusicEntry?) -> Int {
        lastError = nil
        start = Start(entry: entry, before: Self.mark(accounts.current.nowPlaying))
        startNumber += 1
        limitStart(.seconds(20))
        return startNumber
    }

    /// However slow the player is, the wait ends.
    private func limitStart(_ time: Duration, then next: Duration? = nil) {
        startLimit?.cancel()
        startLimit = Task { [weak self] in
            try? await Task.sleep(for: time)
            guard !Task.isCancelled, let self else { return }
            // It still names the song before: give it the longer time.
            if let next, let start, !names(start, accounts.current.nowPlaying) { return limitStart(next) }
            endStart()
        }
    }

    private func endStart() {
        startLimit?.cancel()
        startLimit = nil
        if start != nil { start = nil }
    }

    /// The player took the songs. What it reports can still be a moment behind.
    private func startAccepted(_ number: Int) {
        guard number == startNumber else { return }
        accounts.current.setPlaybackModes(repeat: repeatMode, shuffle: shuffle)
        // Paused, or something else was put on, while the player was starting.
        if source != .account || start?.playing == false { accounts.current.pause() }
        guard start != nil else { return }
        start?.accepted = true
        limitStart(.seconds(2), then: .seconds(8))
        settleStart(accounts.current.nowPlaying)
    }

    private func startFailed(_ number: Int, _ error: Error) {
        guard number == startNumber else { return }
        endStart()
        report(error)
    }

    /// Whether the player reports what was asked for, not the song before.
    private func names(_ start: Start, _ info: NowPlayingInfo?) -> Bool {
        guard let info else { return false }
        let named = start.entry.map { $0.title == info.title } ?? true
        let changed = Self.mark(info) != start.before
        return start.accepted ? named || changed : named && changed
    }

    /// Ends the wait once the player reports the new song in the state asked for.
    private func settleStart(_ info: NowPlayingInfo?) {
        if let start, info?.isPlaying == start.playing, names(start, info) { endStart() }
    }

    private static func info(_ entry: MusicEntry, playing: Bool) -> NowPlayingInfo {
        let url = entry.artworkTemplate.flatMap {
            URL(string: $0.replacingOccurrences(of: "{w}", with: "600").replacingOccurrences(of: "{h}", with: "600"))
        }
        return NowPlayingInfo(title: entry.title, artist: entry.artist, album: entry.album, artworkURL: url,
                              duration: Double(entry.durationMs ?? 0) / 1000, elapsed: 0, isPlaying: playing,
                              composer: entry.composer, workName: entry.workName, movementName: entry.movementName,
                              movementNumber: entry.movementNumber, movementCount: entry.movementCount,
                              genreNames: entry.genre.map { [$0] })
    }

    private var accountNowPlaying: NowPlayingInfo? {
        startingSong.map { Self.info($0, playing: start?.playing ?? true) } ?? accounts.current.nowPlaying
    }

    /// ClioPod iPhone helpers for own players and for the progress display.

    var isSystemSource: Bool { source == .account }

    /// ⏮ in an episode goes back 30 seconds, as the key on ClioPod's Now Playing
    /// does. To the start of an hour-long episode would lose the listener's place.
    /// The nano 7 screens keep the firmware's rule (the start, then the episode before).
    @ObservationIgnored var staysInEpisode: () -> Bool = { true }

    /// At launch: the podcast or station that was in Now Playing comes back, paused,
    /// unless something plays already. Returns when it last played.
    func restoreLast() -> TimeInterval? {
        guard source == .account, let last = ClioLastPlayed.load() else { return nil }
        let own: PlaybackFollowSource? = if accounts.current.nowPlaying?.isPlaying == true { nil } else {
            switch last.item {
            case let .episode(show, id): podcast.restore(episode: id, in: show) ? .podcast : nil
            case let .station(station): radio.restore(station) ? .radio : nil
            }
        }
        guard let own else {
            ClioLastPlayed.forget()
            return nil
        }
        apply(.ownStarted(own))
        apply(.ownPaused(own))
        return last.at
    }

    func reloadWidgets() {
        #if os(iOS)
        widgetPublisher?.reloadNow()
        #endif
    }

    func noteOwnStopped(_ source: Source) {
        guard let own = Self.ownFollowSource(for: source) else { return }
        apply(.ownStopped(own))
    }

    func stopVideoPlayback() {
        video.stop()
        noteOwnStopped(.video)
    }

    func togglePodcastPlayback() {
        if source == .podcast {
            togglePlayPause()
        } else if let episode = podcast.episode, let id = podcast.subscriptionID {
            playPodcast(episode, in: id)
        }
    }

    func skipPodcastForward() {
        if source == .podcast {
            skipForward()
        } else if let episode = podcast.episode, let id = podcast.subscriptionID {
            playPodcast(episode, in: id)
        }
    }

    /// Own players finishing (or Radio stopping) fall back to the system player
    /// when it is still playing (policy rule 5).
    private func watchOwnStops() {
        ownWatch = Task { [weak self] in
            let updates = Observations {
                (self?.local.isFinished ?? false, self?.podcast.isFinished ?? false,
                 self?.video.isFinished ?? false, self?.radio.isOn ?? false)
            }
            var previous = (false, false, false, false)
            for await now in updates {
                if now.0 && !previous.0 { self?.apply(.ownStopped(.imported)) }
                if now.1 && !previous.1 { self?.apply(.ownStopped(.podcast)) }
                if now.2 && !previous.2 { self?.apply(.ownStopped(.video)) }
                if !now.3 && previous.3 { self?.apply(.ownStopped(.radio)) }
                previous = now
            }
        }
    }

    /// What is playing, music or radio: the lock screen, the status bar, the sleep timer.
    var nowPlaying: NowPlayingInfo? {
        switch source {
        case .account: accountNowPlaying
        case .imported: local.nowPlaying
        case .radio: radio.nowPlaying
        case .podcast: podcast.nowPlaying
        case .video: video.nowPlaying
        }
    }

    /// The Music app's Now Playing (never the radio's: the radio has its own screen).
    var musicNowPlaying: NowPlayingInfo? {
        switch source {
        case .account: accountNowPlaying
        case .imported: local.nowPlaying
        case .radio, .podcast, .video: nil
        }
    }

    var isRadio: Bool { source == .radio && radio.isOn }

    /// This app plays the current source itself (in-app account, imported songs), so
    /// it owns the lock screen's Now Playing, the remote commands and interruptions.
    /// The device account plays through ApplicationMusicPlayer, which does all of
    /// that by itself; publishing too would show two players.
    var appOwnsPlayback: Bool {
        source == .imported || source == .radio || source == .podcast || source == .video || accounts.current.kind == .web
    }

    /// The imported song's embedded cover (the account sources give a URL instead).
    var localArtwork: ClioImage? {
        if source == .imported { return local.artwork }
        // The system Music player's cover (library artwork cannot be downloaded by URL).
        // Until the song asked for is there, that is still the cover of the one before.
        if source == .account, startingSong == nil { return (accounts.current as? DeviceMusicBackend)?.systemArtworkImage }
        return nil
    }

    /// The rate the lock screen moves the time at (podcast 2X / ½X).
    var playbackRate: Double { source == .podcast ? podcast.rate : 1 }

    // MARK: Podcasts and Videos

    /// Stops what else plays (one source at a time, like the radio).
    private func takeOver(_ s: Source) {
        pendingSystemStart?.cancel()
        pendingSystemStart = nil
        // ownStarted already pauses Music when the policy knows it is playing.
        if !follow.state.systemPlaying, s != .account, accounts.current.nowPlaying?.isPlaying == true { accounts.current.pause() }
        if s != .imported { local.pause() }
        if s != .radio { radio.turnOff() }
        if s != .podcast, podcast.nowPlaying != nil { podcast.pause() }
        if s != .video, video.nowPlaying != nil { video.stop() }
        if s == .account {
            apply(.system(hasItem: true, isPlaying: true))
        } else {
            apply(.ownStarted(Self.followSource(for: s)))
        }
        userActed(intent: true)
    }

    func playPodcast(_ e: PodcastEpisode, in subscription: String) {
        takeOver(.podcast)
        podcast.repeatMode = repeatMode
        podcast.play(e, in: subscription)
    }

    func playVideos(_ list: [ImportedVideo], at i: Int) {
        takeOver(.video)
        video.play(list, at: i)
    }

    func playVideoPreview(_ item: AppleMusicVideoSource.Item) {
        takeOver(.video)
        video.playPreview(item)
    }

    // MARK: The user's presses (nano screens, lock screen, earphones)

    /// Plays `songs` from `index`. A list mixing both kinds plays the run of the
    /// tapped song's kind (the two players cannot share one queue).
    func play(_ songs: [MusicEntry], startAt index: Int) {
        guard songs.indices.contains(index) else { return }
        userActed(intent: true)
        let imported = ImportedSongLibrary.isImportedID(songs[index].id)
        radio.turnOff()
        if podcast.nowPlaying != nil { podcast.pause() }
        if video.nowPlaying != nil { video.stop() }
        let same = songs.filter { ImportedSongLibrary.isImportedID($0.id) == imported }
        let start = same.firstIndex { $0.id == songs[index].id } ?? 0
        if imported {
            if accounts.current.nowPlaying?.isPlaying == true { accounts.current.pause() }
            apply(.ownStarted(.imported))
            local.play(same, startAt: start)
        } else {
            local.pause()
            apply(.system(hasItem: true, isPlaying: true))
            accountQueue = same
            let number = beginStart(same[start])
            Task {
                do {
                    accounts.current.expectShuffle(shuffle)
                    try await accounts.current.play(same, startAt: start)
                    startAccepted(number)
                } catch {
                    startFailed(number, error)
                }
            }
        }
    }

    #if SELF_EDITION
    /// Takes over imported songs another player had, at the same place.
    func adopt(_ songs: [MusicEntry], startAt index: Int, from position: TimeInterval, playing: Bool) {
        guard songs.indices.contains(index) else { return }
        userActed(intent: playing)
        radio.turnOff()
        if podcast.nowPlaying != nil { podcast.pause() }
        if video.nowPlaying != nil { video.stop() }
        if accounts.current.nowPlaying?.isPlaying == true { accounts.current.pause() }
        apply(.ownStarted(.imported))
        local.play(songs, startAt: index, from: position, playing: playing)
        if !playing { apply(.ownPaused(.imported)) }
    }
    #endif

    /// The Shuffle row at the top of a song list (and Shake All): shuffle on, and
    /// the account starts at once in a lazy random order instead of building a
    /// 50,000-song queue (ticket H). Imported files keep their own player.
    func playShuffled(_ songs: [MusicEntry]) {
        guard !songs.isEmpty else { return }
        shuffle = true
        local.setModes(repeat: repeatMode, shuffle: true)
        userActed(intent: true)
        radio.turnOff()
        if podcast.nowPlaying != nil { podcast.pause() }
        if video.nowPlaying != nil { video.stop() }
        let pick = songs[Int.random(in: songs.indices)]
        if ImportedSongLibrary.isImportedID(pick.id) {
            let imported = songs.filter { ImportedSongLibrary.isImportedID($0.id) }
            guard !imported.isEmpty else { return }
            let start = imported.firstIndex { $0.id == pick.id } ?? Int.random(in: imported.indices)
            if accounts.current.nowPlaying?.isPlaying == true { accounts.current.pause() }
            apply(.ownStarted(.imported))
            accountQueue = []
            local.play(imported, startAt: start)
        } else {
            let accountSongs = songs.filter { !ImportedSongLibrary.isImportedID($0.id) }
            guard !accountSongs.isEmpty else { return }
            local.pause()
            apply(.system(hasItem: true, isPlaying: true))
            accountQueue = accountSongs
            let number = beginStart(nil)
            Task {
                do {
                    try await accounts.current.playShuffled(accountSongs)
                    startAccepted(number)
                } catch {
                    startFailed(number, error)
                }
            }
        }
    }

    // MARK: Tagged radio songs (ShazamKit)

    /// A Tagged Songs row tapped: play the song in Apple Music by its catalog id;
    /// when Apple Music cannot play it (no catalog id, not authorised, no
    /// subscription, offline), add it to the library instead.
    func playTaggedRadioSong(_ song: RadioSong) async {
        guard let id = song.appleMusicID else {
            accounts.showNotice(MusicNotice(text: "\(song.title) — \(song.artist): 沒有 Apple Music 目錄資料", kind: .warning))
            return
        }
        let backend = accounts.current
        if backend.access != .ready { await backend.authorize() }
        guard backend.access == .ready else {
            report(MusicBackendError(message: PlayerAccountStrings.noAccess))
            return
        }
        do {
            try await backend.playCatalogSong(id)
            takeOver(.account)
            accountQueue = []
            backend.setPlaybackModes(repeat: repeatMode, shuffle: shuffle)
            lastError = nil
        } catch {
            do {
                try await backend.addCatalogSongToLibrary(id)
                lastError = nil
                accounts.showNotice(MusicNotice(text: "已加入 Apple Music 資料庫：\(song.title)", kind: .info))
            } catch {
                report(error)
            }
        }
    }

    /// A playback failure is remembered and shown as a one-line nano notice; the
    /// subscription-expired state shows its own full screen (ticket H).
    private func report(_ error: Error) {
        lastError = error.localizedDescription
        if let e = error as? MusicBackendError {
            switch e.code {
            case .subscriptionExpired:
                return
            case .cloudOnlyOffline:
                accounts.showNotice(MusicNotice(text: e.message, kind: .warning))
            default:
                accounts.showNotice(MusicNotice(text: e.message, kind: .error))
            }
        } else {
            accounts.showNotice(MusicNotice(text: error.localizedDescription, kind: .error))
        }
    }

    func cycleRepeat() {
        repeatMode = repeatMode.next
        applyModes()
    }

    func toggleShuffle() {
        shuffle.toggle()
        applyModes()
    }

    private func applyModes() {
        switch source {
        case .account: accounts.current.setPlaybackModes(repeat: repeatMode, shuffle: shuffle)
        case .imported: local.setModes(repeat: repeatMode, shuffle: shuffle)
        case .podcast: podcast.repeatMode = repeatMode  // Podcast Now Playing shows repeat (no shuffle)
        case .radio, .video: break  // repeat/shuffle are music-only
        }
    }

    /// Shake to Shuffle (guide: "skip to a random song"; with nothing loaded, "play
    /// shuffled songs"). `allSongs` is only asked for when nothing is loaded.
    func shakeToShuffle(allSongs: () async -> [MusicEntry]) async {
        // While the radio plays, a shake does nothing (inferred: shuffling music
        // would silently stop the station).
        if source == .radio || source == .podcast || source == .video { return }
        userActed(intent: true)
        if nowPlaying != nil {
            shuffle = true
            switch source {
            case .account: accounts.current.shakeToRandom()
            case .imported: local.shakeToRandom()
            case .radio, .podcast, .video: break
            }
        } else {
            playShuffled(await allSongs())
        }
    }

    /// The music song loaded now, as a list entry (Genius seed, track list). An account
    /// song is found in the list it was played from; failing that, it is rebuilt from
    /// Now Playing's title, artist and album.
    var currentSong: MusicEntry? {
        switch source {
        case .radio, .podcast, .video: return nil
        case .imported: return local.currentEntry
        case .account:
            if let startingSong { return startingSong }
            if let entry = accounts.current.systemTrackEntry() { return entry }
            guard let n = accounts.current.nowPlaying else { return nil }
            if let e = accountQueue.first(where: { $0.title == n.title && $0.artist == n.artist }) { return e }
            return MusicEntry(id: "nowplaying:" + n.title, kind: .song, title: n.title, artist: n.artist, album: n.album,
                              isLibrary: false)
        }
    }

    /// The songs ⏭ would play next (Now Playing's up-next lines, after Zune HD).
    /// Radio, podcasts and video have none.
    func upNext(limit: Int) -> [MusicEntry] {
        switch source {
        case .radio, .podcast, .video: return []
        case .imported: return local.upNext(limit: limit)
        case .account:
            // The player's queue is still the one before.
            if isStarting { return [] }
            let system = accounts.current.systemUpNext(limit: limit)
            if !system.isEmpty || accounts.current.tracksSystemQueue { return system }
            guard let n = nowPlaying,
                  let i = accountQueue.firstIndex(where: { $0.title == n.title && $0.artist == n.artist }) else { return [] }
            return Array(accountQueue.dropFirst(i + 1).prefix(limit))
        }
    }

    /// Whether up next can be edited by hand (F9b, 2026-12-21).
    var upNextEditing: UpNextEditing {
        switch source {
        case .radio, .podcast, .video: return .hidden
        case .imported: return .available
        case .account: return isStarting ? .hidden : accounts.current.upNextEditing
        }
    }

    func moveUpNext(from: IndexSet, to: Int) {
        switch source {
        case .imported: local.moveUpNext(from: from, to: to)
        case .account: accounts.current.moveUpNext(from: from, to: to)
        default: break
        }
    }

    /// Tapping a song in up next plays it at once.
    func playUpNext(at offset: Int) {
        userActed(intent: true)
        switch source {
        case .imported: local.playUpNext(at: offset)
        case .account: accounts.current.playUpNext(at: offset)
        default: break
        }
    }

    /// Whether Play Next can take this song: the two players cannot share a queue.
    func canEnqueue(_ song: MusicEntry) -> Bool {
        guard song.kind != .artist, nowPlaying != nil else { return false }
        switch source {
        case .imported: return ImportedSongLibrary.isImportedID(song.id)
        case .account: return !ImportedSongLibrary.isImportedID(song.id)
        case .radio, .podcast, .video: return false
        }
    }

    func enqueue(_ songs: [MusicEntry], next: Bool) {
        let songs = songs.filter(canEnqueue)
        guard !songs.isEmpty else { return }
        if source == .imported { return local.enqueue(songs, next: next) }
        Task {
            do {
                var all: [MusicEntry] = []
                for e in songs { all += e.kind == .song ? [e] : try await accounts.current.children(of: e) }
                try await accounts.current.enqueue(all, next: next)
            } catch { report(error) }
        }
    }

    func takeOverQueue() async {
        guard source == .account else { return }
        do { try await accounts.current.takeOverQueue() } catch { report(error) }
    }

    func removeUpNext(at offsets: IndexSet) {
        switch source {
        case .imported: local.removeUpNext(at: offsets)
        case .account: accounts.current.removeUpNext(at: offsets)
        default: break
        }
    }

    /// "3 of 14": the song's place in the list being played.
    var trackNumber: (index: Int, count: Int)? {
        switch source {
        case .imported: return local.order.trackNumber
        case .radio, .podcast, .video: return nil
        case .account:
            if !isStarting, let position = accounts.current.systemTrackPosition() { return position }
            guard let n = nowPlaying, !accountQueue.isEmpty,
                  let i = accountQueue.firstIndex(where: { $0.title == n.title && $0.artist == n.artist }) else { return nil }
            return (i + 1, accountQueue.count)
        }
    }

    func togglePlayPause() {
        perform(nowPlaying?.isPlaying == true ? .pause : .resume)
        interruption.userActed()
    }

    /// Watch remote volume: the app's own playback volume (see `volume`).
    func setVolume(_ value: Double) {
        volume = WatchRemoteMapping.clampVolume(value)
        local.setVolume(volume)
        accounts.current.setVolume(volume)
    }

    func skipForward() { userActed(); perform(.next) }
    func skipBackward() { userActed(); perform(.previous) }

    /// Now Playing's ⏮: restarts a song that has played, else the previous song (Core
    /// `PlayerPreviousButton`; the Apple Music player's own "previous" always changes song).
    func previous() {
        _ = handle(.previousTrack)
    }

    func seek(to seconds: TimeInterval) { userActed(); perform(.seek(seconds)) }

    /// Plays a saved favourite on Radio (Siri, Shortcuts, widgets, Control Center):
    /// stops the music players first, then tunes through Radio's own path so its
    /// `onStart` keeps `source`, `playIntent` and interruptions in step.
    func playRadio(_ station: RadioStation) {
        userActed(intent: true)
        if accounts.current.nowPlaying?.isPlaying == true { accounts.current.pause() }
        local.pause()
        apply(.ownStarted(.radio))
        radio.tune(to: station)
    }

    /// A lock screen, Control Center or earphone command. False when nothing is loaded.
    @discardableResult
    func handle(_ command: RemoteCommand) -> Bool {
        guard let n = nowPlaying else { return false }
        if source == .radio {
            // Radio: play/pause is Live Pause; next/previous seek the next station (the
            // nano's Play/Pause button pressed twice, p.30); there is no position to drag.
            interruption.userActed()
            switch command {
            case .play: radio.resume()
            case .pause: radio.pause()
            case .togglePlayPause: radio.togglePause()
            case .nextTrack: radio.seek(forward: true)
            case .previousTrack: radio.seek(forward: false)
            case .changePosition: return false
            }
            playIntent = radio.isPlaying
            return true
        }
        if source == .podcast, case .previousTrack = command, staysInEpisode() {
            interruption.userActed()
            perform(.previous)
            return true
        }
        let action = NowPlayingRemote.action(for: command, isPlaying: n.isPlaying, elapsed: n.elapsed, duration: n.duration)
        interruption.userActed()
        perform(action)
        return true
    }

    private func userActed(intent: Bool? = nil) {
        interruption.userActed()
        if let intent { playIntent = intent }
    }

    private func perform(_ action: TransportAction) {
        switch action {
        case .none: break
        case .resume:
            playIntent = true
            if source == .account {
                apply(.system(hasItem: nowPlaying != nil, isPlaying: true))
            } else if let own = Self.ownFollowSource(for: source) {
                apply(.ownStarted(own))
            }
            // The start under way goes on by itself.
            if isStarting {
                start?.playing = true
                return
            }
            switch source {
            case .account: accounts.current.resume()
            case .imported: local.resume()
            case .radio: radio.resume()
            case .podcast: podcast.resume()
            case .video: video.resume()
            }
        case .pause:
            playIntent = false
            if isStarting { start?.playing = false }
            switch source {
            case .account: accounts.current.pause()
            case .imported: local.pause()
            case .radio: radio.pause()
            case .podcast: podcast.pause()
            case .video: video.pause()
            }
            if let own = Self.ownFollowSource(for: source) {
                apply(.ownPaused(own))
            }
        case .next:
            if skipWhileStarting(by: 1) { return }
            switch source {
            case .account: accounts.current.skipForward()
            case .imported: local.skipForward()
            case .radio: radio.seek(forward: true)
            case .podcast: podcast.skipForward()
            case .video: video.skipForward()
            }
        case .previous:
            if skipWhileStarting(by: -1) { return }
            switch source {
            case .account: accounts.current.skipBackward()
            case .imported: local.skipBackward()
            case .radio: radio.seek(forward: false)
            case .podcast: staysInEpisode() ? podcast.rewind15() : podcast.skipBackward()
            case .video: video.skipBackward()
            }
        case .restart: perform(.seek(0))
        case let .seek(t):
            switch source {
            case .account:
                // The player would move the song before the one asked for.
                if isStarting { return }
                accounts.current.seek(to: t)
                // The system player may report the new time late; count from it now.
                if systemAnchor != nil { systemAnchor = (max(0, t), Date()) }
            case .imported: local.seek(to: t)
            case .radio: break
            case .podcast: podcast.seek(to: t)
            case .video: video.seek(to: t)
            }
        }
    }

    /// Next and previous go from the song shown, not from the one the player
    /// still has. True when that was done here.
    private func skipWhileStarting(by step: Int) -> Bool {
        guard let startingSong else { return false }
        if !shuffle, let i = accountQueue.firstIndex(where: { $0.id == startingSong.id }),
           accountQueue.indices.contains(i + step) {
            play(accountQueue, startAt: i + step)
        }
        return true
    }

    // MARK: The system's events (from `PlayerNowPlayingBridge`, only while `appOwnsPlayback`)

    private var wasPlaying: Bool {
        playIntent && !(source == .imported && local.isFinished) && !(source == .podcast && podcast.isFinished)
            && !(source == .video && video.isFinished)
    }

    func interruptionBegan(by source: PlaybackInterruptionPolicy.Deactivation) {
        perform(interruption.began(wasPlaying: wasPlaying, by: source))
    }

    /// True when playback resumed.
    func interruptionEnded(shouldResume: Bool) -> Bool {
        let action = interruption.ended(shouldResume: shouldResume)
        perform(action)
        return action == .resume
    }

    func routeChanged(_ reason: AudioRouteChangeReason) {
        perform(AudioRoutePolicy.action(for: reason, isPlaying: wasPlaying))
    }

    /// Every player object died with the media server: rebuild, paused.
    func mediaServicesReset() {
        playIntent = false
        if source == .imported { local.rebuildAfterMediaReset() }
        if source == .radio { radio.mediaServicesReset() }
        if source == .podcast { podcast.rebuildAfterMediaReset() }
        if source == .video { video.rebuildAfterMediaReset() }
    }
}

/// The podcast episode or station in Now Playing, kept for the next launch.
/// One record for both: only the last one played comes back.
nonisolated struct ClioLastPlayed: Codable {
    enum Item: Codable {
        case episode(show: String, id: String)
        /// The whole station: it may be gone from the list by the next launch.
        case station(RadioStation)
    }

    var item: Item
    var at: TimeInterval

    private static let key = "cliopod.own.last"

    static func note(_ item: Item) {
        guard let data = try? JSONEncoder().encode(ClioLastPlayed(item: item, at: Date.now.timeIntervalSince1970)) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func load() -> ClioLastPlayed? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(ClioLastPlayed.self, from: $0) }
    }

    static func forget() { UserDefaults.standard.removeObject(forKey: key) }
}
