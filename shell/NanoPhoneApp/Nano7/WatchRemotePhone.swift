import Foundation
import NanoOnWatchCore
import Observation
import UIKit

/// iPhone side of ticket B: receives immediate remote commands from the watch,
/// routes them through PlayerPlayback's existing methods and pushes playback
/// state back (throttled) only while the watch's remote screen is open.
@MainActor
final class PhoneWatchRemote {
    private struct PlaybackSnapshot: Equatable {
        var info: NowPlayingInfo?
        var volume: Double
        var artworkToken: Int?
        var lyricsLines = 0
        var lyricsTimed = false
        /// ClioPod: the podcast speed setting (sent even when idle).
        var podcastRate: Double?
        /// ClioPod: a podcast (spoken word) is the track being played.
        var isPodcast = false
        /// ClioPod: shuffle, repeat and sleep timer state.
        var isShuffle = false
        var repeatMode: RepeatMode = .off
        var sleepMinutes: Int?
        var upNextCount = 0
        var translationsCount = 0
        var transcriptCount = 0
        var transcriptTranslationsCount = 0
    }

    /// ClioPod: what the watch shows. The personal app shows music only; ClioPod
    /// shows radio and podcasts too (one player, two screens, 12-20 H4).
    @ObservationIgnored var nowPlayingSource: ((PlayerPlayback) -> NowPlayingInfo?)?
    /// ClioPod: the current track's lyrics, sent once per track.
    @ObservationIgnored var lyricsProvider: ((NowPlayingInfo) -> TimedLyrics?)?
    /// ClioPod: translated lyric lines for the current track, sent when available.
    /// ClioPod: the light made from the cover of this track, once it is known.
    @ObservationIgnored var lightProvider: ((NowPlayingInfo) -> [String]?)?
    @ObservationIgnored var translationsProvider: ((NowPlayingInfo) -> [Int: String]?)?
    /// ClioPod: upcoming tracks (capped) and whether swipe-remove is allowed.
    @ObservationIgnored var upNextProvider: ((PlayerPlayback) -> ([WatchUpNextItem], Bool))?
    /// ClioPod: the pass for what plays, looked up once per track.
    @ObservationIgnored var passProvider: (() async -> String?)?
    /// ClioPod: the current source is a live station.
    @ObservationIgnored var isLive: ((PlayerPlayback) -> Bool)?
    /// ClioPod: the current podcast episode's transcript and translated lines.
    @ObservationIgnored var transcriptProvider: ((NowPlayingInfo, Bool) -> WatchRemoteTranscript?)?
    /// ClioPod: writes the latest now-playing snapshot to the application context.
    @ObservationIgnored var snapshotHandler: ((WatchRemoteSnapshot) -> Void)?
    /// ClioPod: the position its own clock shows (smoother than the snapshot's).
    @ObservationIgnored var elapsedNow: ((PlayerPlayback) -> TimeInterval)?
    @ObservationIgnored private var lyricsDeliveredKey: String?
    @ObservationIgnored private var translationsDeliveredKey: String?
    @ObservationIgnored private var transcriptFeed = WatchTranscriptFeed()
    @ObservationIgnored private var snapshotThrottle = WatchRemoteThrottle()
    @ObservationIgnored private var lastSnapshotState: WatchRemoteState?
    @ObservationIgnored private var passKey: String?
    @ObservationIgnored private var passToken: String?
    @ObservationIgnored private var passTask: Task<Void, Never>?

    @ObservationIgnored private weak var playback: PlayerPlayback?
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var throttle = WatchRemoteThrottle()
    @ObservationIgnored private var lastSnapshot: PlaybackSnapshot?
    @ObservationIgnored private var artworkKey: String?
    @ObservationIgnored private var artworkJPEG: Data?
    @ObservationIgnored private var artworkDeliveredKey: String?

    private(set) var reachable = false
    private(set) var remoteActive = false
    /// Set by PhoneSyncModel: WCSessionTransport.sendRemote (immediate-only).
    @ObservationIgnored var sendHandler: ((WatchRemoteMessage) -> Bool)?

    func attach(_ playback: PlayerPlayback) {
        self.playback = playback
        observation?.cancel()
        lastSnapshot = snapshot(of: playback)
        observation = Task { [weak self, weak playback] in
            guard let playback else { return }
            let updates = Observations { [weak self] in
                self?.snapshot(of: playback)
            }
            for await snap in updates {
                guard !Task.isCancelled else { break }
                if let snap { self?.playbackChanged(snap) }
            }
        }
    }

