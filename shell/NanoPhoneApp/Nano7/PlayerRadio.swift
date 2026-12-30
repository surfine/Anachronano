import AVFoundation
import Foundation
import NanoOnWatchCore
import Observation
import os

/// The nano 7 Radio on internet radio. Stations come from the Radio Browser
/// directory for the iPhone's country; the dial, favourites, Recent and Tagged Songs
/// are Core `RadioState`. Playback: the recorder + loopback HLS path (Live Pause) for
/// MP3/AAC streams, AVPlayer straight on the URL for HLS stations and as the fallback
/// (Core `RadioStreamFailover`). `PlayerPlayback` makes it one of its sources, so the
/// lock screen, Control Center, earphones and interruptions reach it like the music.
@MainActor
@Observable
final class PlayerRadio {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "radio")
    static let cacheMaxAge: TimeInterval = 7 * 24 * 3600

    private(set) var state = RadioState()
    /// The radio is the audio source (playing or live-paused).
    private(set) var isOn = false
    private(set) var isPaused = false
    /// The tuned station does not play (the nano's "No Radio Signal").
    private(set) var noSignal = false
    private(set) var isScanning = false
    /// ShazamKit is listening to a fresh snippet of the stream for the tag button.
    private(set) var isTagging = false
    /// Directory refresh in progress ("Scanning" over Local Stations).
    private(set) var isRefreshing = false
    /// Live Pause bar: seconds recorded and behind live.
    private(set) var recorded: TimeInterval = 0
    private(set) var behind: TimeInterval = 0
    /// The current path can pause and rewind (recorder, or an HLS stream with a window).
    private(set) var canLivePause = false
    /// Count of stations found by the last refresh, for "%u Stations Found".
    private(set) var lastFound: Int?

    var region: RadioRegion {
        didSet {
            guard region != oldValue else { return }
            UserDefaults.standard.set(region.rawValue, forKey: Self.regionKey)
            state.region = region
            save()
        }
    }

    var livePauseEnabled: Bool {
        didSet { UserDefaults.standard.set(livePauseEnabled, forKey: Self.livePauseKey) }
    }

    /// Called when the radio starts: the music players stop (one source at a time).
    @ObservationIgnored var onStart: (() -> Void)?

    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private let server = RadioLoopbackServer()
    @ObservationIgnored private var recorder: RadioRecorder?
    @ObservationIgnored private var session = ""
    @ObservationIgnored private var path: RadioStreamFailover.Path?
    @ObservationIgnored private var failover = RadioStreamFailover()
    @ObservationIgnored private var how: RadioStreamFailover.HowTuned = .direct
    @ObservationIgnored private var attemptStarted = Date.distantPast
    @ObservationIgnored private var itemStarted = false
    @ObservationIgnored private var heard = false
    @ObservationIgnored private var liveLag = TimeInterval.infinity
    @ObservationIgnored private var loadedID: String?
    @ObservationIgnored private var pendingID: String?
    @ObservationIgnored private var pendingSince = Date.distantPast
    @ObservationIgnored private var scanForward = true
    @ObservationIgnored private var scanSince = Date.distantPast
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var metadataDelegate: MetadataDelegate?
    @ObservationIgnored private var lastSaved: RadioState.Archive?
    @ObservationIgnored private let fileURL: URL

    private static let regionKey = PlayerPreferences.key("radio.region", generation: 7)
    private static let livePauseKey = PlayerPreferences.key("radio.livePause", generation: 7)
    /// The dial rests this long on a station before its stream starts (dragging the tuner
    /// sweeps across many).
    private static let settle: TimeInterval = 0.4
    /// Seconds recorded before AVPlayer starts on the local playlist (it holds back
    /// three target durations from the live edge).
    private static let startBuffer: TimeInterval = 3

    init() {
        let d = UserDefaults.standard
        let country = Locale.current.region?.identifier
        region = d.string(forKey: Self.regionKey).flatMap(RadioRegion.init(rawValue:)) ?? RadioRegion.forCountry(country)
        livePauseEnabled = d.object(forKey: Self.livePauseKey) as? Bool ?? true
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)) ?? FileManager.default.temporaryDirectory
        fileURL = base.appendingPathComponent("Radio/radio7.json")
        state.region = region
        player.automaticallyWaitsToMinimizeStalling = true
        loadCache()
        server.start()
    }

    var currentStation: RadioStation? { state.currentStation }
    var song: RadioSong? { state.nowPlayingSong }
    var isPlaying: Bool { isOn && !isPaused }
    #if DEBUG
    /// A stream is open (`-clioRadioProbe`).
    var isConnected: Bool { loadedID != nil }
    #endif

    /// What the lock screen and Control Center show (title, artist, station).
    var nowPlaying: NowPlayingInfo? {
        guard isOn, let station = currentStation else { return nil }
        // The dial place of an added station is not a real frequency.
        let freq = station.fmFrequency.map { String(format: "%.1f MHz", $0) } ?? ""
        let place = freq.isEmpty ? station.name : "\(station.name) · \(freq)"
        if let song {
            return NowPlayingInfo(title: song.title, artist: song.artist.isEmpty ? station.name : song.artist,
                                  album: place, isPlaying: isPlaying)
        }
        return NowPlayingInfo(title: station.name, artist: freq, album: "", isPlaying: isPlaying)
    }

    #if SELF_EDITION
    // MARK: Directory (personal build only)
    // ClioPod ships no station list: App Review rejects radio directories under
    // Guideline 5.2.3. Its stations are the listener's own (below).

    func refreshIfStale() {
        if case let .loaded(date) = state.directoryStatus, Date().timeIntervalSince(date) < Self.cacheMaxAge,
           !state.localStations.isEmpty, Self.loadedArea == RadioAreaStore.shared.signature { return }
        Task { await refresh() }
    }

    /// Local Stations › Refresh: ask the directory again for the iPhone's country.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        lastFound = nil
        defer { isRefreshing = false }
        failover.reset()
        let previous = state.directoryStatus
        state.directoryStatus = .loading
        let session = Self.apiSession()
        defer { session.finishTasksAndInvalidate() }
        var discovered: [String] = []
        if let (data, _) = try? await session.data(from: RadioBrowser.discoveryURL) {
            discovered = RadioBrowser.parseServers(data).shuffled()
        }
        let area = RadioAreaStore.shared.signature
        locality = await RadioLocator.shared.locality()
        // The area chosen in Settings › Radio, else where the user is, else the iPhone's region setting.
        let cc = locality?.countryCode ?? Locale.current.region?.identifier
        for server in RadioBrowser.serverOrder(discovered: discovered) {
            do {
                var stations = try await fetch(session, RadioBrowser.searchURLs(server: server, countryCode: cc, locality: locality))
                if stations.isEmpty, cc != nil {
                    stations = try await fetch(session, [RadioBrowser.searchURL(server: server, countryCode: nil)])
                }
                // The listener's own stations stay in the list a refresh replaces.
                let own = state.localStations.filter { $0.id.hasPrefix(StationSource.idPrefix) }
                setStations(stations + own)
                state.directoryStatus = .loaded(Date())
                Self.loadedArea = area
                lastFound = stations.count
                apiServer = server
                if state.currentStation == nil, let first = state.dialStations.first { state.tune(to: first) }
                Self.log.info("radio: \(stations.count) stations from \(server, privacy: .public), \(stations.filter { $0.fmFrequency != nil }.count) on their FM frequency")
                save()
                return
            } catch {
                Self.log.error("radio: \(server, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        state.directoryStatus = state.localStations.isEmpty ? .failed("network") : previous
        lastFound = 0
    }

    @ObservationIgnored private var apiServer: String?
    /// Which area (`RadioArea.signature`) the cached Local Stations were found for.
    private static var loadedArea: String? {
        get { UserDefaults.standard.string(forKey: "radio.area.loaded") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "radio.area.loaded") }
    }
    /// The user's city or county, for ordering Local Stations (resolved on the device).
    @ObservationIgnored private var locality: RadioLocality?

    /// The first list (the country) must load; the city and region searches add what
    /// they find and are skipped when they fail.
    private func fetch(_ session: URLSession, _ urls: [URL]) async throws -> [RadioStation] {
        var lists: [[RadioBrowser.Entry]] = []
        for (i, url) in urls.enumerated() {
            do {
                let (data, response) = try await session.data(from: url)
                if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw URLError(.badServerResponse) }
                lists.append(try RadioBrowser.parseStations(data))
            } catch {
                if i == 0 { throw error }
            }
        }
        let entries = RadioBrowser.merge(lists)
        let picked = RadioBrowser.selectStations(entries, preferFMIn: region, near: locality)
        if let locality {
            let tiers = Dictionary(entries.map { ($0.stationuuid, locality.tier($0)) }, uniquingKeysWith: { a, _ in a })
            let city = picked.filter { tiers[$0.id] == .city }.count
            let near = picked.filter { tiers[$0.id] == .nearby }.count
            let regional = picked.filter { tiers[$0.id] == .region }.count
            Self.log.info("radio: \(entries.count) found; of \(picked.count) kept, \(city) in the city, \(near) nearby, \(regional) in the region")
        }
        return picked
    }

    private static func apiSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.httpAdditionalHeaders = ["User-Agent": RadioBrowser.userAgent]
        return URLSession(configuration: config)
    }

    /// The directory asks apps to report each station the user starts ("click"):
    /// `/json/url/<stationuuid>`. Only the station id is sent.
    private func countClick(_ id: String) {
        guard let server = apiServer ?? RadioBrowser.fallbackServers.first,
              let url = URL(string: "https://\(server)/json/url/\(id)") else { return }
        let s = Self.apiSession()
        Task {
            _ = try? await s.data(from: url)
            s.finishTasksAndInvalidate()
        }
    }

    #endif

    // MARK: The listener's own stations

    /// Adds stations and returns how many were new. Those already here are left alone.
    @discardableResult
    func add(_ stations: [RadioStation]) -> Int {
        let new = stations.filter { state.station(id: $0.id) == nil }
            .prefix(max(0, StationSource.limit - state.localStations.count))
        guard !new.isEmpty else { return 0 }
        setStations(state.localStations + new)
        if state.currentStation == nil, let first = new.first { state.tune(to: first) }
        save()
        return new.count
    }

    func remove(_ station: RadioStation) {
        if currentStation?.id == station.id { turnOff() }
        state.removePreset(id: station.id)
        setStations(state.localStations.filter { $0.id != station.id })
        save()
    }

    // MARK: The user's controls

    /// ▶ on the tuner (user guide p.29: "Tap Radio on the Home screen, then tap ▶").
    func turnOn() {
        guard !isOn else { resume(); return }
        if state.currentStation == nil, let first = state.dialStations.first { state.tune(to: first) }
        isOn = true
        isPaused = false
        noSignal = false
        state.isPlaying = true
        onStart?()
        how = .direct
        startTicker()
        load(force: true)
    }

    /// ■ (p.30 "Turn off the radio").
    func turnOff() {
        guard isOn else { return }
        stopScan()
        stopStream()
        isOn = false
        isPaused = false
        noSignal = false
        state.isPlaying = false
        ClioLastPlayed.forget()
        ticker?.cancel()
        ticker = nil
        save()
    }

    /// The Play/Pause control and the lock screen: Live Pause, or stop and come back live
    /// when Live Pause is off or the stream cannot be held.
    func pause() {
        guard isOn, !isPaused else { return }
        stopScan()
        remember()
        isPaused = true
        state.livePause.pause(at: Date())
        if livePauseEnabled, canLivePause {
            player.pause()
        } else {
            stopStream()
        }
    }

    func resume() {
        guard isOn, isPaused else { return }
        isPaused = false
        if state.livePause.isExpired(at: Date()) || loadedID == nil {
            // Paused 15 minutes without resuming: the paused radio is cleared (p.30).
            state.livePause.clear()
            // Back from the last launch, or cleared since: this is a start again.
            onStart?()
            load(force: true)
            return
        }
        state.livePause.resume(at: Date())
        PlayerAudioSession.activateForPlayback()
        player.play()
    }

    func togglePause() { isPaused ? resume() : pause() }

    /// ⏮ / ⏭ tap: the next tunable station (p.30).
    func seek(forward: Bool) {
        stopScan()
        state.seekStation(forward: forward, skipping: failover.dead)
        how = forward ? .seekForward : .seekBackward
        stationChanged()
    }

    /// The tuner was dragged to `frequency` (or a list row picked a station).
    func tune(to frequency: Double) {
        stopScan()
        state.tune(to: frequency)
        how = .direct
        stationChanged()
    }

    func tune(to station: RadioStation) {
        stopScan()
        // A pinned or shared station may not be in this city's list.
        keep(station)
        state.tune(to: station)
        how = .direct
        if !isOn { turnOn() } else { stationChanged() }
    }

    func startScan(forward: Bool) {
        guard !state.dialStations.isEmpty else { return }
        if !isOn { turnOn() }
        isScanning = true
        scanForward = forward
        how = .scan
        state.seekStation(forward: forward, skipping: failover.dead)
        scanSince = Date()
        stationChanged()
    }

    /// "Tap the screen to stop scanning."
    func stopScan() {
        guard isScanning else { return }
        isScanning = false
    }

    func toggleFavourite() {
        state.togglePreset()
        save()
    }

    func removeFavourite(_ id: String) {
        state.removePreset(id: id)
        save()
    }

    func clearFavourites() {
        state.clearPresets()
        save()
    }

    /// The tag icon on the Now Playing screen: identify the song with ShazamKit
    /// (the same matching the watch does, no microphone) and keep the match with
    /// its Apple Music catalog id; when nothing is recognised, fall back to the
    /// stream's own song info, as the watch does.
    /// What a press of "tag" did, for the screen to say so.
    enum TagOutcome: Equatable {
        case added(RadioSong)
        case alreadyTagged(RadioSong)
        case notRecognised
    }

    /// The last outcome and when it happened; the radio screen shows it briefly.
    private(set) var lastTagOutcome: (outcome: TagOutcome, date: Date)?

    @discardableResult
    func tagCurrentSong() async -> TagOutcome? {
        guard !isTagging, isPlaying, let station = currentStation else { return nil }
        isTagging = true
        defer { isTagging = false }
        let shazam = await RadioShazam.identify(station)
        let found: RadioSong?
        if let shazam {
            found = RadioSong(title: shazam.title, artist: shazam.artist, station: station.name, stationID: station.id,
                              date: Date(), source: .shazam, appleMusicID: shazam.appleMusicID)
        } else if let song {
            found = RadioSong(title: song.title, artist: song.artist, station: station.name, stationID: station.id,
                              date: Date(), source: .streamMetadata)
        } else {
            found = nil
        }
        guard let found else {
            Self.log.info("tag: nothing recognised and the station sends no song info")
            lastTagOutcome = (.notRecognised, Date())
            return .notRecognised
        }
        let added = state.tag(found)
        save()
        Self.log.info("tag \(found.source.rawValue, privacy: .public): \(found.artist, privacy: .public) — \(found.title, privacy: .public) added=\(added, privacy: .public)")
        let outcome: TagOutcome = added ? .added(found) : .alreadyTagged(found)
        lastTagOutcome = (outcome, Date())
        return outcome
    }

    func untag(_ song: RadioSong) {
        state.untag(song)
        save()
    }

    func tag(_ song: RadioSong) {
        state.tag(song)
        save()
    }

    // Live Pause controls (p.31)

    func skipBack() { setBehind(LivePauseBar(recorded: recorded, behind: behind).skippingBack()) }
    func skipForward(_ s: TimeInterval = LivePauseState.skipInterval) {
        setBehind(LivePauseBar(recorded: recorded, behind: behind).skippingForward(s))
    }

    func setBehind(_ seconds: TimeInterval) {
        guard isOn, canLivePause, let item = player.currentItem, let range = item.seekableTimeRanges.last?.timeRangeValue else { return }
        let end = range.end.seconds - holdBack(item) - (liveLag.isFinite ? liveLag : 0)
        let target = max(range.start.seconds, end - seconds)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        behind = min(recorded, max(0, seconds))
        if isPaused {
            // Moving the knob while paused keeps it paused at the new place.
            state.livePause.resume(at: Date())
            state.livePause.pause(at: Date())
        }
    }

    // MARK: Playback

    private func stationChanged() {
        noSignal = false
        guard isOn else { save(); return }
        isPaused = false
        recorded = 0
        behind = 0
        if currentStation?.id != loadedID { stopStream() }
        pendingID = currentStation?.id
        pendingSince = Date()
    }

    private func stopStream() {
        statusObservation = nil
        metadataDelegate = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        recorder?.stop()
        recorder = nil
        server.publish(nil, session: "")
        loadedID = nil
        path = nil
        itemStarted = false
        canLivePause = false
    }

    /// Starts the tuned station on its first path.
    private func load(force: Bool = false) {
        guard isOn, let station = currentStation else {
            stopStream()
            return
        }
        guard force || station.id != loadedID else { return }
        stopStream()
        heard = false
        start(station, path: failover.firstPath(isHLS: station.isHLS))
        #if SELF_EDITION
        countClick(station.id)
        #endif
    }

    private func start(_ station: RadioStation, path: RadioStreamFailover.Path) {
        guard let url = URL(string: station.streamURL) else { return }
        failover.started(station.id, path: path)
        self.path = path
        loadedID = station.id
        attemptStarted = Date()
        itemStarted = false
        remember()
        PlayerAudioSession.activateForPlayback()
        Self.log.info("radio tune \(station.name, privacy: .public) \(self.state.frequencyMHz, format: .fixed(precision: 1)) \(path == .timeshift ? "live pause" : "direct", privacy: .public)")
        switch path {
        case .timeshift:
            let id = station.id
            let rec = RadioRecorder(window: LivePauseState.window) { [weak self] reason in
                Task { @MainActor in self?.failed(id, reason: reason) }
            }
            session = UUID().uuidString
            recorder = rec
            server.publish(rec, session: session)
            rec.start(url)
        case .direct:
            startItem(url: url, stationID: station.id)
        }
    }

    private func startItem(url: URL, stationID: String) {
        let item = AVPlayerItem(url: url)
        let output = AVPlayerItemMetadataOutput(identifiers: nil)
        let delegate = MetadataDelegate { [weak self] text in
            guard let self, self.loadedID == stationID, self.path == .direct else { return }
            self.state.applyStreamMetadata(text, at: Date())
        }
        output.setDelegate(delegate, queue: .main)
        item.add(output)
        metadataDelegate = delegate
        statusObservation = item.observe(\.status, options: [.new]) { @Sendable [weak self] item, _ in
            let failed = item.status == .failed
            if failed {
                let e = item.error as NSError?
                let ev = item.errorLog()?.events.last
                Self.log.error("radio item failed: \(e?.domain ?? "", privacy: .public) \(e?.code ?? 0) \(String(describing: e?.userInfo[NSUnderlyingErrorKey]), privacy: .public) log: \(ev?.errorStatusCode ?? 0) \(ev?.errorComment ?? "", privacy: .public) \(ev?.uri ?? "", privacy: .public)")
            }
            Task { @MainActor in
                guard let self, self.loadedID == stationID, failed else { return }
                self.failed(stationID, reason: .playerFailed)
            }
        }
        player.replaceCurrentItem(with: item)
        liveLag = .infinity
        itemStarted = true
        if !isPaused { player.play() }
    }

    private func failed(_ id: String, reason: RadioStreamFailover.Reason) {
        guard isOn, id == loadedID else { return }
        Self.log.error("radio stream failed: \(String(describing: reason), privacy: .public)")
        let others = state.dialStations.contains { $0.id != id && !failover.dead.contains($0.id) }
        let decision = failover.failed(id, reason: reason, how: how, othersAvailable: others)
        switch decision {
        case let .retry(p):
            guard let station = currentStation, station.id == id else { return }
            stopStream()
            start(station, path: p)
        case let .seek(forward):
            stopStream()
            state.seekStation(forward: forward, skipping: failover.dead)
            pendingID = currentStation?.id
            pendingSince = .distantPast
        case .noSignal:
            stopStream()
            stopScan()
            noSignal = true
        }
    }

    private func holdBack(_ item: AVPlayerItem) -> TimeInterval {
        let r = item.recommendedTimeOffsetFromLive.seconds
        return r.isFinite && r > 0 ? r : 3
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                self?.tick()
            }
        }
    }

    private func tick() {
        guard isOn else { return }
        let now = Date()
        // A station the dial rests on starts after the settle time.
        if let pending = pendingID, now.timeIntervalSince(pendingSince) >= Self.settle {
            pendingID = nil
            if pending == currentStation?.id, !isPaused { load() }
        }
        if isScanning, now.timeIntervalSince(scanSince) >= RadioScan.dwell {
            scanSince = now
            state.seekStation(forward: scanForward, skipping: failover.dead)
            stationChanged()
        }
        guard let id = loadedID else { return }
        if path == .timeshift, let rec = recorder {
            let snap = rec.snapshot
            recorded = snap.recorded
            if !itemStarted {
                if snap.recorded >= Self.startBuffer {
                    startItem(url: URL(string: "http://127.0.0.1:\(server.port)/\(session)/live.m3u8")!, stationID: id)
                    canLivePause = true
                } else if now.timeIntervalSince(attemptStarted) > RadioStreamFailover.startTimeout {
                    failed(id, reason: .timeout)
                    return
                }
            } else if rec.secondsSinceData > RadioStreamFailover.stallTimeout {
                failed(id, reason: .timeout)
                return
            }
            if let item = player.currentItem, item.status == .readyToPlay,
               let range = item.seekableTimeRanges.last?.timeRangeValue {
                // AVPlayer settles a few seconds further back than its recommended
                // offset; the smallest lag seen on this item counts as "live" (-00:00).
                let raw = max(0, range.end.seconds - holdBack(item) - item.currentTime().seconds)
                liveLag = min(liveLag, raw)
                behind = min(recorded, max(0, raw - liveLag))
                // The song at the playing position, not the live one.
                let position = snap.total - behind - holdBack(item)
                if let text = rec.metadata(at: position) { state.applyStreamMetadata(text, at: now) }
            }
        } else if let item = player.currentItem {
            if item.status != .readyToPlay, now.timeIntervalSince(attemptStarted) > RadioStreamFailover.startTimeout {
                failed(id, reason: .timeout)
                return
            }
            // An HLS station with a DVR window can be held and rewound like the recorder.
            if let range = item.seekableTimeRanges.last?.timeRangeValue, range.duration.seconds > 30 {
                canLivePause = true
                recorded = min(LivePauseState.window, range.duration.seconds)
                behind = min(recorded, max(0, range.end.seconds - holdBack(item) - item.currentTime().seconds))
            } else {
                canLivePause = false
                recorded = 0
                behind = 0
            }
        }
        if !heard, player.timeControlStatus == .playing {
            heard = true
            failover.playing(id)
        }
        if !isPaused, heard, now.timeIntervalSince(remembered) > 30 { remember() }
        if isPaused, state.livePause.isExpired(at: now) {
            Self.log.info("live pause expired")
            stopStream()
            state.livePause.clear()
        }
        save()
    }

    // MARK: The station across launches (2026-12-22)

    @ObservationIgnored private var remembered = Date.distantPast

    /// The station in Now Playing, and when it last played.
    private func remember() {
        guard let station = currentStation else { return }
        remembered = Date()
        ClioLastPlayed.note(.station(station))
    }

    /// Shows the station that was in Now Playing when ClioPod closed, paused.
    /// Nothing connects until Play, which starts live.
    func restore(_ station: RadioStation) -> Bool {
        guard !isOn else { return false }
        keep(station)
        state.tune(to: station)
        guard currentStation?.id == station.id else { return false }
        how = .direct
        isOn = true
        isPaused = true
        state.isPlaying = true
        startTicker()
        return true
    }

    /// Puts a station that is not in the list on the dial.
    private func keep(_ station: RadioStation) {
        guard state.station(id: station.id) == nil else { return }
        state.setLocalStations(state.localStations + [station])
    }

    /// A new list. ClioPod: the station in Now Playing stays tuned, even when the
    /// new list does not have it or gives it another place.
    private func setStations(_ stations: [RadioStation]) {
        let current = isOn ? currentStation : nil
        state.setLocalStations(stations)
        guard let current else { return }
        keep(current)
        if currentStation?.id != current.id { state.tune(to: current) }
    }

    // MARK: Persistence

    private func loadCache() {
        guard let data = try? Data(contentsOf: fileURL),
              let archive = try? JSONDecoder().decode(RadioState.Archive.self, from: data) else { return }
        state.restore(archive)
        lastSaved = archive
        #if !SELF_EDITION
        // TestFlight builds 1-3 cached a directory's stations here: drop them once.
        let done = "clioRadioOwnStations"
        guard !UserDefaults.standard.bool(forKey: done) else { return }
        UserDefaults.standard.set(true, forKey: done)
        state.setLocalStations([])
        #endif
    }

    private func save() {
        let archive = state.archive(countryCode: Locale.current.region?.identifier)
        guard archive != lastSaved else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(archive).write(to: fileURL, options: .atomic)
            lastSaved = archive
        } catch {
            Self.log.error("radio save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// AVPlayer's own media services died (QA1749): start the station again, paused.
    func mediaServicesReset() {
        guard isOn else { return }
        stopStream()
        isPaused = true
    }

    #if DEBUG
    /// Screenshot routes: a few stations without the network.
    func loadDemoStations() {
        let demo = (0..<8).map { i in
            RadioStation(id: "demo-\(i)", name: ["ICRT", "Hit FM", "Kiss Radio", "News 98", "Classical", "Jazz Live",
                                                 "City Pop", "Rock 100"][i],
                         streamURL: "https://example.invalid/\(i)", fmFrequency: [100.7, 90.1, 99.9, 98.1, 97.7, 101.9, 94.3, 100.3][i])
        }
        state.setLocalStations(demo)
        state.directoryStatus = .loaded(Date())
        state.tune(to: demo[5])
    }

    /// Screenshot stand-in stations for the ClioPod Radio screen (Debug only):
    /// the city's stations without the network.
    func loadClioDemoStations() {
        let specs: [(String, String, Double)] = [
            ("城南廣播", "新聞與談話", 100.7),
            ("海線音樂台", "流行音樂", 99.9),
            ("山城之音", "竹科廣播", 97.7),
            ("Coastline FM", "全國", 90.1),
            ("Night Owl Radio", "流行音樂", 99.1),
            ("Metro Talk", "新聞與談話", 98.1),
        ]
        let demo = specs.enumerated().map { i, s in
            RadioStation(id: "clio-demo-\(i)", name: s.0,
                         streamURL: ClioDebug.radioURL ?? "https://example.invalid/\(i)",
                         fmFrequency: s.2)
        }
        state.setLocalStations(demo)
        state.directoryStatus = .loaded(Date())
        state.tune(to: demo[0])
    }
    #endif
}

/// ICY `StreamTitle` and HLS ID3 titles from AVPlayer (the direct path).
private final class MetadataDelegate: NSObject, AVPlayerItemMetadataOutputPushDelegate {
    let handle: @MainActor (String) -> Void

    init(handle: @escaping @MainActor (String) -> Void) { self.handle = handle }

    nonisolated func metadataOutput(_ output: AVPlayerItemMetadataOutput, didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
                                    from track: AVPlayerItemTrack?) {
        nonisolated(unsafe) let items = groups.flatMap(\.items)
        Task { @MainActor in
            var raw: String?
            var title: String?
            var artist: String?
            for item in items {
                let value = try? await item.load(.stringValue)
                if item.identifier == .icyMetadataStreamTitle { raw = value }
                else if item.commonKey == .commonKeyTitle { title = value }
                else if item.commonKey == .commonKeyArtist { artist = value }
            }
            if let text = raw ?? title.map({ t in artist.map { "\($0) - \(t)" } ?? t }) { self.handle(text) }
        }
    }
}
