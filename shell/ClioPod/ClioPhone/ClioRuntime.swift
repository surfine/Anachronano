import MusicKit
import Foundation
import NanoOnWatchCore
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// A composer or performer tapped in Now Playing: the music page lists
/// their songs, and going back returns to Now Playing.
struct ClioLibraryJump: Equatable {
    let name: String
    let composer: Bool
    let id = UUID()
}

/// A page in a navigation stack. The model names the pages and the stacks show
/// them; a page never registers its own next page. When it did, opening search
/// could freeze the app: registering updates the stack, the stack hands its
/// pages over again, and the page registers again, without end.
nonisolated enum ClioStep: Hashable {
    case word(ClioRoute)
    case search
    case setting(String)
    case markedPhotos
}

/// Counts down and pauses the podcast at the end.
@MainActor
@Observable
final class ClioSleepTimer {
    private(set) var endDate: Date?
    private(set) var chosenMinutes: Int?
    @ObservationIgnored private var task: Task<Void, Never>?

    var isActive: Bool { endDate != nil }

    func set(minutes: Int?, fire: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = nil
        chosenMinutes = minutes
        guard let minutes else { endDate = nil; return }
        let end = Date().addingTimeInterval(TimeInterval(minutes * 60))
        endDate = end
        task = Task { [weak self] in
            let wait = end.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.endDate = nil
                self?.chosenMinutes = nil
                fire()
            }
        }
    }

    func cancel() { set(minutes: nil) { } }
}

/// The objects ClioPod's iPhone screens, widgets (through App Intents) and the
/// share/import pipeline share. Mirrors the original app's runtime but builds the
/// ClioPod clock, fitness and demo stand-ins.
@MainActor
@Observable
final class ClioRuntime {
    static let shared = ClioRuntime()

    let imported: ImportedSongStore
    let accounts: MusicAccountModel
    let radio: PlayerRadio
    let local: ImportedSongPlayer
    let playback: PlayerPlayback
    let clock: ClioClockModel
    let fitness: ClioFitnessModel
    let sleepTimer = ClioSleepTimer()
    let podcasts = PlayerPodcastModel.shared
    let photos = PlayerPhotoLibrary.shared
    let videos = ImportedVideoStore.shared
    #if os(iOS)
    let watchSync = PhoneSyncModel()
    @ObservationIgnored private(set) lazy var memos = makeMemos()
    #endif

    var navigationPath: [ClioRoute] = [] {
        didSet {
            guard navigationPath.last != oldValue.last else { return }
            drafts = ClioDrafts()
            places.forget()
        }
    }
    let front = ClioFront()
    private(set) var drafts = ClioDrafts()
    let places = ClioPlaces()
    /// The row of pages on wide windows, and where the library stands in it.
    let spread = ClioSpread()
    let libraryTrail = ClioLibraryTrail()
    /// The show whose episodes are open: under its row, or beside the list of
    /// shows. There, the first show's until one is picked.
    var podcastShow: String?
    var route: ClioRoute {
        get { navigationPath.last ?? .home }
        set {
            if newValue == .home {
                navigationPath = []
            } else if navigationPath.last != newValue {
                navigationPath = [newValue]
            }
        }
    }
    var showNowPlaying = false

    /// Everything over Home while the window shows one page at a time.
    var steps: [ClioStep] {
        get { navigationPath.flatMap { [.word($0)] + steps(over: $0) } }
        set {
            let words = newValue.compactMap { if case .word(let route) = $0 { route } else { nil } }
            if words != navigationPath { navigationPath = words }
            keepSteps(newValue)
        }
    }

    /// What is open over one word's page.
    func steps(over route: ClioRoute) -> [ClioStep] {
        switch route {
        case .library: libraryTrail.showSearch ? [.search] : []
        case .photos: ClioPhotoTriage.shared.showsMarked ? [.markedPhotos] : []
        case .settings: settingsPath.map(ClioStep.setting)
        default: []
        }
    }

    /// How deep the reader went by hand in the lit word's pages; Home is 0.
    var chosenDepth: Int {
        switch spread.word {
        case .music: libraryTrail.chosenDepth
        case .podcasts: podcastShow == nil ? 1 : 2
        case .settings: settingsPath.isEmpty ? 1 : 2
        default: 1
        }
    }

    /// The reader went back in a stack: what is no longer in it is closed.
    func keepSteps(_ steps: [ClioStep]) {
        if libraryTrail.showSearch, !steps.contains(.search) { libraryTrail.showSearch = false }
        if ClioPhotoTriage.shared.showsMarked, !steps.contains(.markedPhotos) { ClioPhotoTriage.shared.showsMarked = false }
        let settings = steps.compactMap { if case .setting(let page) = $0 { page } else { nil } }
        if settings != settingsPath { settingsPath = settings }
    }

    /// ⇧⌘N: a keyboard command is answered at once, without motion.
    func toggleNowPlayingAtOnce() {
        ClioQuiet.perform { showNowPlaying.toggle() }
    }

    var libraryJump: ClioLibraryJump?
    /// An album, artist or playlist to open on the music page (the other face had it open).
    var libraryEntry: MusicEntry?
    /// A list made elsewhere for the music page to open.
    var libraryDrill: ClioLibraryView.Drill?
    /// Height of the window, for gestures that travel the whole screen.
    var screenHeight: CGFloat = 852
    var nowPlayingTab = 0
    var lastMessage: String?
    /// A short line shown over any screen for a few seconds (Pass, Ice).
    var toast: String?
    var photosTab = 0
    /// The open settings page, and the page About opened over it.
    var settingsPath: [String] = []
    var clockTab = 0
    /// A passed artist: Now Playing opens Mixview once their songs start.
    var openMixview = false
    /// The songs music was last started from, in their own order.
    private(set) var playedList: [MusicEntry] = []
    /// Shuffle by work is on: ClioPod ordered the queue itself so a work's
    /// movements stay together and in order (the system's shuffle would
    /// scatter them).
    private(set) var workShuffle = false
    /// What the shuffle control shows.
    var shuffleOn: Bool { playback.shuffle || workShuffle }

    /// What the root view and the Playback menu ask about the player.
    /// `playback.nowPlaying` is a new value every second; this changes only
    /// when an answer does. The root view presents Now Playing, and drawing it
    /// again ends a pull that is closing Now Playing (measured 2026-12-23).
    struct Player: Equatable {
        /// Something is in the mini player.
        var isShown = false
        var isPlaying = false
        var canSaveMoment = false
    }
    private(set) var player = Player()

    @ObservationIgnored private var started = false
    @ObservationIgnored private var lightWatch: Task<Void, Never>?
    @ObservationIgnored private var lastLightKey = ""
    /// The light on screen and the track it belongs to, for the watch.
    @ObservationIgnored private var playingLight: (seed: String, stops: [String])?