    private func info(of playback: PlayerPlayback) -> NowPlayingInfo? {
        nowPlayingSource.map { $0(playback) } ?? playback.musicNowPlaying
    }

    private func snapshot(of playback: PlayerPlayback) -> PlaybackSnapshot {
        let info = info(of: playback)
        // Read through the observed podcast speed so a change pushes at once.
        let rate = WatchRemoteMapping.validPodcastRate(playback.podcast.rate)
        let podcast = playback.source == .podcast
        let upNextCount = upNextProvider?(playback).0.count ?? 0
        let lyrics = info.flatMap { lyricsProvider?($0) }
        let transCount = info.flatMap { translationsProvider?($0)?.count } ?? 0
        let transcript = info.flatMap { transcriptProvider?($0, podcast) }
        return PlaybackSnapshot(info: info, volume: playback.volume,
                                artworkToken: playback.localArtwork.map { ObjectIdentifier($0).hashValue },
                                lyricsLines: lyrics?.lines.count ?? 0, lyricsTimed: lyrics?.isSynced ?? false,
                                podcastRate: rate, isPodcast: podcast,
                                isShuffle: shuffleProvider?() ?? playback.shuffle,
                                repeatMode: Self.watchRepeatMode(playback.repeatMode),
                                sleepMinutes: sleepMinutesProvider?(),
                                upNextCount: upNextCount,
                                translationsCount: transCount,
                                transcriptCount: transcript?.cues.count ?? 0,
                                transcriptTranslationsCount: transcript?.translations?.count ?? 0)
    }

    /// The link changed. The iPhone only pushes while the watch screen is open;
    /// losing reachability disarms it so nothing is sent or queued.
    func linkChanged(reachable: Bool) {
        self.reachable = reachable
        if !reachable {
            remoteActive = false
            throttle.reset()
            artworkTask?.cancel()
        }
    }

    // MARK: Watch -> iPhone

    /// ClioPod: plays a pass from the watch's Ice (`WatchRemoteCommand.playPass`).
    var onPlayPass: ((String) -> Void)?
    /// ClioPod: the watch asked to save a moment (nil: of what the iPhone plays).
    var onSaveMoment: ((WatchMomentRequest?) -> Void)?
    /// ClioPod: shuffle state & toggle (includes work-level shuffle on iPhone).
    var shuffleProvider: (() -> Bool)?
    var onToggleShuffle: (() -> Void)?
    /// ClioPod: sleep timer state & setter.
    var sleepMinutesProvider: (() -> Int?)?
    var onSetSleepTimer: ((Int?) -> Void)?
    /// ClioPod: Apple Music catalog republish / search, podcasts, photos, videos.
    var onRequestCatalog: (() -> Void)?
    var onSearchAppleMusic: ((String) -> Void)?
    var onSubscribePodcast: ((String, Bool) -> Void)?
    var onRequestPhotos: (() -> Void)?
    var onRequestTranscript: ((String, TimeInterval) -> Void)?
    var onRequestPhotoPreview: ((String) -> Void)?
    var onPhotoFavorite: ((String, Bool) -> Void)?
    var onPhotoMark: ((String, Bool) -> Void)?
    var onRequestVideos: (() -> Void)?
    var onPlayVideo: ((String) -> Void)?
    var onRequestVideoTransfer: ((String) -> Void)?
    /// ClioPod: Up Next, QuickPlay, Moments & Radio region commands from the watch.
    var onRemoveUpNext: ((Int) -> Void)?
    var onPlayUpNext: ((Int) -> Void)?
    var onPlayQuickplay: ((String) -> Void)?
    var onPlayMoment: ((String) -> Void)?
    var onEpisodePlayed: ((_ feed: String, _ episode: String) -> Void)?
    var onSetRadioArea: ((String?, String?, String?) -> Void)?

