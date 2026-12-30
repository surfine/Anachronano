import Foundation
import NanoOnWatchCore
import Observation

/// Watch side of ticket B. The remote screen is the only owner of this state:
/// it asks the iPhone for state when it appears, listens for throttled pushes
/// while it is in the foreground, and tells the iPhone when it leaves. No
/// polling runs when the screen is not visible.
@MainActor
@Observable
final class WatchRemoteModel {
    enum Connection: Equatable { case idle, connecting, online, offline }

    private(set) var connection: Connection = .idle
    /// The live state pushed by the iPhone over `sendMessage`.
    private(set) var liveState: WatchRemoteState?
    /// The last now-playing snapshot from the iPhone (application context, kept
    /// on disk), shown at once when the live link is not reachable.
    private(set) var snapshotState: WatchRemoteState?
    /// What the screens show: the live state when online, otherwise the last snapshot.
    var state: WatchRemoteState? { liveState ?? snapshotState }
    private(set) var artworkJPEG: Data?
    /// ClioPod: the podcast transcript of what plays on the iPhone (kept per track).
    private(set) var transcript: WatchRemoteTranscript?
    /// ClioPod: the current track's lyrics, kept per track like the artwork.
    private(set) var lyrics: TimedLyrics?
    /// ClioPod: translated lyric lines pushed from iPhone, kept per track.
    private(set) var lyricTranslations: [Int: String]?
    /// systemUptime when the last state arrived; elapsed time extrapolates from it.
    private(set) var receivedAt: TimeInterval = 0
    /// systemUptime the snapshot was captured on the iPhone (for extrapolation).
    private(set) var snapshotReceivedAt: TimeInterval = 0
    @ObservationIgnored private var snapshotPersistKey = "cliopod.remoteSnapshot"
    /// Local volume while the phone's confirming state is on its way.
    private(set) var optimisticVolume: Double?

    @ObservationIgnored private var artworkTrackKey: String?
    @ObservationIgnored private var sendHandler: ((WatchRemoteMessage) -> Bool)?
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var reachable = false
    #if DEBUG
    /// Set by `debugInject`: the Simulator has no iPhone, so the injected state stays online.
    @ObservationIgnored private var debugHold = false
    #endif

    /// Wired once in NanoServices to WatchSyncService.sendRemote.
    func setSender(_ sender: @escaping (WatchRemoteMessage) -> Bool) {
        sendHandler = sender
    }

    /// The app is in front.
    var isActive: Bool { active }

    var hasTrack: Bool { state?.hasTrack == true }

    var displayedVolume: Double {
        optimisticVolume ?? state?.volume ?? 0
    }

    var elapsedNow: TimeInterval {
        guard let state else { return 0 }
        let anchor = liveState != nil ? receivedAt : snapshotReceivedAt
        return state.elapsed(at: ProcessInfo.processInfo.systemUptime, receivedAt: anchor)
    }

    // MARK: Snapshot fallback (application context)

    /// Stores a light copy of the state and writes it to disk so the next launch
    /// shows it before WatchConnectivity delivers the context.
    private func storeSnapshot(_ newState: WatchRemoteState, artwork: Data?) {
        var light = WatchRemoteSnapshot.light(newState)
        if light.artworkJPEG == nil { light.artworkJPEG = artwork }
        if let last = persistedSnapshot {
            let same = !WatchRemoteThrottle.structuralChange(from: last.state, to: light)
            if same, Date().timeIntervalSince(last.capturedAt) < 5 { return }
        }
        let snapshot = WatchRemoteSnapshot(state: light, capturedAt: Date())
        persistedSnapshot = snapshot
        if let data = try? JSONEncoder().encode(snapshot) {
            UserDefaults.standard.set(data, forKey: snapshotPersistKey)
        }
        if liveState == nil { applySnapshot(snapshot) }
    }

    @ObservationIgnored private var persistedSnapshot: WatchRemoteSnapshot?
    @ObservationIgnored private var restored = false

    private func restorePersistedSnapshot() {
        guard !restored else { return }
        restored = true
        guard let data = UserDefaults.standard.data(forKey: snapshotPersistKey),
              let snap = try? JSONDecoder().decode(WatchRemoteSnapshot.self, from: data) else { return }
        persistedSnapshot = snap
        applySnapshot(snap)
    }