    private init() {
        ClioAppText.configure()
        imported = .shared
        accounts = MusicAccountModel(demo: ClioDebug.nowPlaying || ClioDebug.isDemo)
        radio = PlayerRadio()
        local = ImportedSongPlayer(store: .shared)
        playback = PlayerPlayback(accounts: accounts, local: local, radio: radio)
        #if os(iOS)
        watchSync.attach(playback: playback)
        #endif
        clock = .shared
        clock.stopMusic = { [playback] in
            if playback.nowPlaying?.isPlaying == true { _ = playback.handle(.pause) }
        }
        fitness = ClioFitnessModel()
        applyDebugLaunch()
        startPlayerWatch()
        startTranscriptWatch()
    }

    private func applyDebugLaunch() {
        #if DEBUG
        if ClioDebug.isDemo {
            radio.loadClioDemoStations()
            podcasts.seedClioDemoIfNeeded()
        }
        if ClioDebug.clockDemo { clock.loadDemo() }
        if let r = ClioDebug.route {
            if let route = ClioRoute(rawValue: r) { self.route = route }
            else if r == "music" { self.route = .library }
            else if r == "home" { self.route = .home }
        }
        #if os(iOS)
        if ClioDebug.nowPlaying && !ClioDebug.staysHome { showNowPlaying = true }
        #endif
        let sleep = UserDefaults.standard.integer(forKey: "clioDemoSleep")
        if sleep > 0 { sleepTimer.set(minutes: sleep) { [weak self] in _ = self?.playback.handle(.pause) } }
        #if os(iOS)
        if ClioDebug.keepsAwake { UIApplication.shared.isIdleTimerDisabled = true }
        #endif
        if ClioDebug.systemDemo != nil { showNowPlaying = true }
        if ClioDebug.secondTab { nowPlayingTab = 1 }
        if ClioDebug.lyrics { showLyricsOnLaunch = true }
        if let s = ClioDebug.settingValue {
            if s == "about" { settingsPath = ["about"] }
            if s == "english" { settingsPath = ["about"] }
        }
        #endif
    }

    #if DEBUG
    var showLyricsOnLaunch = false
    #endif

    /// Before the first screen: the tokens and tips every request and page needs.
    static func prepareLaunch() {
        ClioMusicToken.install()
        ClioTips.configure()
    }