    func receive(_ message: WatchRemoteMessage) {
        switch message {
        case .state, .transcript:
            break
        case let .active(on):
            if on {
                // Receiving a live WCSession message proves the watch is reachable right now.
                reachable = true
                remoteActive = true
                playback?.accounts.current.refreshSystemState()
                throttle.reset()
                artworkDeliveredKey = nil
                lyricsDeliveredKey = nil
                translationsDeliveredKey = nil
                transcriptFeed.reset()
                ensureArtwork()
                ensurePass()
                pushState(force: true)
            } else {
                remoteActive = false
                throttle.reset()
                artworkTask?.cancel()
            }
        case let .command(command):
            reachable = true
            switch command {
            case .requestState:
                remoteActive = true
                playback?.accounts.current.refreshSystemState()
                throttle.reset()
                artworkDeliveredKey = nil
                lyricsDeliveredKey = nil
                translationsDeliveredKey = nil
                transcriptFeed.reset()
                ensureArtwork()
                ensurePass()
                pushState(force: true)
            case let .setPodcastRate(value):
                if let rate = WatchRemoteMapping.validPodcastRate(value) {
                    playback?.podcast.setPlaybackRate(rate)
                }
                pushState(force: true)
            case .toggleShuffle:
                if let onToggleShuffle {
                    onToggleShuffle()
                } else {
                    playback?.toggleShuffle()
                }
                pushState(force: true)
            case .cycleRepeat:
                playback?.cycleRepeat()
                pushState(force: true)
            case let .skipBy(delta):
                if delta.isFinite, let playback {
                    let info = info(of: playback)
                    let current = elapsedNow?(playback) ?? info?.elapsed ?? 0
                    let target = max(0, current + delta)
                    let clamped = (info?.duration ?? 0) > 0 ? min(target, info!.duration) : target
                    playback.seek(to: clamped)
                }
                pushState(force: true)
            case let .setSleepTimer(minutes):
                onSetSleepTimer?(minutes)
                pushState(force: true)
            case let .removeUpNext(index):
                onRemoveUpNext?(index)
                pushState(force: true)
            case let .playUpNext(index):
                onPlayUpNext?(index)
                pushState(force: true)
            case let .playQuickplay(id):
                onPlayQuickplay?(id)
                remoteActive = true
                pushState(force: true)
            case let .playMoment(id):
                onPlayMoment?(id)
                remoteActive = true
                pushState(force: true)
            case let .setRadioArea(code, country, state):
                onSetRadioArea?(code, country, state)
            case let .setVolume(value):
                playback?.setVolume(value)
                pushState(force: true)
            case let .playAppleMusic(ids, start):
                playAppleMusic(ids: ids, startAt: start)
            case let .seek(seconds):
                if seconds.isFinite { playback?.seek(to: max(0, seconds)) }
                pushState(force: true)
            case let .playPass(token):
                onPlayPass?(token)
                remoteActive = true
            case .saveMoment:
                onSaveMoment?(nil)
            case let .saveWatchMoment(request):
                onSaveMoment?(request)
            case .requestCatalog:
                onRequestCatalog?()
            case let .searchAppleMusic(query):
                onSearchAppleMusic?(query)
            case let .subscribePodcast(feedURL, subscribe):
                onSubscribePodcast?(feedURL, subscribe)
            case let .rate(title, artist, stars):
                rate(title: title, artist: artist, stars: stars)
            case let .episodePlayed(feed, id):
                onEpisodePlayed?(feed, id)
            case let .requestTranscript(id, position):
                onRequestTranscript?(id, position)
            case .requestPhotos:
                onRequestPhotos?()
            case let .requestPhotoPreview(id):
                onRequestPhotoPreview?(id)
            case let .photoFavorite(id, on):
                onPhotoFavorite?(id, on)
            case let .photoMark(id, marked):
                onPhotoMark?(id, marked)
            case .requestVideos:
                onRequestVideos?()
            case let .playVideo(id):
                onPlayVideo?(id)
            case let .requestVideoTransfer(id):
                onRequestVideoTransfer?(id)
            case .play, .pause, .togglePlayPause, .nextTrack, .previousTrack:
                if let mapped = WatchRemoteMapping.remoteCommand(for: command) {
                    _ = playback?.handle(mapped)
                }
                pushState(force: true)
            }
        }
    }

    /// A song tapped in the watch's Apple Music lists: watchOS cannot play it, so the
    /// iPhone plays the queue through the current account and the watch shows the remote.
    private func playAppleMusic(ids: [String], startAt start: Int) {
        guard let playback, ids.indices.contains(start) else { return }
        Task { [weak self] in
            let backend = playback.accounts.current
            guard backend.access == .ready,
                  let library = try? await backend.library(.song) else { return }
            let byID = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let wanted = ids[start]
            let songs = ids.compactMap { byID[$0] }
            guard let index = songs.firstIndex(where: { $0.id == wanted }) else {
                // A search result outside the library: play it as a catalog song.
                try? await backend.playCatalogSong(wanted)
                self?.remoteActive = true
                self?.pushState(force: true)
                return
            }
            playback.play(songs, startAt: index)
            self?.remoteActive = true
            self?.pushState(force: true)
        }
    }

    // MARK: iPhone -> watch