    private func applySnapshot(_ snap: WatchRemoteSnapshot) {
        let delta = max(0, Date().timeIntervalSince(snap.capturedAt))
        snapshotReceivedAt = ProcessInfo.processInfo.systemUptime - delta
        let oldKey = snapshotState?.trackKey
        snapshotState = snap.state
        guard liveState == nil else { return }
        artworkJPEG = snap.state.artworkJPEG
        if snap.state.hasTrack, snap.state.trackKey != oldKey {
            lyrics = nil
            lyricTranslations = nil
            transcript = nil
        }
    }

    /// A snapshot arrived from the iPhone's application context.
    func receiveSnapshot(_ snap: WatchRemoteSnapshot) {
        persistedSnapshot = snap
        if let data = try? JSONEncoder().encode(snap) {
            UserDefaults.standard.set(data, forKey: snapshotPersistKey)
        }
        applySnapshot(snap)
    }

    // MARK: Screen lifecycle

    /// The remote screen is visible and the app is active.
    func viewActive() {
        guard !active else { return }
        active = true
        optimisticVolume = nil
        restorePersistedSnapshot()
        requestState()
    }

    /// The remote screen is gone or the app went to the background.
    func viewInactive() {
        sentPendingRate = false
        guard active else { return }
        active = false
        timeoutTask?.cancel()
        timeoutTask = nil
        retryTask?.cancel()
        retryTask = nil
        _ = sendHandler?(.active(false))
        connection = .idle
        liveState = nil
        transcript = nil
        artworkJPEG = snapshotState?.artworkJPEG
        lyrics = nil
        lyricTranslations = nil
        artworkTrackKey = nil
        receivedAt = 0
        optimisticVolume = nil
    }

    /// Asks the iPhone for the current state. On a foreground retry the screen
    /// keeps showing the offline message instead of flickering "Connecting…".
    private func requestState(showConnecting: Bool = true) {
        guard active else { return }
        guard sendHandler?(.active(true)) == true else {
            markOffline()
            return
        }
        if showConnecting { connection = .connecting }
        scheduleTimeout()
    }