    func start() async {
        guard !started else { return }
        started = true
#if os(iOS)
        #if !PUBLIC_EDITION
        PlayerIncoming.shared.passReceiver = { [weak self] url in self?.receivePass(from: url) ?? false }
        watchSync.remote.onPlayPass = { [weak self] token in
            guard let pass = PassPayload.decode(token) else { return }
            Task { await self?.playPass(pass) }
        }
        watchSync.remote.onSaveMoment = { [weak self] request in
            Task { await self?.saveMoment(fromWatch: request) }
        }
        #endif
        watchSync.remote.shuffleProvider = { [weak self] in self?.shuffleOn ?? false }
        watchSync.remote.onToggleShuffle = { [weak self] in self?.toggleShuffle() }
        watchSync.remote.sleepMinutesProvider = { [weak self] in self?.sleepTimer.chosenMinutes }
        watchSync.remote.onSetSleepTimer = { [weak self] minutes in
            guard let self else { return }
            self.sleepTimer.set(minutes: minutes) { [weak self] in
                _ = self?.playback.handle(.pause)
            }
        }
        watchSync.remote.upNextProvider = { playback in
            let next = playback.upNext(limit: 25)
            let items = next.map { WatchUpNextItem(id: $0.id, title: $0.title, artist: $0.artist) }
            return (items, playback.upNextEditing == .available && !items.isEmpty)
        }
        watchSync.remote.onRemoveUpNext = { [weak self] index in
            self?.playback.removeUpNext(at: [index])
        }
        watchSync.remote.onPlayUpNext = { [weak self] index in
            guard let self else { return }
            // In its own queue, so the songs past the 25 shown still follow.
            if self.playback.upNextEditing == .available { return self.playback.playUpNext(at: index) }
            let next = self.playback.upNext(limit: 25)
            guard next.indices.contains(index) else { return }
            self.playback.play(Array(next[index...]), startAt: 0)
        }
        watchSync.remote.onPlayQuickplay = { [weak self] id in
            guard let self,
                  let item = (ClioQuickplay.shared.pins + ClioQuickplay.shared.history).first(where: { $0.id == id }) else { return }
            self.playQuickplay(item)
        }
        #if !PUBLIC_EDITION
        watchSync.remote.onPlayMoment = { [weak self] id in
            guard let self,
                  let moment = ClioMoments.shared.moments.first(where: { $0.id == id }) else { return }
            Task { await self.playMoment(moment) }
        }
        #endif
        watchSync.remote.onRequestCatalog = { [weak self] in
            self?.accounts.publishNow()
        }
        watchSync.remote.onSearchAppleMusic = { [weak self] query in
            self?.searchAppleMusicFromWatch(query)
        }
        watchSync.remote.onSubscribePodcast = { [weak self] feedURL, subscribe in
            self?.watchPodcastSubscription(feedURL: feedURL, subscribe: subscribe)
        }
        watchSync.remote.onEpisodePlayed = { [weak self] feed, episode in
            self?.take([ClioEpisodeMark(feed: feed, episode: episode, position: 0, played: true, at: .now)])
        }
        watchSync.remote.onRequestPhotos = { [weak self] in
            guard let self else { return }
            Task { await ClioWatchCarry.shared.sendPhotoLibrary(self.photos, triage: .shared, sync: self.watchSync) }
        }
        watchSync.remote.onRequestPhotoPreview = { [weak self] id in
            guard let self else { return }
            Task { await ClioWatchCarry.shared.sendPhotoPreview(id: id, library: self.photos, sync: self.watchSync) }
        }
        watchSync.remote.onPhotoFavorite = { [weak self] id, on in
            guard let self else { return }
            let triage = ClioPhotoTriage.shared
            if triage.isFavorite(id, in: self.photos) != on { triage.toggleFavorite(id, in: self.photos) }
            Task { await ClioWatchCarry.shared.sendPhotoLibrary(self.photos, triage: triage, sync: self.watchSync) }
        }
        watchSync.remote.onPhotoMark = { [weak self] id, marked in
            guard self != nil else { return }
            let triage = ClioPhotoTriage.shared
            if marked { triage.mark(id) } else { triage.unmark(id) }
        }
        watchSync.remote.onRequestVideos = { [weak self] in
            guard let self else { return }
            Task { await ClioWatchCarry.shared.sendVideos(self.videos, sync: self.watchSync) }
        }
        watchSync.remote.onPlayVideo = { [weak self] id in
            guard let self, let index = self.videos.videos.firstIndex(where: { $0.id == id }) else { return }
            self.navigationPath = [.videos]
            self.playVideos(at: index)
            self.front.showsVideo = true
        }
        watchSync.remote.onRequestVideoTransfer = { [weak self] id in
            guard let self, !ClioWatchCarry.shared.transferVideo(id: id, store: self.videos, sync: self.watchSync) else { return }
            self.lastMessage = String(localized: "This video is no longer on the iPhone.")
        }
        watchSync.remote.lightProvider = { [weak self] info in
            guard let light = self?.playingLight,
                  light.seed == ClioArtwork.seed(title: info.title, artist: info.artist, album: info.album) else { return nil }
            return light.stops
        }
        watchSync.remote.translationsProvider = { info in
            ClioLyricsView.cachedTranslations(title: info.title, artist: info.artist, album: info.album)
        }
        watchSync.remote.transcriptProvider = { [weak self] _, isPodcast in
            guard let self, isPodcast, self.playback.source == .podcast,
                  let episode = self.playback.podcast.episode else { return nil }
            return ClioTranscriptStore.shared.forWatch(episode.id)
        }
        watchSync.remote.onRequestTranscript = { [weak self] id, position in
            guard !id.isEmpty else { return ClioTranscriptStore.shared.watchLooks() }
            guard let self, let (episode, show) = ClioWatchCarry.shared.episode(id: id, in: self.podcasts.library) else { return }
            ClioTranscriptStore.shared.serve(episode, show: show.title, as: id, position: position) { [weak self] part in
                _ = self?.watchSync.transport.sendOrQueueRemote(.transcript(part))
            }
        }
        // One player, two screens (12-20 H4): the watch shows every source,
        // the lyrics line by line, and can pass what plays.
        // A classical movement shows as its work, then the movement and the
        // composer, on the watch and in the widgets.
        watchSync.remote.nowPlayingSource = { $0.nowPlaying?.compactClassical }
        PlayerNowPlayingSnapshot.displayTransform = { $0.compactClassical }
        watchSync.remote.isLive = { $0.isRadio }
        watchSync.remote.elapsedNow = { $0.elapsedForDisplay(at: .now) }
        // The widget's lyric lines come from the same place as the watch's.
        PlayerNowPlayingSnapshot.lyricsProvider = { [weak self] info in
            let lyrics = self?.watchSync.remote.lyricsProvider?(info)
            ClioBookletFontPack.shared.prepare(for: info.title + info.artist + (lyrics?.lines.map(\.text).joined() ?? ""))
            return lyrics
        }
        watchSync.remote.lyricsProvider = { [weak self] info in
            #if DEBUG
            if ClioDebug.isDemo, self?.playback.currentSong?.id != ClioCarol.id {
                return ClioDemoData.lyrics(for: info.title).map(ClioDemoData.timed)
            }
            #endif
            let store = ClioLyricsStore.shared
            let embedded = self?.playback.currentSong.flatMap { SongDetailsLoader.details(songID: $0.id)?.lyrics }
            switch store.state(title: info.title, artist: info.artist, duration: info.duration, embedded: embedded) {
            case let .ready(lyrics, _)?:
                if !lyrics.isSynced {
                    let song = self?.playback.currentSong?.id
                    Task { @MainActor in
                        ClioLyricsTiming.shared.want(lyrics, song: song, title: info.title, artist: info.artist, duration: info.duration)
                    }
                }
                return lyrics
            case nil:
                // Not asked for yet (Now Playing is closed): ask, the watch gets them when they come.
                Task { @MainActor in store.request(title: info.title, artist: info.artist, duration: info.duration, album: info.album, priority: true) }
                return nil
            default:
                return nil
            }
        }
        #if !PUBLIC_EDITION
        watchSync.remote.passProvider = { [weak self] in
            guard let self, case .success(let p) = await ClioPassMaker.nowPlayingPass(runtime: self) else { return nil }
            return p.encoded()
        }
        #endif
        accounts.publish = { [transport = watchSync.transport] in transport.publishCatalog($0) }
        watchSync.onWatchReachable = { [weak self] in
            guard let self else { return }
            ClioWatchCarry.shared.sendPodcasts(self.podcasts.library, sync: self.watchSync)
            self.sendPinnedStationsToWatch()
            Task { [weak self] in
                guard let self else { return }
                await ClioWatchCarry.shared.sendPhotoLibrary(self.photos, triage: .shared, sync: self.watchSync)
                await ClioWatchCarry.shared.sendVideos(self.videos, sync: self.watchSync)
            }
        }
#endif
        // 補充 1: read the system player's current track, queue, time and state.
        accounts.current.refreshSystemState()
        #if DEBUG
        if ClioDebug.isDemo { radio.loadClioDemoStations() }
        #endif
        if route == .podcasts { await podcasts.refreshAll(manual: false) }
        await drainShared()
        startLightWatch()
        // The system player's state arrives a moment after it is asked for.
        for _ in 0..<6 where accounts.current.nowPlaying == nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let lastPlaying = max(UserDefaults.standard.double(forKey: Self.lastPlayingKey),
                              playback.restoreLast() ?? 0)
        startPlayingWatch()
        #if os(iOS) && !PUBLIC_EDITION
        startPlaces()
        #endif
        #if DEBUG
        if ClioDebug.isDemo {
            let songs = await accounts.library.songs()
            StarStore.shared.learn(Dictionary(songs.prefix(6).enumerated().map { (StarRatings.key($0.element), [5, 4, 5, 3, 4, 2][$0.offset]) },
                                              uniquingKeysWith: { a, _ in a }))
        }
        #endif
        #if !PUBLIC_EDITION
        if !ClioDebug.isDemo { StarStore.shared.start { ClioPlaceShelf.shared.allowsCloud } }
        #endif
        await openOnNowPlayingIfPlaying(lastPlaying: lastPlaying)
        #if os(iOS)
        // The episode hooks must be in place before the first sync plan, or that
        // plan would take the carried episodes off the watch.
        _ = ClioWatchCarry.shared
        Task {
            await watchSync.start()
            #if !PUBLIC_EDITION
            ClioIce.shared.sendToWatch()
            #endif
            sendPinnedStationsToWatch()
            accounts.schedulePublish(force: true)
            ClioWatchCarry.shared.sendPodcasts(podcasts.library, sync: watchSync)
            Task { [weak self] in
                guard let self else { return }
                await ClioWatchCarry.shared.sendPhotoLibrary(self.photos, triage: .shared, sync: self.watchSync)
                await ClioWatchCarry.shared.sendVideos(self.videos, sync: self.watchSync)
            }
            await ClioWatchCarry.shared.refresh(podcasts: podcasts.library, sync: watchSync)
        }
        #endif
        #if DEBUG
        if let probe = UserDefaults.standard.string(forKey: "clioMixProbe") { Task { await mixProbe(probe) } }
        #if os(iOS)
        if let probe = UserDefaults.standard.string(forKey: "clioQueueProbe"), let device = accounts.current as? DeviceMusicBackend {
            Task { await device.queueProbe(probe) }
        }
        #endif
        if let probe = UserDefaults.standard.string(forKey: "clioRadioProbe") { Task { await radioProbe(probe) } }
        if let probe = UserDefaults.standard.string(forKey: "clioLyricsProbe") { Task { await lyricsProbe(probe) } }
        if ClioDebug.isDemo {
            await seedDemoQuickplay()
            #if os(iOS) && !PUBLIC_EDITION
            ClioIce.shared.seedDemo()
            #endif
        }
        await applySystemDemoIfNeeded()
        if ClioDebug.paused, playback.musicNowPlaying?.isPlaying == true { playback.togglePlayPause() }
        #endif
        await updateNowPlayingLight()
    }