    private func playbackChanged(_ snap: PlaybackSnapshot) {
        lastSnapshot = snap
        // The application-context snapshot is kept fresh whatever the watch is
        // doing, so a locked iPhone still leaves the last state on the wrist.
        publishSnapshot()
        guard remoteActive, reachable else { return }
        ensureArtwork()
        ensurePass()
        // Lyrics that just arrived go out now, not with the next progress tick.
        let lyricsWaiting = snap.lyricsLines > 0 && lyricsDeliveredKey != snap.info.map { Self.lyricsKey($0, timed: snap.lyricsTimed) }
        let transWaiting = snap.translationsCount > 0 && translationsDeliveredKey != snap.info.map(Self.textKey)
        pushState(force: lyricsWaiting || transWaiting || transcriptPart(snap.info, isPodcast: snap.isPodcast) != nil)
    }

    /// The words around the listener that the watch does not have yet.
    private func transcriptPart(_ info: NowPlayingInfo?, isPodcast: Bool) -> WatchRemoteTranscript? {
        guard isPodcast, let info, let playback, let all = transcriptProvider?(info, true) else { return nil }
        return transcriptFeed.next(of: all, at: elapsedNow?(playback) ?? info.elapsed)
    }

    /// Publishes the light now-playing state to the application context.
    private func publishSnapshot(force: Bool = false) {
        guard let handler = snapshotHandler else { return }
        var light = WatchRemoteSnapshot.light(currentState())
        if let jpeg = artworkJPEG, let key = artworkKey, artworkDeliveredKey != key || lastSnapshotState?.artworkJPEG == nil {
            light.artworkJPEG = jpeg
        } else if light.artworkJPEG == nil, let previous = lastSnapshotState?.artworkJPEG,
                  previous == artworkJPEG {
            light.artworkJPEG = previous
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard snapshotThrottle.allow(light, at: now, force: force) else { return }
        lastSnapshotState = light
        handler(WatchRemoteSnapshot(state: light, capturedAt: Date()))
    }

    /// Lyrics go again when the iPhone has found their times.
    private static func lyricsKey(_ info: NowPlayingInfo, timed: Bool) -> String { textKey(info) + (timed ? "\u{1F}timed" : "") }

    private static func textKey(_ info: NowPlayingInfo) -> String {
        "\(info.title)\u{1F}\(info.artist)\u{1F}\(info.album)"
    }

    /// Looks up the pass for the current track once; the watch passes it on.
    private func ensurePass() {
        guard let passProvider, let info = lastSnapshot?.info else { return }
        let key = Self.textKey(info)
        guard key != passKey else { return }
        passKey = key
        passToken = nil
        passTask?.cancel()
        passTask = Task { [weak self] in
            let token = await passProvider()
            guard let self, !Task.isCancelled, self.passKey == key else { return }
            self.passToken = token
            self.pushState(force: true)
        }
    }

    /// Loads the current track's thumbnail when the watch opens the remote screen,
    /// even if playback is paused and no snapshot change arrives later.
    private func ensureArtwork() {
        guard let snap = lastSnapshot else { return }
        let key = Self.artworkKey(for: snap)
        guard key != artworkKey else { return }
        artworkKey = key
        artworkJPEG = nil
        if let key { startArtwork(key: key, snap: snap) }
    }

    private static func artworkKey(for snap: PlaybackSnapshot) -> String? {
        guard let info = snap.info,
              !info.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var key = "\(info.title)\u{1F}\(info.artist)\u{1F}\(info.album)\u{1F}\(info.artworkURL?.absoluteString ?? "")"
        if let token = snap.artworkToken { key += "\u{1F}\(token)" }
        return key
    }

    private func startArtwork(key: String, snap: PlaybackSnapshot) {
        artworkTask?.cancel()
        guard let info = snap.info,
              !info.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let local = playback?.localArtwork {
            if let jpeg = Self.jpeg(from: local) {
                artworkJPEG = jpeg
                pushState(force: true)
                publishSnapshot(force: true)
            }
            return
        }
        guard let url = info.artworkURL else { return }
        artworkTask = Task { [weak self] in
            guard let self else { return }
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  ((response as? HTTPURLResponse)?.statusCode ?? 200) < 400,
                  let image = UIImage(data: data),
                  let jpeg = Self.jpeg(from: image) else { return }
            guard !Task.isCancelled, self.artworkKey == key else { return }
            self.artworkJPEG = jpeg
            self.pushState(force: true)
            self.publishSnapshot(force: true)
        }
    }

    /// 120 px JPEG thumbnail (WatchRemoteArtwork), lowered quality until it fits.
    static func jpeg(from image: UIImage) -> Data? {
        let pixelWidth = Int((image.size.width * image.scale).rounded())
        let pixelHeight = Int((image.size.height * image.scale).rounded())
        let target = WatchRemoteArtwork.pixelSize(width: pixelWidth, height: pixelHeight)
        guard target.width > 0, target.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: target.width, height: target.height)
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        var last: Data?
        for quality in [0.5, 0.35, 0.2, 0.1] {
            guard let data = resized.jpegData(compressionQuality: quality) else { continue }
            last = data
            if data.count <= WatchRemoteArtwork.maxBytes { return data }
        }
        return last
    }