    private func scheduleTimeout() {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.markOffline()
        }
    }

    private func markOffline() {
        sentPendingRate = false
        #if DEBUG
        if debugHold { return }
        #endif
        timeoutTask?.cancel()
        timeoutTask = nil
        connection = .offline
        optimisticVolume = nil
        scheduleRetry()
    }

    /// While the remote screen is still in the foreground and offline, try again
    /// every 3 s: the iPhone app may be opened (or its link finish activating)
    /// after the watch screen appeared. Never runs once the screen is left.
    private func scheduleRetry() {
        guard active, retryTask == nil else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            guard let self else { return }
            self.retryTask = nil
            guard self.active, self.connection == .offline else { return }
            self.requestState(showConnecting: false)
        }
    }

    // MARK: iPhone -> watch

    func receive(_ message: WatchRemoteMessage) {
        if case let .transcript(part) = message { onTranscript?(part) }
        guard case let .state(newState) = message else { return }
        // While the app is not in front the state still refreshes the snapshot.
        guard active else {
            storeSnapshot(newState, artwork: newState.artworkJPEG ?? artworkJPEG)
            return
        }
        timeoutTask?.cancel()
        timeoutTask = nil
        retryTask?.cancel()
        retryTask = nil
        let now = ProcessInfo.processInfo.systemUptime
        if !newState.hasTrack {
            artworkTrackKey = nil
            artworkJPEG = nil
            lyrics = nil
            lyricTranslations = nil
            transcript = nil
        } else if newState.trackKey != artworkTrackKey {
            artworkTrackKey = newState.trackKey
            artworkJPEG = newState.artworkJPEG
            lyrics = newState.lyrics
            lyricTranslations = newState.lyricTranslations
            transcript = newState.transcript
        } else {
            if let data = newState.artworkJPEG { artworkJPEG = data }
            if let l = newState.lyrics { lyrics = l }
            if let t = newState.lyricTranslations { lyricTranslations = t }
            if let tr = newState.transcript { transcript = transcript?.adding(tr) ?? tr }
        }
        if let optimisticVolume, abs(optimisticVolume - newState.volume) <= 0.01 {
            self.optimisticVolume = nil
        }
        if newState.hasTrack == false { optimisticVolume = nil }
        liveState = newState
        receivedAt = now
        connection = .online
        storeSnapshot(newState, artwork: artworkJPEG)
        let defaults = UserDefaults.standard
        let key = "cliopod.podcast.speed"
        if let rate = newState.podcastRate.flatMap(WatchRemoteMapping.validPodcastRate) {
            if let pending = defaults.object(forKey: key + ".pending") as? Double, pending != rate {
                if !sentPendingRate { sentPendingRate = true; send(.setPodcastRate(pending)) }
            } else {
                defaults.removeObject(forKey: key + ".pending")
                if defaults.double(forKey: key) != rate { defaults.set(rate, forKey: key) }
                sentPendingRate = false
            }
        }
    }

    private var sentPendingRate = false

    func choosePodcastRate(_ rate: Double) {
        guard WatchRemoteMapping.validPodcastRate(rate) != nil else { return }
        let defaults = UserDefaults.standard
        defaults.set(rate, forKey: "cliopod.podcast.speed")
        defaults.set(rate, forKey: "cliopod.podcast.speed.pending")
        sentPendingRate = active && connection == .online
        if sentPendingRate { send(.setPodcastRate(rate)) }
    }

    /// ClioPod: words for the episode the watch plays by itself.
    @ObservationIgnored var onTranscript: ((WatchRemoteTranscript) -> Void)?

    /// Asks for them. False when the iPhone cannot be reached right now.
    func requestTranscript(episodeID: String, position: TimeInterval) -> Bool {
        reachable && sendHandler?(.command(.requestTranscript(episodeID: episodeID, position: position))) == true
    }

    /// Reachability changed (from WatchSyncService / WCSessionTransport).
    func linkChanged(activated: Bool, counterpartInstalled: Bool, isReachable: Bool) {
        let link = activated && counterpartInstalled && isReachable
        reachable = link
        guard active else { return }
        if !link {
            markOffline()
        } else if connection == .offline || connection == .idle {
            requestState()
        }
    }

    /// An immediate sendMessage failed (the iPhone app went away).
    func sendFailed() {
        guard active else { return }
        markOffline()
    }

    #if DEBUG
    /// Simulator screenshots: behave as if the iPhone had sent this state.
    func debugInject(_ newState: WatchRemoteState) {
        debugHold = true
        active = true
        receive(.state(newState))
    }
    #endif

    // MARK: Watch -> iPhone

    func send(_ command: WatchRemoteCommand) {
        guard active, connection == .online else { return }
        guard sendHandler?(.command(command)) == true else {
            markOffline()
            return
        }
        scheduleTimeout()
    }

    /// Stars for the iPhone's song, shown at once; its next state confirms them.
    func rate(_ stars: Int) {
        guard let state = liveState, state.hasTrack else { return }
        liveState?.stars = stars
        send(.rate(title: state.title, artist: state.artist, stars: stars))
    }

    /// An Apple Music song tapped in a watch list: the iPhone plays the queue (watchOS
    /// has no MusicKit player). Sent before the remote screen opens, so it only needs
    /// the link; false when the iPhone app cannot be reached right now.
    func playAppleMusic(songIDs: [String], startAt: Int) -> Bool {
        guard reachable, !songIDs.isEmpty else { return false }
        return sendHandler?(.command(.playAppleMusic(songIDs: songIDs, startAt: startAt))) == true
    }

    func setVolume(fraction: Double) {
        guard active, connection == .online, hasTrack else { return }
        let value = WatchRemoteMapping.clampVolume(fraction)
        optimisticVolume = value
        send(.setVolume(value))
    }

    /// Digital Crown: quarter turns; one step is 1/16 of full scale.
    func adjustVolume(quarterTurns: Int) {
        guard active, connection == .online, hasTrack, quarterTurns != 0 else { return }
        let value = WatchRemoteMapping.steppedVolume(from: displayedVolume, steps: quarterTurns)
        optimisticVolume = value
        send(.setVolume(value))
    }
}