    #if DEBUG
    /// The station across launches, on a phone (`-clioRadioProbe play|state|resume`):
    /// play a real station, relaunch with `state`, then `resume`.
    private func radioProbe(_ what: String) async {
        func say(_ tag: String) {
            let line = "\(tag) source=\(playback.source) station=\(radio.currentStation?.name ?? "-") on=\(radio.isOn) paused=\(radio.isPaused) connected=\(radio.isConnected) recorded=\(Int(radio.recorded)) nowPlaying=\(showNowPlaying)"
            FileHandle.standardError.write(Data(("CLIO-RADIO " + line + "\n").utf8))
        }
        say("start")
        if what == "play" {
            if let station = radio.state.dialStations.last { playRadio(station) }
        } else if what == "resume" {
            playback.togglePlayPause()
        }
        for i in 1...4 {
            try? await Task.sleep(for: .seconds(3))
            say("t\(i * 3)")
        }
    }
    #endif

    // MARK: Opening screen (12-20 I7)

    /// Something played since ClioPod was opened (`publishPlace`).
    @ObservationIgnored var hasPlayedHere = false

    private static let lastPlayingKey = "clioLastPlayingAt"
    /// Paused for less than this, ClioPod still opens on Now Playing.
    private static let recentlyPlaying: TimeInterval = 10 * 60

    /// The words of an episode start with it, not with the page that shows them.
    private func startTranscriptWatch() {
        let playback = self.playback, podcasts = self.podcasts
        Task {
            for await _ in Observations({ playback.source == .podcast ? playback.podcast.episode?.id : nil }) {
                let episode = playback.source == .podcast ? playback.podcast.episode : nil
                let show = playback.podcast.subscriptionID.flatMap { podcasts.library.subscription($0) }
                ClioTranscriptStore.shared.play(episode, show: show.map { "\($0.title) \($0.author)" } ?? "", player: playback.podcast)
            }
        }
    }

    private func startPlayerWatch() {
        let read: @MainActor () -> Player = { [playback, weak self] in
            Player(isShown: playback.nowPlaying != nil && playback.source != .video,
                   isPlaying: playback.nowPlaying?.isPlaying == true,
                   canSaveMoment: self?.canSaveMoment ?? false)
        }
        player = read()
        Task { [weak self] in
            for await now in Observations({ read() }) {
                guard let self else { return }
                if now != player { player = now }
            }
        }
    }

    /// Notes when something last played, so a launch soon after a pause
    /// still opens where the music is.
    private func startPlayingWatch() {
        let playback = self.playback
        Task {
            // The same answer comes with every second of a song. It is noted
            // when music starts, once a minute, and when it stops: every write
            // to the defaults runs the app's body again (`@AppStorage` there).
            let updates = Observations { playback.nowPlaying?.isPlaying ?? false }
            var was = false
            var noted = Date.distantPast
            for await playing in updates {
                if playing != was || (playing && noted.timeIntervalSinceNow < -60) {
                    noted = .now
                    UserDefaults.standard.set(noted.timeIntervalSince1970, forKey: Self.lastPlayingKey)
                }
                was = playing
            }
        }
    }

    /// As on the watch: something playing, or paused a moment ago, and
    /// ClioPod opens on Now Playing, with Home one swipe down. Only at launch,
    /// and only when nothing else (a link, a widget) chose the screen.
    private func openOnNowPlayingIfPlaying(lastPlaying last: TimeInterval) async {
        guard route == .home, !showNowPlaying else { return }
        #if DEBUG
        if ClioDebug.route != nil { return }
        #endif
        guard let info = playback.nowPlaying, playback.source != .video, route == .home, !showNowPlaying, !ClioDebug.staysHome else { return }
        let recent = last > 0 && Date.now.timeIntervalSince1970 - last < Self.recentlyPlaying
        guard info.isPlaying || recent else { return }
        ClioQuiet.perform { showNowPlaying = true }
    }

    // MARK: Light snapshot (App Group)

    /// Watches the playback snapshot and publishes the computed light (six
    /// stops + source ID) to the App Group so widgets, Live Activities and the
    /// watch read one light without sampling artwork again.
    private func startLightWatch() {
        lightWatch?.cancel()
        let playback = self.playback
        lightWatch = Task { [weak self] in
            let updates = Observations {
                let sourceTag: String = switch playback.source {
                case .account: "account"
                case .imported: "imported"
                case .radio: "radio"
                case .podcast: "podcast"
                case .video: "video"
                }
                return "\(playback.nowPlaying?.title ?? "" )|\(playback.nowPlaying?.artist ?? "")|\(playback.nowPlaying?.album ?? "")|\(playback.nowPlaying?.artworkURL?.absoluteString ?? "")|\(playback.localArtwork != nil ? "1" : "0")|\(sourceTag)"
            }
            for await _ in updates {
                await self?.updateNowPlayingLight()
            }
        }
    }