    private static func watchRepeatMode(_ mode: PlayerRepeatMode) -> RepeatMode {
        switch mode {
        case .off: .off
        case .all: .all
        case .one: .one
        }
    }

    private func currentState() -> WatchRemoteState {
        let volume = WatchRemoteMapping.clampVolume(playback?.volume ?? 1)
        let rate = playback?.podcast.rate
        let shuffle = shuffleProvider?() ?? playback?.shuffle ?? false
        let repeatMode = playback.map { Self.watchRepeatMode($0.repeatMode) } ?? .off
        let sleepMinutes = sleepMinutesProvider?()
        guard let playback, let info = info(of: playback),
              !info.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return WatchRemoteState(volume: volume, podcastRate: rate,
                                    isShuffle: shuffle, repeatMode: repeatMode, sleepMinutes: sleepMinutes)
        }
        func finite(_ v: TimeInterval) -> TimeInterval { v.isFinite ? max(0, v) : 0 }
        let live = isLive?(playback) ?? false
        let upNextResult = upNextProvider?(playback)
        return WatchRemoteState(title: info.title, artist: info.artist, album: info.album,
                                duration: live ? 0 : finite(info.duration),
                                elapsed: live ? 0 : finite(elapsedNow?(playback) ?? info.elapsed),
                                isPlaying: info.isPlaying, volume: volume,
                                passToken: passKey == Self.textKey(info) ? passToken : nil,
                                isLive: live, isClassical: info.isClassical,
                                podcastRate: rate, isPodcast: playback.source == .podcast,
                                isShuffle: shuffle, repeatMode: repeatMode, sleepMinutes: sleepMinutes,
                                upNext: upNextResult?.0, upNextEditable: upNextResult?.1 ?? false,
                                light: lightProvider?(info), stars: stars(playback), isVideo: playback.source == .video)
    }

    /// The stars of the song itself: what the watch shows for a classical
    /// movement is the work's name (`nowPlayingSource`).
    private func stars(_ playback: PlayerPlayback) -> Int? {
        guard playback.source == .account || playback.source == .imported, let song = playback.nowPlaying else { return nil }
        return StarStore.shared.stars(title: song.title, artist: song.artist)
    }

    private func rate(title: String, artist: String, stars: Int) {
        var name = (title, artist)
        if let playback, let shown = info(of: playback), (shown.title, shown.artist) == name, let song = playback.nowPlaying {
            name = (song.title, song.artist)
        }
        StarStore.shared.set(stars, title: name.0, artist: name.1)
    }

    /// The light of the playing track is known now or has changed.
    func lightChanged() {
        guard lightProvider != nil else { return }
        pushState(force: true)
    }

    func starsChanged() {
        pushState(force: false)
    }

    private func pushState(force: Bool) {
        guard remoteActive, reachable, let sendHandler else {
            if force { publishSnapshot(force: true) }
            return
        }
        var state = currentState()
        if let jpeg = artworkJPEG, let key = artworkKey, artworkDeliveredKey != key {
            state.artworkJPEG = jpeg
        }
        var lyricsKey: String?
        var transKey: String?
        let info = playback.flatMap(info(of:))
        if state.hasTrack, let info {
            let key = Self.textKey(info)
            if let lyrics = lyricsProvider?(info), !lyrics.isEmpty,
               lyricsDeliveredKey != Self.lyricsKey(info, timed: lyrics.isSynced) {
                state.lyrics = lyrics
                lyricsKey = Self.lyricsKey(info, timed: lyrics.isSynced)
            }
            if translationsDeliveredKey != key, let trans = translationsProvider?(info), !trans.isEmpty {
                state.lyricTranslations = trans
                transKey = key
            }
            state.transcript = transcriptPart(info, isPodcast: state.isPodcast)
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard throttle.allow(state, at: now, force: force) else { return }
        guard sendHandler(.state(state)) else {
            throttle.reset()
            return
        }
        if state.artworkJPEG != nil { artworkDeliveredKey = artworkKey }
        if let lyricsKey { lyricsDeliveredKey = lyricsKey }
        if let transKey { translationsDeliveredKey = transKey }
        if let transcript = state.transcript { transcriptFeed.sent(transcript) }
    }
}
