import Foundation
import Observation

#if !CLIO_STORE
/// The shared player the iPhone nano 6 replica is showing. The watch leaves this nil.
@MainActor
public protocol Nano6SharedNowPlaying: AnyObject {
    var elapsedNow: TimeInterval { get }
    var queuePosition: (index: Int, count: Int)? { get }
    func togglePlayPause()
    func next()
    func previous()
    func seek(to seconds: TimeInterval)
    func cycleRepeat()
    func toggleShuffle()
    func skipBackward30()
    func cycleSpeed()
}

#endif
@MainActor
@Observable
public final class PlayerOSStore {
    public var navigationStack: [PlayerRoute] = [] {
        didSet {
            // A shorter stack is a pop; a longer or replaced one moves forward.
            navigationDirection = navigationStack.count < oldValue.count ? .pop : .push
            // Going back past the place it began ends adding; what was picked is kept.
            if let draft = playlistDraft, navigationStack.count <= draft.depth { finishAddingToPlaylist() }
        }
    }
    /// Which way the stack last moved: the route slide reads it while the old screen
    /// leaves, so a pop slides out to the right and a push to the left.
    public private(set) var navigationDirection: PlayerNavigationDirection = .push
    public var springBoard = HomeSpringBoardModel()
    public var settings: PlayerSettings {
        didSet {
            persist()
            if settings.language != oldValue.language { rebuildCatalog() }
        }
    }
    /// One audio owner: music starting turns the radio off, and the radio starting
    /// pauses music (the nano's single playback source).
    ///
    /// Observation is split in two: the engine reports `elapsed` ten times a second, and
    /// only the views that show the time (`playbackElapsed`) need to update for that.
    /// A change to anything else notifies readers of `playback`.
    public var playback: PlaybackState {
        get {
            access(keyPath: \.playback)
            return _playback
        }
        set {
            let old = _playback
            if old.isEqualIgnoringElapsed(newValue) {
                _playback = newValue
            } else {
                withMutation(keyPath: \.playback) { _playback = newValue }
            }
            if old.elapsed != newValue.elapsed {
                withMutation(keyPath: \.playbackElapsed) {}
            }
            if newValue.isPlaying, !old.isPlaying, radio.isPlaying {
                radio.isPlaying = false
            }
        }
    }
    @ObservationIgnored private var _playback = PlaybackState()
    #if !CLIO_STORE
    /// The iPhone replica is showing the shared player. The local engine must not open a file.
    @ObservationIgnored public var holdsLocalEngine = false
    /// Transport for that shared player. Nil on the watch, and when the replica plays its own files.
    @ObservationIgnored public var sharedNowPlaying: (any Nano6SharedNowPlaying)?
    #endif
    /// Seconds into the current track; observe this, not `playback.elapsed`, to follow time.
    public var playbackElapsed: TimeInterval {
        access(keyPath: \.playbackElapsed)
        return _playback.elapsed
    }
    /// Songs synced to the watch (SwiftData in the app, loaded here).
    public var localLibrary = MusicLibrary.empty {
        didSet {
            rebuildCatalog()
            playback.refresh { [catalog] id in catalog.track(id: id) }
        }
    }
    /// The user's Apple Music library from MusicKit: browse-only on watchOS.
    public var appleMusicLibrary = MusicLibrary.empty {
        didSet { rebuildCatalog() }
    }
    public var appleMusicStatus: AppleMusicStatus = .notRequested
    /// Local and Apple Music merged, sorted and grouped for the music lists.
    public private(set) var catalog = MusicCatalog(library: .empty, language: .zhTW)
    /// Called when a play, rating or bookmark should be saved by the app.
    public var onLibraryEvent: (@MainActor (LibraryEvent) -> Void)?
    /// Called when a voice memo is saved, relabelled or deleted.
    public var onVoiceMemoEvent: (@MainActor (VoiceMemoEvent) -> Void)?
    public var radio = RadioState() {
        didSet {
            if radio.isPlaying, !oldValue.isPlaying, playback.isPlaying {
                saveBookmarkIfNeeded()
                playback.isPlaying = false
            }
        }
    }
    public var stopwatch = StopwatchState()
    public var timer = TimerState()
    public var fitness = FitnessState()
    public var voiceMemo = VoiceMemoState()
    /// Photos synced from the iPhone (the nano's Photo Database); empty until the first sync.
    public var photoLibrary = PhotoLibrary.empty
    public var clockTab: Int = 0 // 0 = Clock, 1 = Stopwatch, 2 = Timer
    /// `TSilverContextualMenuOverlayCntlr`: open contextual menu, if any.
    public var contextualMenu: ContextualMenuState?
    /// Songs being added to a playlist, while that is going on.
    public var playlistDraft: PlaylistDraft?
    /// The song Genius last started from.
    public var lastGeniusSeed: String?
    /// A one-button informational overlay above the current screen.
    public var informationalOverlay: InformationalOverlayState?
    /// Charging, low-battery or shutdown screen, when the system is in that mode.
    public var systemScreen: SystemScreen?
    /// First-run swipe/icon hint (`TSwipeHintOverlayCntlr`).
    public var isShowingFirstRunHint = false