    private func updateNowPlayingLight() async {
        let source = playback.source
        guard let info = playback.nowPlaying else {
            let preset: ClioLightName
            switch source {
            case .radio: preset = ClioClockLight.radioPreset(for: Date())
            case .podcast: preset = .dusk
            case .video: preset = .night
            default: preset = .dawn
            }
            let key = preset.rawValue + preset.stops.joined()
            guard key != lastLightKey else { return }
            lastLightKey = key
            ClioLightStore.savePreset(preset)
            ClioWidgetKinds.reloadNowPlaying()
            return
        }
        let seed = ClioArtwork.seed(title: info.title, artist: info.artist, album: info.album)
        let trackID: String = {
            if let song = playback.currentSong, !song.id.isEmpty { return song.id }
            return "track:\(seed)"
        }()
        var sourceID = trackID
        var palette: ClioLightPalette
        switch source {
        case .radio:
            let preset = ClioClockLight.radioPreset(for: Date())
            sourceID = preset.rawValue
            palette = preset.palette
        case .video:
            sourceID = ClioLightName.night.rawValue
            palette = ClioLightName.night.palette
        case .account, .imported, .podcast:
            palette = ClioLightSampler.palette(seed: seed, cacheKey: seed)
            if let local = playback.localArtwork,
               let sampled = ClioLightSampler.palette(from: local, cacheKey: trackID) {
                palette = sampled
            } else if let url = info.artworkURL, url.scheme?.hasPrefix("http") == true,
                      let (data, _) = try? await URLSession.shared.data(from: url),
                      let sampled = ClioLightSampler.palette(from: data, cacheKey: trackID) {
                palette = sampled
            } else if let sampled = systemArtworkPalette(trackID: trackID) {
                palette = sampled
            } else if source == .podcast {
                // Podcasts fall back to dusk when an episode has no cover.
                sourceID = ClioLightName.dusk.rawValue
                palette = ClioLightName.dusk.palette
            }
        }
        if playingLight?.seed != seed || playingLight?.stops != palette.hexStops {
            playingLight = (seed, palette.hexStops)
            #if os(iOS)
            watchSync.remote.lightChanged()
            #endif
        }
        let key = sourceID + palette.hexStops.joined()
        guard key != lastLightKey else { return }
        lastLightKey = key
        ClioLightStore.save(palette: palette, sourceID: sourceID)
        ClioWidgetKinds.reloadNowPlaying()
    }

    /// Returning to the foreground re-reads the system player (補充 1) and the
    /// shared-file queue.
    /// Another app comes to the front. The system plays Apple Music on, but
    /// suspends ClioPod: the widgets get the state of this moment, and any
    /// change in the half minute ClioPod may still run. After that they ask
    /// the system player themselves.
    func refreshWidgets() {
        accounts.current.refreshSystemState()
        #if os(iOS)
        publishPlace()
        #endif
        ClioPlaceShelf.shared.leave()
        playback.reloadWidgets()
        #if canImport(UIKit)
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        task = app.beginBackgroundTask { app.endBackgroundTask(task) }
        Task {
            try? await Task.sleep(for: .seconds(25))
            app.endBackgroundTask(task)
        }
        #endif
    }

    func becameActive() async {
        clock.bringBackCards()
        #if os(iOS) && !PUBLIC_EDITION
        ClioIce.shared.melt()
        // Cards opened in Messages since ClioPod was last in front.
        let received = ClioPassShelf.takeInbox()
        for pass in received { ClioIce.shared.receive(pass) }
        if let last = received.last {
            toast = last.sender.map { String(localized: "\($0) passed you \(last.title).") }
                ?? String(localized: "Someone passed you \(last.title).")
        }
        #endif
        accounts.current.refreshSystemState()
        playback.reloadWidgets()
        #if !PUBLIC_EDITION
        ClioPlaceShelf.shared.read()
        #endif
        accounts.publishNow()
        await drainShared()
        #if os(iOS)
        ClioWatchCarry.shared.sendPodcasts(podcasts.library, sync: watchSync)
        Task { [weak self] in
            guard let self else { return }
            await ClioWatchCarry.shared.sendPhotoLibrary(self.photos, triage: .shared, sync: self.watchSync)
            await ClioWatchCarry.shared.sendVideos(self.videos, sync: self.watchSync)
            await ClioWatchCarry.shared.refresh(podcasts: self.podcasts.library, sync: self.watchSync)
        }
        #endif
    }

    // MARK: Watch requests (Apple Music search, podcast subscriptions)

    #if os(iOS)
    private func searchAppleMusicFromWatch(_ query: String) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let results = try await self.accounts.current.search(term)
                let songs = results.songs.prefix(25).map { e in
                    ClioWatchMusicSearchCarry.Song(id: e.id, title: e.title, artist: e.artist, album: e.album,
                                                   duration: Double(e.durationMs ?? 0) / 1000,
                                                   genre: e.genre, composer: e.composer)
                }
                ClioWatchCarry.shared.sendMusicSearch(query: term, songs: Array(songs), message: nil, sync: self.watchSync)
            } catch {
                ClioWatchCarry.shared.sendMusicSearch(query: term, songs: [], message: error.clioText, sync: self.watchSync)
            }
        }
    }

    private func watchPodcastSubscription(feedURL: String, subscribe: Bool) {
        guard let url = URL(string: feedURL) else { return }
        Task { [weak self] in
            guard let self else { return }
            if subscribe {
                await self.podcasts.subscribeFromWatch(feedURL: url, title: "", author: "", artworkURL: nil)
            } else {
                let match = self.podcasts.library.subscriptions.first { PodcastLibrary.same($0.feedURL, url) }
                self.podcasts.unsubscribe(match?.id ?? feedURL)
            }
            ClioWatchCarry.shared.sendPodcasts(self.podcasts.library, sync: self.watchSync)
            await ClioWatchCarry.shared.refresh(podcasts: self.podcasts.library, sync: self.watchSync)
        }
    }

    #endif

    /// The listener's stations go to the watch's radio list, those pinned to
    /// Quickplay first (H13).
    func sendPinnedStationsToWatch() {
        #if os(iOS)
        let pinned = ClioQuickplay.shared.pins.compactMap { item -> RadioStation? in
            if case .station(let s) = item.content { return s }
            return nil
        }
        var seen = Set<String>()
        let stations = (pinned + radio.state.localStations).filter { seen.insert($0.id).inserted }
        ClioWatchCarry.shared.sendPinnedStations(stations, sync: watchSync)
        ClioWatchCarry.shared.sendQuickplay(items: ClioQuickplay.shared.pins + ClioQuickplay.shared.history,
                                            moments: ClioMoments.shared.moments,
                                            sync: watchSync)
        #endif
    }

    #if DEBUG
    /// Simulator has no Music app: launch-argument stand-ins for the system source,
    /// an own source, and switching from an own source back to the system source.
    private func applySystemDemoIfNeeded() async {
        // `-clioImportFile <path>`: as if picked in Import files.
        if let path = UserDefaults.standard.string(forKey: "clioImportFile") { await importFiles([URL(filePath: path)]) }
        guard let scenario = ClioDebug.systemDemo else { return }
        showNowPlaying = true
        switch scenario {
        case "system":
            if let demo = accounts.current as? ClioDemoMusicBackend {
                demo.simulateSystemPlayback(trackIndex: 0, elapsed: 106)
            }
        case "own":
            if let entry = await seedDemoImportedSong() {
                playback.play([entry], startAt: 0)
            }
        case "switchBack":
            if let entry = await seedDemoImportedSong() {
                playback.play([entry], startAt: 0)
                try? await Task.sleep(for: .seconds(1.2))
                if let demo = accounts.current as? ClioDemoMusicBackend {
                    demo.simulateSystemPlayback(trackIndex: 0, elapsed: 106)
                }
            }
        default:
            break
        }
    }

    /// Debug builds: `-clioLyricsProbe "title|artist|seconds"` looks the song up
    /// as Now Playing would and prints the outcome to stderr (never the lyrics).
    private func lyricsProbe(_ spec: String) async {
        func say(_ line: String) { FileHandle.standardError.write(Data(("CLIO-LYRICS-PROBE " + line + "\n").utf8)) }
        let parts = spec.split(separator: "|").map(String.init)
        guard parts.count == 3, let seconds = Double(parts[2]) else { say("bad spec"); return }
        let store = ClioLyricsStore.shared
        let start = Date()
        store.request(title: parts[0], artist: parts[1], duration: seconds)
        for _ in 0..<60 {
            switch store.state(title: parts[0], artist: parts[1], duration: seconds, embedded: nil) {
            case .ready(let l, let source)?:
                say(String(format: "ready in %.1fs source=%@ synced=%@ lines=%d", Date().timeIntervalSince(start),
                           source.rawValue, l.isSynced ? "yes" : "no", l.lines.count))
                return
            case .notFound?: say("not found"); return
            case .failed?: say("failed (no connection)"); return
            default: try? await Task.sleep(for: .milliseconds(250))
            }
        }
        say("still loading after 15s")
    }

    /// Debug builds: `-clioMixProbe <artist>` prints what the Mixview lookup
    /// returns, so a device run shows the real catalog error on the console.
    private func mixProbe(_ name: String) async {
        // stderr is unbuffered: stdout lines were lost when devicectl ended the app.
        func say(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
        for _ in 0..<20 where (accounts.current as? DeviceMusicBackend)?.access != .ready {
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard let backend = accounts.current as? DeviceMusicBackend else {
            say("CLIO-MIX-PROBE no device backend"); return
        }
        say("CLIO-MIX-PROBE access=\(backend.access)")
        // Each step runs on its own, stamped with seconds since start, so one stall
        // does not hide the others. The token step uses the cache, as the app does.
        let start = Date()
        func stamp(_ line: String) { say(String(format: "CLIO-MIX-PROBE +%.1fs ", Date().timeIntervalSince(start)) + line) }
        Task {
            stamp("shipped token: \(ClioMusicToken.shared.shippedToken != nil ? "yes" : "no")")
            do { stamp("developer token ok, \(try await ClioMusicToken.shared.developerToken(options: []).count) chars") }
            catch { stamp("developer token failed: \(error)") }
        }
        Task {
            do {
                var search = MusicCatalogSearchRequest(term: name, types: [Artist.self])
                search.limit = 3
                let found = try await search.response().artists
                stamp("search ok: \(found.map(\.name))")
                guard let artist = found.first else { return }
                Task {
                    do { stamp("topSongs ok: \(try await artist.with([.topSongs]).topSongs?.count ?? -1)") }
                    catch { stamp("topSongs failed: \(error)") }
                }
                Task {
                    do { stamp("similarArtists ok: \(try await artist.with([.similarArtists]).similarArtists?.count ?? -1)") }
                    catch { stamp("similarArtists failed: \(error)") }
                }
            } catch { stamp("search failed: \(error)") }
        }
        Task {
            switch await backend.mix(artistID: nil, name: name) {
            case .success(let mix): stamp("mix ok center=\(mix.center.name) similar=\(mix.similar.count) top=\(mix.topSongs.count)")
            case .failure(let failure): stamp("mix failure=\(failure)")
            }
        }
    }

    /// Demo screenshots: two pinned albums, then a station and more albums.
    private func seedDemoQuickplay() async {
        let albums = await entries(kind: .album)
        var contents: [ClioQuickplayItem.Content] = albums.prefix(2).map { .music($0) }
        if let station = radioStations().first { contents.append(.station(station)) }
        contents += albums.dropFirst(2).prefix(3).map { .music($0) }
        ClioQuickplay.shared.seedDemo(contents, pinnedCount: min(2, albums.count))
        // `-clioPlaceDemo iPad`: what another device left.
        if let device = UserDefaults.standard.string(forKey: "clioPlaceDemo").flatMap(ClioSpot.Device.init(rawValue:)),
           let song = await entries(kind: .song).last {
            ClioPlaceShelf.shared.seedDemo(ClioSpot(
                id: "demo", device: device,
                pass: PassPayload(kind: .song, id: "", title: song.title, subtitle: song.artist, artwork: song.artworkTemplate, start: 83),
                duration: 200, isPlaying: false, at: Date()))
        }
        // Two moments: one with a line, saved last night; one at dawn.
        let songs = await entries(kind: .song)
        let cal = Calendar.current
        let lastNight = cal.date(bySettingHour: 21, minute: 40, second: 0, of: Date().addingTimeInterval(-86_400)) ?? Date()
        let dawn = cal.date(bySettingHour: 6, minute: 20, second: 0, of: Date().addingTimeInterval(-3 * 86_400)) ?? Date()
        let moments: [ClioMoment] = zip(songs.prefix(2), [(lastNight, ClioLightName.night, "come back different, anyway", "the bus home"),
                                                          (dawn, ClioLightName.dawn, nil, nil)]).map { song, spec in
            ClioMoment(created: spec.0,
                       pass: PassPayload(kind: .song, id: song.id, title: song.title, subtitle: song.artist,
                                         start: 61, lyric: spec.2),
                       entry: song, light: spec.1.palette, sentence: spec.3)
        }
        #if !PUBLIC_EDITION
        ClioMoments.shared.seedDemo(moments)
        #endif
        // Tagged songs for the radio screen (demo runs only; illustrative names).
        if radio.state.taggedSongs.isEmpty {
            let now = Date()
            let demo = [
                RadioSong(title: "Lantern Street", artist: "Paper Kites", station: "海線音樂台",
                          date: now.addingTimeInterval(-86_400 * 3), source: .streamMetadata),
                RadioSong(title: "Low Tide", artist: "Harbor Lights", station: "Night Owl Radio",
                          date: now.addingTimeInterval(-86_400), source: .shazam, appleMusicID: "1440857781"),
                RadioSong(title: "北風", artist: "藍色公路", station: "城南廣播",
                          date: now.addingTimeInterval(-3_600 * 5), source: .streamMetadata),
                RadioSong(title: "Cold Rain", artist: "AniFace", station: "山城之音",
                          date: now.addingTimeInterval(-600), source: .shazam, appleMusicID: "1440857782"),
            ]
            for song in demo { radio.tag(song) }
        }
    }

    private func seedDemoImportedSong() async -> MusicEntry? {
        let folder = URL.temporaryDirectory.appending(path: "clio-demo-source", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "Clio Demo Source.m4a")
        if !FileManager.default.fileExists(atPath: url.path) {
            #if os(iOS)
            _ = try? DemoData.writeTone(to: url, seconds: 30, hz: 330)
            #endif
        }
        if let existing = imported.library.entries.first(where: { $0.title == "Clio Demo Source" }) {
            return existing
        }
        let before = Set(imported.library.songs.map(\.id))
        await imported.importFiles([url])
        return imported.library.entries.first(where: { !before.contains($0.id) })
            ?? imported.library.entries.first(where: { $0.title == "Clio Demo Source" })
    }
    #endif

    // MARK: Incoming (AirDrop, Files, share sheet, links)

    #if os(iOS)
    private func makeMemos() -> ClioMemos {
        let memos = ClioMemos(store: watchSync.memos)
        memos.names = { [weak self] in
            guard let self else { return [] }
            let now = playback.nowPlaying.map { [$0.title, $0.artist] } ?? []
            let kept = (ClioQuickplay.shared.pins + ClioQuickplay.shared.history).map(\.title)
            return (now + kept).filter { !$0.isEmpty }
        }
        memos.onNotes = { [weak self] in self?.watchSync.transport.send(.memoNotes($0)) }
        memos.recorder.onChange = { [weak memos] in
            if let memos { ClioLiveActivities.shared.updateMemo(memos.recorder) }
        }
        return memos
    }

    /// The microphone would hear the music, so it waits, and goes on after the memo.
    func recordMemo() async {
        guard memos.recorder.phase == .idle else { return }
        let info = playback.nowPlaying
        let heard = info.flatMap { $0.isPlaying ? [$0.title, $0.artist].filter { !$0.isEmpty }.joined(separator: ", ") : nil }
        memos.recorder.onEnd = { [weak self] memo in
            guard let self else { return }
            if heard != nil { _ = playback.handle(.play) }
            if let memo {
                memos.latest = memo.id
                memos.open()
            }
        }
        await memos.recorder.start(heard: heard) { _ = playback.handle(.pause) }
    }
    #endif

    func handleIncoming(_ url: URL) async {
        if url.scheme == AppIdentity.urlScheme, url.host() == "memos" || url.host() == "record" {
            route = .memos
            #if os(iOS)
            if url.host() == "record" { await recordMemo() }
            #endif
            return
        }
        #if os(iOS) && !PUBLIC_EDITION
        if receivePass(from: url) { return }
        #endif
        // The Moments widget: back to that second.
        #if !PUBLIC_EDITION
        if let id = ClioMomentShelf.id(from: url) {
            if let moment = ClioMoments.shared.moments.first(where: { $0.id == id }) { await playMoment(moment) }
            return
        }
        #endif
        if let link = await PlayerIncoming.shared.handle(url) { await open(link) }
    }

    /// Another face shows the screen a link names, in place of ClioPod's.
    @ObservationIgnored var linkReceiver: ((PlayerDeepLink) -> Void)?
    #if SELF_EDITION
    /// Now Playing is on its lyrics; and it should open there (the other face did).
    @ObservationIgnored var showsLyrics = false
    @ObservationIgnored var opensLyrics = false
    /// Another face shows what was passed.
    @ObservationIgnored var passShown: ((PassPayload) -> Void)?
    /// Opens a replica (`nano` or `nano6`) on the page that matches this one.
    @ObservationIgnored var openReplica: ((String) -> Void)?
    /// The replica used last.
    @ObservationIgnored var lastReplica: () -> String = { "nano" }
    #endif

    private func open(_ link: PlayerDeepLink) async {
        if let linkReceiver { return linkReceiver(link) }
        if link == .nowPlaying {
            // Opened by the link itself, the player's state is still on its way:
            // wait for it rather than land on a list and jump, or miss what plays.
            let from = route
            for _ in 0..<10 where playback.nowPlaying == nil { try? await Task.sleep(for: .milliseconds(100)) }
            guard route == from, !showNowPlaying else { return }
        }
        route = landing(for: link)
        if link == .timer { clockTab = 1 } else if link == .stopwatch { clockTab = 0 }
        showNowPlaying = link == .nowPlaying && playback.nowPlaying != nil && playback.source != .video
        if case .podcast(let feed) = link { podcastShow = feed }
        if route == .photos { await photos.open() }
    }

    func drainShared() async {
        if let link = await PlayerIncoming.shared.drainShareQueue() { await open(link) }
    }

    func importFiles(_ urls: [URL]) async {
        if let link = await PlayerIncoming.shared.importFiles(urls) {
            route = landing(for: link)
            if case .podcast(let feed) = link { podcastShow = feed }
            if route == .photos { await photos.open() }
            lastMessage = String(localized: "Imported.")
        } else {
            lastMessage = String(localized: "Nothing new to import.")
        }
    }

    /// A book opens in audiobooks; every other link lands where it did.
    private func landing(for link: PlayerDeepLink) -> ClioRoute {
        if case .podcast(let feed) = link, podcasts.library.subscription(feed)?.isBook == true { return .audiobooks }
        return Self.route(for: link)
    }

    private static func route(for link: PlayerDeepLink) -> ClioRoute {
        switch link {
        case .home: .home
        case .nowPlaying, .songs, .playlists: .library
        case .videos: .videos
        case .photos, .receivedPhotos: .photos
        case .podcasts, .podcast, .podcastNowPlaying: .podcasts
        case .radio: .radio
        case .fitness: .fitness
        case .stopwatch, .timer: .clock
        }
    }

    // MARK: Playback helpers

    func play(_ songs: [MusicEntry], startAt index: Int) {
        playedList = songs
        if workShuffle, ClassicalShuffle.hasWorks(songs, info: { $0.classicalInfo }) {
            var rng = SystemRandomNumberGenerator()
            let order = ClassicalShuffle.queue(songs, continuingFrom: index,
                                               info: { $0.classicalInfo }, using: &rng)
            playback.play(order, startAt: 0)
        } else {
            workShuffle = false
            playback.play(songs, startAt: index)
        }
        showNowPlaying = true
    }

    /// Shuffle All. A library with classical works is shuffled by work (each
    /// work's movements together and in order); the queue holds the first 500
    /// songs of that order, so a large library still starts at once. Any other
    /// library uses the player's own shuffle.
    func shuffleAll() async {
        #if os(iOS)
        let all = await PlayerRuntime.shared.allSongs()
        #else
        let all = await accounts.library.songs()
        #endif
        guard !all.isEmpty else { return }
        let songs = ClassicalGrouping.clustered(all, info: { $0.classicalInfo })
        guard ClassicalShuffle.hasWorks(songs, info: { $0.classicalInfo }) else {
            workShuffle = false
            playback.playShuffled(songs)
            return
        }
        var rng = SystemRandomNumberGenerator()
        let order = Array(ClassicalShuffle.queue(songs, info: { $0.classicalInfo }, using: &rng).prefix(500))
        if playback.shuffle { playback.toggleShuffle() }
        playedList = songs
        workShuffle = true
        playback.play(order, startAt: 0)
    }

    /// Plays one work from its first movement to its last, and nothing after.
    func playWork(_ movements: [MusicEntry]) {
        guard !movements.isEmpty else { return }
        workShuffle = false
        if playback.shuffle { playback.toggleShuffle() }
        play(movements, startAt: 0)
    }

    /// Shuffle on or off. A list with classical works is shuffled by work:
    /// the rest of the work playing now comes first, then the other works and
    /// songs in a random order, each work's movements together and in order.
    /// Anything else uses the player's own shuffle.
    func toggleShuffle() {
        let list = playedList
        guard playback.source == .account,
              ClassicalShuffle.hasWorks(list, info: { $0.classicalInfo }),
              let current = playback.currentSong,
              let start = list.firstIndex(where: { $0.id == current.id })
        else {
            workShuffle = false
            playback.toggleShuffle()
            return
        }
        let elapsed = playback.elapsedForDisplay(at: .now)
        if playback.shuffle { playback.toggleShuffle() }
        if workShuffle {
            workShuffle = false
            playback.play(list, startAt: start)
        } else {
            workShuffle = true
            var rng = SystemRandomNumberGenerator()
            playback.play(ClassicalShuffle.queue(list, continuingFrom: start,
                                                 info: { $0.classicalInfo }, using: &rng),
                          startAt: 0)
        }
        // A new queue starts the movement over; go back to where it was.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, self.playback.currentSong?.id == current.id, elapsed > 2 else { return }
            self.playback.seek(to: elapsed)
        }
    }

    func playRadio(_ station: RadioStation) {
        playback.playRadio(station)
        ClioQuickplay.shared.played(.station(station))
    }

    func playPodcast(_ episode: PodcastEpisode, in subscription: String) {
        playback.playPodcast(episode, in: subscription)
        if let sub = podcasts.library.subscription(subscription) {
            ClioQuickplay.shared.played(.podcast(sub))
        }
        showNowPlaying = true
    }

    func deleteBook(_ book: PodcastSubscription) {
        if playback.podcast.subscriptionID == book.id { playback.podcast.stop() }
        if podcastShow == book.id { podcastShow = nil }
        ClioQuickplay.shared.remove(ClioQuickplayItem(content: .podcast(book)))
        AudiobookShelf.delete(book)
    }

    func playVideos(at index: Int) {
        let list = videos.videos
        guard list.indices.contains(index) else { return }
        playback.playVideos(list, at: index)
    }

    /// Plays a Quickplay item again: the home row, Home Screen quick actions.
    /// A podcast show plays its newest episode, or opens Podcasts if it has none.
    func playQuickplay(_ item: ClioQuickplayItem) {
        switch item.content {
        #if os(iOS)
        case .music(let entry) where !entry.isLibrary && entry.kind != .song && entry.catalogID == entry.id:
            // Kept from Ice: a catalog album, playlist or artist.
            Task {
                await playPass(PassPayload(kind: entry.kind == .album ? .album : entry.kind == .playlist ? .playlist : .artist,
                                           id: entry.id, title: entry.title, subtitle: entry.artist))
                showNowPlaying = playback.nowPlaying != nil
            }
        #endif
        case .music(let entry):
            Task {
                if await play(entry: entry) {
                    showNowPlaying = true
                } else {
                    // Deleted since it was kept, or an empty playlist.
                    lastMessage = String(localized: "Couldn't play this.")
                }
            }
        case .station(let station):
            playRadio(station)
            route = .radio
        case .podcast(let feed, _, _, _):
            guard let sub = podcasts.library.subscription(feed),
                  let newest = sub.episodes.max(by: { ($0.published ?? .distantPast) < ($1.published ?? .distantPast) })
            else {
                route = .podcasts
                return
            }
            // A book goes on where it was left.
            let part = sub.isBook ? sub.episodes.first { sub.state(of: $0.id) != .played } ?? sub.episodes.first : newest
            playPodcast(part ?? newest, in: sub.id)
        }
    }

    // MARK: Intents helpers

    func allSongs() async -> [MusicEntry] {
        let account = await accounts.library.songs()
        return account
    }

    func entries(kind: MusicEntryKind) async -> [MusicEntry] {
        let backend = accounts.current
        guard backend.access == .ready else { return [] }
        return (try? await backend.library(kind)) ?? []
    }

    func songs(for entry: MusicEntry) async -> [MusicEntry] {
        await songs(for: entry, backend: accounts.current)
    }

    private func songs(for entry: MusicEntry, backend: any MusicAccountBackend) async -> [MusicEntry] {
        switch entry.kind {
        case .song: return [entry]
        case .playlist, .album:
            let children = (try? await backend.children(of: entry)) ?? []
            return ClioPlaylists.songs(children.filter { $0.kind == .song }, of: entry)
        case .artist:
            let albums = (try? await backend.children(of: entry)) ?? []
            var list: [MusicEntry] = []
            for a in albums {
                list += ((try? await backend.children(of: a)) ?? []).filter { $0.kind == .song }
            }
            return list
        }
    }

    func radioStations(matching query: String = "") -> [RadioStation] {
        PlayerEntityCatalog.radioStations(radio.state.dialStations, matching: query)
    }

    func radioStation(id: String) -> RadioStation? {
        PlayerEntityCatalog.radioStations(radio.state.dialStations).first { $0.id == id }
    }

    /// False when there is nothing in it to play.
    @discardableResult
    func play(entry: MusicEntry) async -> Bool {
        let list = await songs(for: entry)
        guard !list.isEmpty else { return false }
        playback.play(list, startAt: 0)
        #if os(iOS) && !PUBLIC_EDITION
        if entry.id == ClioCarol.id { ClioCarol.shared.open() }
        #endif
        ClioQuickplay.shared.played(.music(entry))
        return true
    }
}