    /// The stored 4-digit screen-lock passcode. Kept out of `settings` so that
    /// "Reset Settings" can never be used to drop the lock.
    public private(set) var passcode: String?
    /// `true` while the screen lock is engaged (`GotoLockedLayout`).
    public private(set) var isScreenLocked: Bool = false
    /// The passcode entry screen currently on screen, if any.
    public var passcodeSession: PasscodeSession?
    /// The separate 4-digit code that protects the volume limit
    /// (`TCVolumeLimitPasscodeCtlr`); nil when the limit is unlocked.
    public private(set) var volumeLimitPasscode: String?
    /// True while the volume limit may be changed in this session.
    public private(set) var volumeLimitUnlocked: Bool = true

    private let defaults: UserDefaults
    private static let settingsKey = PlayerPreferences.key("settings.v1", generation: 6)
    private static let iconsKey = PlayerPreferences.key("homeIcons.v1", generation: 6)
    private static let smallIconsKey = PlayerPreferences.key("smallIcons.v1", generation: 6)
    private static let passcodeKey = PlayerPreferences.key("passcode.v1", generation: 6)
    private static let volumeLimitPasscodeKey = PlayerPreferences.key("volumeLimitPasscode.v1", generation: 6)

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.settingsKey),
           let decoded = try? JSONDecoder().decode(PlayerSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = PlayerSettings()
        }
        if let data = defaults.data(forKey: Self.iconsKey),
           let icons = try? JSONDecoder().decode([PlayerAppID].self, from: data),
           !icons.isEmpty {
            self.springBoard.icons = icons
        }
        if defaults.object(forKey: Self.smallIconsKey) != nil {
            self.springBoard.useSmallIcons = defaults.bool(forKey: Self.smallIconsKey)
        }
        self.catalog = MusicCatalog(library: .empty, language: self.settings.language)
        self.radio.region = self.settings.radioRegion
        self.radio.livePauseEnabled = self.settings.radioLivePause
        self.passcode = defaults.string(forKey: Self.passcodeKey)
        self.volumeLimitPasscode = defaults.string(forKey: Self.volumeLimitPasscodeKey)
        self.volumeLimitUnlocked = self.volumeLimitPasscode == nil
        if self.settings.wakeToClock {
            self.navigationStack = [.clock]
        }
        // Waking a device whose screen lock is on shows the unlock screen first.
        if self.settings.requirePasscodeLock, self.passcode != nil {
            self.isScreenLocked = true
            self.passcodeSession = PasscodeSession(purpose: .unlock, current: self.passcode)
        }
    }

    // MARK: - Screen lock (TUnlockScreenCntlr / TInitialUnlockScreenCntlr / TSettingsPasscodeLockMenuCntlr)

    /// Engage the screen lock, as happens when the screen goes to sleep.
    public func lockScreen() {
        guard settings.requirePasscodeLock, passcode != nil, !isScreenLocked else { return }
        contextualMenu = nil
        informationalOverlay = nil
        isScreenLocked = true
        navigationStack = settings.wakeToClock ? [.clock] : []
        passcodeSession = PasscodeSession(purpose: .unlock, current: passcode)
    }

    /// Start a passcode flow from Settings.
    public func beginPasscode(_ purpose: PasscodePurpose) {
        guard !isScreenLocked else { return }
        passcodeSession = PasscodeSession(purpose: purpose, current: passcode)
    }

    /// Start the volume-limit lock or unlock flow.
    public func beginVolumeLimitPasscode(lock: Bool) {
        guard !isScreenLocked else { return }
        if lock {
            passcodeSession = PasscodeSession(purpose: .volumeLimitSet, current: nil)
        } else {
            passcodeSession = PasscodeSession(
                purpose: .volumeLimitUnlock, current: volumeLimitPasscode
            )
        }
    }

    /// The volume limit is a 0...1 fraction of full scale; clamp direct edits.
    public func setVolumeLimit(_ value: Double) {
        settings.volumeLimit = min(1.0, max(0.0, value))
    }

    @discardableResult
    public func passcodeTap(_ digit: Int) -> PasscodeOutcome {
        guard var session = passcodeSession else { return .pending }
        let outcome = session.tap(digit)
        passcodeSession = session
        apply(outcome)
        return outcome
    }

    @discardableResult
    public func passcodeDelete() -> PasscodeOutcome {
        guard var session = passcodeSession else { return .pending }
        let outcome = session.delete()
        passcodeSession = session
        apply(outcome)
        return outcome
    }

    /// Press and hold the delete key.
    @discardableResult
    public func passcodeHoldDelete() -> PasscodeOutcome {
        guard var session = passcodeSession else { return .pending }
        let outcome = session.holdDelete()
        passcodeSession = session
        apply(outcome)
        return outcome
    }

    /// Right-swipe back on a passcode screen. A locked screen cannot be dismissed this way.
    @discardableResult
    public func passcodeCancel() -> PasscodeOutcome {
        guard !isScreenLocked else { return .pending }
        passcodeSession = nil
        return .cancelled
    }

    private func apply(_ outcome: PasscodeOutcome) {
        switch outcome {
        case .pending:
            return
        case .unlocked:
            if passcodeSession?.purpose == .volumeLimitUnlock {
                volumeLimitUnlocked = true
            } else {
                isScreenLocked = false
            }
            passcodeSession = nil
        case let .set(code):
            if passcodeSession?.purpose == .volumeLimitSet {
                volumeLimitPasscode = code
                volumeLimitUnlocked = true
                persistVolumeLimitPasscode()
                passcodeSession = nil
            } else {
                passcode = code
                settings.requirePasscodeLock = true
                persistPasscode()
                passcodeSession = nil
            }
        case let .changed(code):
            passcode = code
            persistPasscode()
            passcodeSession = nil
        case .turnedOff:
            passcode = nil
            settings.requirePasscodeLock = false
            persistPasscode()
            passcodeSession = nil
        case .cancelled:
            // The unlock screen is not dismissible; every other flow leaves without a change.
            guard !isScreenLocked else { return }
            passcodeSession = nil
        }
    }

    private func persistPasscode() {
        if let passcode {
            defaults.set(passcode, forKey: Self.passcodeKey)
        } else {
            defaults.removeObject(forKey: Self.passcodeKey)
        }
    }

    private func persistVolumeLimitPasscode() {
        if let volumeLimitPasscode {
            defaults.set(volumeLimitPasscode, forKey: Self.volumeLimitPasscodeKey)
        } else {
            defaults.removeObject(forKey: Self.volumeLimitPasscodeKey)
        }
    }

    public var currentRoute: PlayerRoute? {
        navigationStack.last
    }

    public func openApp(_ app: PlayerAppID) {
        guard !springBoard.isEditing, !isScreenLocked else { return }
        switch app {
        case .clock: push(.clock)
        case .music: push(.musicMenu)
        case .playlists: push(.musicList(.playlists))
        case .artists: push(.musicList(.artists))
        case .albums: push(.musicList(.albums))
        case .songs: push(.musicList(.songs))
        case .genres: push(.musicList(.genres))
        case .composers: push(.musicList(.composers))
        case .podcasts: push(.musicList(.podcasts))
        case .audiobooks: push(.musicList(.audiobooks))
        case .itunesU: push(.musicList(.itunesU))
        case .geniusMixes: push(.musicList(.geniusMixes))
        case .nowPlaying: openNowPlaying()
        case .radio: push(.radio)
        case .fitness: push(.fitness)
        case .photos: push(.photos)
        case .voiceMemos: push(.voiceMemos)
        case .settings: push(.settings)
        }
    }

    // MARK: - Contextual overlay (TSilverContextualMenuOverlayCntlr)

    public func openContextualMenu(for track: MusicTrack) {
        guard !isScreenLocked else { return }
        contextualMenu = ContextualMenuState(kind: .track(track.id), title: track.displayTitle(settings.language))
        informationalOverlay = nil
    }

    // MARK: - Music (TMusicSongsCntlr / TNowPlayingCntlr)

    private func rebuildCatalog() {
        catalog = MusicCatalog(
            library: localLibrary.merged(withAppleMusic: appleMusicLibrary),
            language: settings.language
        )
    }

    /// Streams owned by the phone player have no file in the local library.
    @ObservationIgnored public var playEpisode: ((String) -> Bool)?

    /// Tap on a song in a list: play that list from the song. An Apple Music item
    /// cannot play on the watch and says so instead.
    @discardableResult
    public func playFromList(_ tracks: [MusicTrack], startAt index: Int) -> Bool {
        guard tracks.indices.contains(index) else { return false }
        let track = tracks[index]
        if track.isSpokenWord, playEpisode?(track.id) == true {
            push(.iphoneRemote)
            return true
        }
        guard track.isPlayable else {
            // watchOS has no MusicKit player: an Apple Music song plays on the iPhone
            // and the watch shows the remote. Without the iPhone, say why.
            if let queue = WatchRemoteMapping.appleMusicQueue(tracks, startAt: index),
               playAppleMusicOnPhone?(queue.songIDs, queue.startAt) == true {
                push(.iphoneRemote)
                return true
            }
            showNotOnWatch()
            return false
        }
        saveBookmarkIfNeeded()
        let resume = track.isSpokenWord ? (localLibrary.track(id: track.id)?.bookmark ?? 0) : 0
        playback.play(tracks, startAt: index, resumeAt: resume < track.duration - 1 ? resume : 0)
        push(.nowPlaying)
        return true
    }

    /// "Shuffle" at the top of the Songs list (user guide p.21).
    public func shuffleAllSongs() {
        let candidates = catalog.shuffleCandidates
        guard !candidates.isEmpty else {
            showNotOnWatch()
            return
        }
        saveBookmarkIfNeeded()
        playback.play(candidates, shuffled: true)
        push(.nowPlaying)
    }

    /// "Now Playing" on the Home screen with nothing loaded plays songs at random
    /// (user guide p.19); otherwise it resumes.
    public func openNowPlaying() {
        if playback.currentTrack == nil {
            guard !catalog.shuffleCandidates.isEmpty else {
                push(.nowPlaying)
                return
            }
            playback.play(catalog.shuffleCandidates, shuffled: true)
        } else if !playback.isPlaying {
            playback.isPlaying = true
        }
        push(.nowPlaying)
    }

    /// Sends an Apple Music queue to the iPhone (`WatchRemoteCommand.playAppleMusic`).
    /// Returns false when the iPhone app is not reachable. Set by the watch app.
    @ObservationIgnored public var playAppleMusicOnPhone: (([String], Int) -> Bool)?

    public func showNotOnWatch() {
        let zh = settings.language == .zhTW
        showInformationalOverlay(
            title: zh ? "無法播放" : "Can't Play",
            message: zh ? "這首歌不在手錶上。打開 iPhone 上的 App 即可在 iPhone 播放。"
                       : "This song isn't on the watch. Open the iPhone app to play it there."
        )
    }

    // MARK: - Voice memos (TVoiceMemoRecordCntlr / TVoiceMemoListCntlr)

    /// Record button: start (music pauses), pause, or resume.
    public func voiceMemoRecordButton() {
        if !voiceMemo.isRecording {
            saveBookmarkIfNeeded()
            playback.isPlaying = false
            radio.isPlaying = false
        }
        voiceMemo.toggleRecord()
    }

    public func voiceMemoStop() {
        if let memo = voiceMemo.stopAndSave() {
            onVoiceMemoEvent?(.saved(memo))
        }
    }

    /// "Label": step to the next of the six labels.
    public func cycleVoiceMemoLabel(id: String) {
        guard let memo = voiceMemo.memos.first(where: { $0.id == id }) else { return }
        voiceMemo.setTag(id: id, tag: memo.tag.next)
        if let updated = voiceMemo.memos.first(where: { $0.id == id }) {
            onVoiceMemoEvent?(.updated(updated))
        }
    }

    public func setVoiceMemoLabel(id: String, _ tag: VoiceMemoTag) {
        voiceMemo.setTag(id: id, tag: tag)
        if let updated = voiceMemo.memos.first(where: { $0.id == id }) { onVoiceMemoEvent?(.updated(updated)) }
    }

    public func deleteVoiceMemo(id: String) {
        if let removed = voiceMemo.deleteMemo(id: id) {
            onVoiceMemoEvent?(.deleted(removed))
        }
    }

    /// Play a memo from the list, or stop it if it is the one playing.
    public func toggleVoiceMemoPlayback(id: String) {
        guard !voiceMemo.isRecording else { return }
        if voiceMemo.playingMemoID == id {
            voiceMemo.playingMemoID = nil
        } else if voiceMemo.memos.contains(where: { $0.id == id }) {
            saveBookmarkIfNeeded()
            playback.isPlaying = false
            radio.isPlaying = false
            voiceMemo.playingMemoID = id
        }
    }

    /// The engine reached the end of a file: count the play (`item_stats`), then move on.
    public func playbackTrackDidFinish(at date: Date = Date()) {
        if let track = playback.currentTrack {
            localLibrary.recordPlay(id: track.id, at: date)
            if track.isSpokenWord { localLibrary.setBookmark(id: track.id, time: 0) }
            onLibraryEvent?(.played(id: track.id, at: date))
            if track.isSpokenWord { onLibraryEvent?(.bookmarked(id: track.id, time: 0)) }
        }
        playback.trackDidFinish()
    }

    public func rateCurrentTrack(_ stars: Int) {
        guard let track = playback.currentTrack else { return }
        let r = max(0, min(5, stars))
        playback.setRating(r)
        localLibrary.setRating(id: track.id, stars: r)
        onLibraryEvent?(.rated(id: track.id, stars: r))
    }

    /// Podcasts and audiobooks resume where they were left (user guide p.21).
    public func saveBookmarkIfNeeded() {
        guard let track = playback.currentTrack, track.isSpokenWord, playback.elapsed > 0 else { return }
        localLibrary.setBookmark(id: track.id, time: playback.elapsed)
        onLibraryEvent?(.bookmarked(id: track.id, time: playback.elapsed))
    }

    public func closeContextualMenu() {
        contextualMenu = nil
    }

    public func showInformationalOverlay(title: String, message: String) {
        guard !isScreenLocked else { return }
        informationalOverlay = InformationalOverlayState(title: title, message: message)
    }

    public func dismissInformationalOverlay() {
        informationalOverlay = nil
    }

    /// Show the one-time swipe hint unless a screenshot hook is driving the app.
    public func maybeShowFirstRunHint() {
        let debug = ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("-nano6Debug") }
        guard !debug, !isScreenLocked, !defaults.bool(forKey: PlayerPreferences.key("hint.shown", generation: 6)) else { return }
        isShowingFirstRunHint = true
    }

    public func dismissFirstRunHint() {
        isShowingFirstRunHint = false
        defaults.set(true, forKey: PlayerPreferences.key("hint.shown", generation: 6))
    }

    public func push(_ route: PlayerRoute) {
        guard !isScreenLocked else { return }
        contextualMenu = nil
        informationalOverlay = nil
        if navigationStack.last != route {
            navigationStack.append(route)
        }
    }

    @discardableResult
    public func pop() -> PlayerRoute? {
        guard !isScreenLocked else { return nil }
        guard !navigationStack.isEmpty else { return nil }
        return navigationStack.removeLast()
    }

    /// A page that gives way to the next one: going back does not return to it.
    public func replaceTop(with route: PlayerRoute) {
        guard !isScreenLocked, !navigationStack.isEmpty else { return }
        navigationStack[navigationStack.count - 1] = route
    }

    public func popToHome() {
        guard !isScreenLocked else { return }
        contextualMenu = nil
        informationalOverlay = nil
        navigationStack.removeAll()
    }

    /// Tune from a radio list, start the radio and return to the radio now-playing
    /// screen, the way `TRadioLocalStationsCntlr` / `TRadioPresetListCntlr` pop back
    /// after a selection.
    public func tuneRadio(to station: RadioStation) {
        radio.tune(to: station)
        radio.isPlaying = true
        if let idx = navigationStack.lastIndex(of: .radio) {
            navigationStack = Array(navigationStack.prefix(idx + 1))
        } else {
            navigationStack = [.radio]
        }
    }

    /// A song in Recent or Tagged Songs: tune to the station it was heard on, if it is
    /// still on the dial.
    @discardableResult
    public func tuneRadio(toStationOf song: RadioSong) -> Bool {
        guard let id = song.stationID, let station = radio.station(id: id) else { return false }
        tuneRadio(to: station)
        return true
    }

    public func cycleClockFace(by delta: Int) {
        let all = ClockFaceID.allCases
        guard let idx = all.firstIndex(of: settings.clockFace) else { return }
        let next = (idx + delta + all.count) % all.count
        settings.clockFace = all[next]
    }

    public func moveHomeIcon(_ icon: PlayerAppID, by delta: Int) {
        springBoard.moveIcon(icon, by: delta)
        persistSpringBoard()
    }

    /// An icon dragged to a place on a page.
    public func placeHomeIcon(_ icon: PlayerAppID, at index: Int) {
        guard let from = springBoard.icons.firstIndex(of: icon) else { return }
        moveHomeIcon(icon, by: index - from)
    }

    public func setHomeIconEnabled(_ icon: PlayerAppID, enabled: Bool) {
        springBoard.setIconEnabled(icon, enabled: enabled)
        persistSpringBoard()
    }

    public func setUseSmallIcons(_ small: Bool) {
        springBoard.useSmallIcons = small
        springBoard.currentPage = 0
        defaults.set(small, forKey: Self.smallIconsKey)
    }

    /// Settings > Reset Menu > Reset > language > Done. The screen lock is not a
    /// preference, so a reset never removes it; the volume-limit code is a playback
    /// preference and is cleared with the rest.
    public func performReset(language: PlayerLanguage) {
        resetAllSettings(language: language)
        navigationStack = [.settings]
    }

    public func resetAllSettings(language: PlayerLanguage? = nil) {
        var fresh = PlayerSettings()
        fresh.requirePasscodeLock = settings.requirePasscodeLock
        fresh.displayMode = settings.displayMode
        fresh.language = language ?? settings.language
        settings = fresh
        springBoard = HomeSpringBoardModel()
        defaults.removeObject(forKey: Self.iconsKey)
        defaults.removeObject(forKey: Self.smallIconsKey)
        volumeLimitPasscode = nil
        volumeLimitUnlocked = true
        persistVolumeLimitPasscode()
        radio.region = settings.radioRegion
        radio.livePauseEnabled = settings.radioLivePause
    }

    private func persistSpringBoard() {
        if let data = try? JSONEncoder().encode(springBoard.icons) {
            defaults.set(data, forKey: Self.iconsKey)
        }
    }

    /// Advances the clock-driven parts of the device. Music and voice-memo time come
    /// from the audio engine, not from here.
    // MARK: - Volume (Digital Crown on Now Playing; nano 6 volume buttons)

    /// Seconds the volume overlay stays on screen; 0 when hidden.
    public private(set) var volumeOverlayRemaining: TimeInterval = 0
    public var isShowingVolumeOverlay: Bool { volumeOverlayRemaining > 0 }

    /// Digital Crown on Now Playing: one quarter turn is 1/16 of full scale, as on the
    /// iPhone remote. The volume never goes above Settings › Volume Limit.
    public func adjustPlaybackVolume(quarterTurns: Int) {
        guard quarterTurns != 0, !isScreenLocked else { return }
        let stepped = WatchRemoteMapping.steppedVolume(from: playback.volume, steps: quarterTurns)
        playback.volume = min(stepped, settings.volumeLimit)
        volumeOverlayRemaining = PlayerTransitions.volumeOverlayHold
    }

    /// The volume overlay, without changing the stored playback volume.
    public func showVolumeOverlay() {
        guard !isScreenLocked else { return }
        volumeOverlayRemaining = PlayerTransitions.volumeOverlayHold
    }

    /// `clocksRun` false: the app keeps the stopwatch and the timer by date itself.
    public func tick(dt: TimeInterval, clocksRun: Bool = true) {
        if volumeOverlayRemaining > 0 { volumeOverlayRemaining = max(0, volumeOverlayRemaining - dt) }
        // Only a running stopwatch or timer is written: any write to an observed property
        // re-evaluates every view that reads it, even when the value does not change.
        if clocksRun, stopwatch.isRunning { stopwatch.tick(dt: dt) }
        if clocksRun, timer.isRunning { timer.tick(dt: dt) }
        if timer.didTriggerSleep {
            timer.didTriggerSleep = false
            saveBookmarkIfNeeded()
            playback.isPlaying = false
            radio.isPlaying = false
            if settings.wakeToClock {
                navigationStack = [.clock]
                clockTab = 0
            }
        }
    }

    public func appTitle(_ app: PlayerAppID) -> String {
        settings.language == .zhTW ? app.titleZhTW : app.title
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: Self.settingsKey)
        }
    }
}

#if !CLIO_STORE
public typealias NanoOSStore = PlayerOSStore
#endif
