import AVFoundation
import Foundation
import NanoOnWatchCore
import os
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

/// The radio's station list: the public Radio Browser directory filtered to the
/// watch's region ("Local Stations"), cached on disk so the dial and lists work
/// offline. Favourites, Recent and Tagged Songs live in the same file.
@MainActor
final class RadioDirectory {
    nonisolated static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "radio")
    /// Refresh on open when the cache is older than this.
    static let maxAge: TimeInterval = 7 * 24 * 3600

    private let store: PlayerOSStore
    private let fileURL: URL
    private var lastSaved: RadioState.Archive?
    private var refreshing = false

    init(store: PlayerOSStore) {
        self.store = store
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        fileURL = base.appendingPathComponent(AppIdentity.watchLibrary + "/Radio/radio.json")
    }

    /// The watch's region (Settings › Region on the iPhone/watch), as an ISO country code.
    var countryCode: String? { Locale.current.region?.identifier }

    func loadCache() {
        guard let data = try? Data(contentsOf: fileURL),
              let archive = try? JSONDecoder().decode(RadioState.Archive.self, from: data) else {
            Self.log.info("radio cache: none")
            return
        }
        store.radio.restore(archive)
        lastSaved = archive
        Self.log.info("radio cache: \(archive.stations.count) stations for \(archive.countryCode ?? "-", privacy: .public), \(archive.presets.count) favourites, \(archive.history.count) recent, \(archive.taggedSongs.count) tagged")
    }

    /// Called on every tick; writes only when something worth keeping changed.
    func saveIfNeeded() {
        let archive = store.radio.archive(countryCode: countryCode)
        guard archive != lastSaved else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(archive).write(to: fileURL, options: .atomic)
            lastSaved = archive
        } catch {
            Self.log.error("radio cache write failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    #if SELF_EDITION
    // ClioPod ships no station list (App Review Guideline 5.2.3): the watch plays
    // the stations the listener added on iPhone.

    /// Opening the radio refreshes a missing or stale list.
    func refreshIfStale() {
        switch store.radio.directoryStatus {
        case let .loaded(date) where Date().timeIntervalSince(date) < Self.maxAge && !store.radio.localStations.isEmpty
            && Self.loadedArea == RadioAreaStore.shared.signature:
            return
        case .loading:
            return
        default:
            Task { await refresh() }
        }
    }

    /// "重新整理": discover a server, ask for the region's stations, fall back to the
    /// most-voted stations worldwide when the region has none. Keeps the cached list
    /// when every server fails.
    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let previous = store.radio.directoryStatus
        store.radio.directoryStatus = .loading
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.httpAdditionalHeaders = ["User-Agent": RadioBrowser.userAgent]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var discovered: [String] = []
        if let (data, _) = try? await session.data(from: RadioBrowser.discoveryURL) {
            discovered = RadioBrowser.parseServers(data)
        }
        let servers = RadioBrowser.serverOrder(discovered: discovered)
        Self.log.info("radio directory: servers \(servers.joined(separator: ","), privacy: .public); region \(self.countryCode ?? "-", privacy: .public)")
        let area = RadioAreaStore.shared.signature
        locality = await RadioLocator.shared.locality()
        // The iPhone's Settings › Radio area, else where the user is, else the watch's region setting.
        let cc = locality?.countryCode ?? countryCode
        for server in servers {
            do {
                var stations = try await fetch(session, RadioBrowser.searchURLs(server: server, countryCode: cc, locality: locality))
                if stations.isEmpty, cc != nil {
                    Self.log.info("radio directory: no stations for \(cc ?? "-", privacy: .public); using worldwide")
                    stations = try await fetch(session, [RadioBrowser.searchURL(server: server, countryCode: nil)])
                }
                store.radio.setLocalStations(stations)
                store.radio.directoryStatus = .loaded(Date())
                Self.loadedArea = area
                if store.radio.currentStation == nil, let first = store.radio.dialStations.first {
                    store.radio.tune(to: first)
                }
                Self.log.info("radio directory: \(stations.count) stations from \(server, privacy: .public)")
                for s in stations.prefix(5) {
                    Self.log.info("  \(String(format: "%.1f", self.store.radio.frequency(of: s) ?? 0), privacy: .public) \(s.name, privacy: .public) \(s.codec, privacy: .public) \(s.bitrate) \(s.streamURL, privacy: .public)")
                }
                saveIfNeeded()
                return
            } catch {
                Self.log.error("radio directory: \(server, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        store.radio.directoryStatus = store.radio.localStations.isEmpty ? .failed("network") : previous
    }

    /// The user's city or county, for ordering Local Stations (resolved on the device).
    private var locality: RadioLocality?
    /// Which area (`RadioArea.signature`) the cached Local Stations were found for.
    private static var loadedArea: String? {
        get { UserDefaults.standard.string(forKey: "radio.area.loaded") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "radio.area.loaded") }
    }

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
        let picked = RadioBrowser.selectStations(entries, near: locality)
        if let locality {
            let tiers = Dictionary(entries.map { ($0.stationuuid, locality.tier($0)) }, uniquingKeysWith: { a, _ in a })
            let city = picked.filter { tiers[$0.id] == .city }.count
            let near = picked.filter { tiers[$0.id] == .nearby }.count
            let regional = picked.filter { tiers[$0.id] == .region }.count
            Self.log.info("radio: \(entries.count) found; of \(picked.count) kept, \(city) in the city, \(near) nearby, \(regional) in the region")
        }
        return picked
    }
    #endif
}

/// Plays the tuned station with AVPlayer and turns its timed metadata into the RDS
/// line and Recent Songs. The store says what should happen (radio on, station,
/// Live Pause); `reconcile()` makes the player match. Shares the audio session and
/// the system Now Playing entry with the music engine: one audio owner at a time.
@MainActor
final class RadioEngine: NSObject, AVPlayerItemMetadataOutputPushDelegate {
    nonisolated static let log = RadioDirectory.log

    private let store: PlayerOSStore
    private let nowPlaying: PlayerNowPlayingSession
    private let player = AVPlayer()
    private var loadedStationID: String?
    private var activating = false
    private var lastLogSecond = -1
    private var statusObservation: NSKeyValueObservation?
    private var lastSignature = ""
    /// Turning the crown sweeps across stations; a stream starts only once the dial
    /// has rested on a station this long.
    private static let settleTime: TimeInterval = 0.4
    private var pendingID: String?
    private var pendingSince = Date.distantPast

    init(store: PlayerOSStore, nowPlaying: PlayerNowPlayingSession) {
        self.store = store
        self.nowPlaying = nowPlaying
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
    }

    func reconcile() {
        let radio = store.radio
        let wanted = radio.isPlaying ? radio.currentStation : nil

        if wanted?.id != loadedStationID {
            if wanted == nil {
                load(nil)
            } else if pendingID != wanted?.id {
                pendingID = wanted?.id
                pendingSince = Date()
                if loadedStationID != nil { load(nil) }
            } else if Date().timeIntervalSince(pendingSince) >= Self.settleTime {
                load(wanted)
            }
        } else {
            pendingID = nil
        }
        guard loadedStationID != nil else {
            publishIfChanged()
            return
        }

        let now = Date()
        if radio.livePause.isExpired(at: now) {
            // Paused for the whole window: the paused broadcast is dropped (user guide p.30).
            Self.log.info("live pause expired: back to live")
            store.radio.livePause.clear()
            load(radio.currentStation, force: true)
            return
        }
        if radio.isLivePaused {
            if player.timeControlStatus != .paused {
                player.pause()
                Self.log.info("live pause at \(self.player.currentTime().seconds, format: .fixed(precision: 1))")
            }
        } else if player.timeControlStatus == .paused, !activating {
            activating = true
            Task {
                let ok = await AudioSessionCoordinator.shared.activate(for: .music)
                activating = false
                guard self.store.radio.isPlaying, !self.store.radio.isLivePaused else { return }
                if ok {
                    self.player.play()
                    Self.log.info("radio play behind live \(self.store.radio.livePause.behindLive(at: Date()), format: .fixed(precision: 1)) s")
                    await self.nowPlaying.becomePrimary()
                } else {
                    // No audio route (no Bluetooth headphones on a real watch).
                    self.store.radio.isPlaying = false
                    self.store.showInformationalOverlay(
                        title: String(localized: "Can't Play"),
                        message: String(localized: "Connect Bluetooth headphones to listen to the radio."))
                }
            }
        }

        if let item = player.currentItem, player.timeControlStatus == .playing {
            let t = Int(item.currentTime().seconds.isFinite ? item.currentTime().seconds : 0)
            if t % 5 == 0, t != lastLogSecond {
                lastLogSecond = t
                Self.log.info("radio playing t=\(t) s rate=\(self.player.rate, format: .fixed(precision: 1)) loaded=\(self.loadedSeconds(item), format: .fixed(precision: 1)) s")
            }
        }
        publishIfChanged()
    }

    private var zh: Bool { store.settings.language == .zhTW }

    /// Long press on LIVE: drop the paused broadcast and reconnect at the live edge.
    func goLive() {
        guard store.radio.isPlaying else { return }
        store.radio.livePause.clear()
        load(store.radio.currentStation, force: true)
    }

    /// Seconds of the station heard since it was tuned, up to the 15 minutes kept (p.30).
    var recorded: TimeInterval {
        guard let t = player.currentItem?.currentTime().seconds, t.isFinite else { return 0 }
        return min(LivePauseState.window, max(0, t) + store.radio.livePause.behindLive(at: Date()))
    }

    /// Whether what was heard `seconds` behind live is still there. Many stations send
    /// a stream that cannot go back.
    func canMove(toBehind seconds: TimeInterval) -> Bool {
        guard let item = player.currentItem else { return false }
        let t = CMTime(seconds: target(behind: seconds, item), preferredTimescale: 600)
        return item.seekableTimeRanges.contains { $0.timeRangeValue.containsTime(t) }
    }

    func move(toBehind seconds: TimeInterval) {
        guard seconds >= 1 else { return goLive() }
        guard let item = player.currentItem, canMove(toBehind: seconds) else { return }
        item.seek(to: CMTime(seconds: target(behind: seconds, item), preferredTimescale: 600), completionHandler: nil)
        store.radio.livePause.move(toBehind: seconds, at: Date())
    }

    private func target(behind seconds: TimeInterval, _ item: AVPlayerItem) -> TimeInterval {
        item.currentTime().seconds + store.radio.livePause.behindLive(at: Date()) - seconds
    }

    private func loadedSeconds(_ item: AVPlayerItem) -> Double {
        item.loadedTimeRanges.map(\.timeRangeValue).map { $0.duration.seconds }.filter(\.isFinite).reduce(0, +)
    }

    private func load(_ station: RadioStation?, force: Bool = false) {
        guard force || station?.id != loadedStationID else { return }
        statusObservation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        loadedStationID = station?.id
        lastLogSecond = -1
        guard let station, let url = URL(string: station.streamURL) else {
            if station == nil { Self.log.info("radio off") }
            publishIfChanged()
            return
        }
        let item = AVPlayerItem(url: url)
        let output = AVPlayerItemMetadataOutput(identifiers: nil)
        output.setDelegate(self, queue: .main)
        item.add(output)
        statusObservation = item.observe(\.status, options: [.new]) { @Sendable [weak self] item, _ in
            let status = item.status
            let message = item.error?.localizedDescription ?? ""
            Task { @MainActor in self?.itemStatusChanged(status, message: message, stationID: station.id) }
        }
        player.replaceCurrentItem(with: item)
        Self.log.info("radio tune \(station.name, privacy: .public) \(String(format: "%.1f", self.store.radio.frequencyMHz), privacy: .public) MHz \(station.codec, privacy: .public) \(station.streamURL, privacy: .public)")
        publishIfChanged()
    }

    private func itemStatusChanged(_ status: AVPlayerItem.Status, message: String, stationID: String) {
        guard stationID == loadedStationID else { return }
        switch status {
        case .readyToPlay:
            Self.log.info("radio stream ready")
        case .failed:
            Self.log.error("radio stream failed: \(message, privacy: .public)")
            store.radio.isPlaying = false
            store.showInformationalOverlay(title: String(localized: "Can't Play"),
                                           message: String(localized: "The station isn't responding. Try again later or choose another station."))
        default:
            break
        }
    }

    private func publishIfChanged() {
        let r = store.radio
        let signature = "\(r.isPlaying)|\(r.currentStation?.id ?? "")|\(r.isLivePaused)|\(r.nowPlayingSong?.id ?? "")"
        guard signature != lastSignature else { return }
        lastSignature = signature
        nowPlaying.update(from: store)
    }

    // MARK: Metadata (ICY StreamTitle for Shoutcast/Icecast, ID3 for HLS)

    nonisolated func metadataOutput(_ output: AVPlayerItemMetadataOutput,
                                    didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
                                    from track: AVPlayerItemTrack?) {
        // Delivered on the main queue (setDelegate(_:queue: .main)); AVMetadataItem is immutable.
        nonisolated(unsafe) let items = groups.flatMap(\.items)
        Task { @MainActor in
            var raw: String?
            var title: String?
            var artist: String?
            for item in items {
                let value = try? await item.load(.stringValue)
                if item.identifier == .icyMetadataStreamTitle {
                    raw = value
                } else if item.commonKey == .commonKeyTitle {
                    title = value
                } else if item.commonKey == .commonKeyArtist {
                    artist = value
                }
            }
            guard let text = raw ?? title.map({ t in artist.map { "\($0) - \(t)" } ?? t }) else { return }
            if let song = self.store.radio.applyStreamMetadata(text, at: Date()) {
                Self.log.info("radio metadata: \(song.artist, privacy: .public) — \(song.title, privacy: .public)")
                self.publishIfChanged()
            }
        }
    }
}

/// "標記" with ShazamKit. watchOS cannot tap AVPlayer's audio (`audioTapProcessor`
/// is unavailable on watchOS), and the microphone would hear the room, not the
/// headphones. So the tagger downloads ~12 s of the same stream on its own
/// connection, decodes it with AVAudioFile, and matches that signature. HLS streams
/// (segment playlists) and failures fall back to the stream's own title/artist.
@MainActor
final class RadioTagger {
    nonisolated static let log = RadioDirectory.log
    private let store: PlayerOSStore
    private(set) var isTagging = false

    init(store: PlayerOSStore) { self.store = store }

    func tagCurrentSong() async {
        let zh = store.settings.language == .zhTW
        guard !isTagging, let station = store.radio.currentStation, store.radio.isPlaying else { return }
        isTagging = true
        defer { isTagging = false }
        store.showInformationalOverlay(title: String(localized: "Tagging…"), message: station.name)

        let shazam = await RadioShazam.identify(station)
        let song: RadioSong?
        if let shazam {
            song = RadioSong(title: shazam.title, artist: shazam.artist, station: station.name, stationID: station.id,
                             date: Date(), source: .shazam, appleMusicID: shazam.appleMusicID)
        } else if let fromStream = store.radio.nowPlayingSong {
            song = RadioSong(title: fromStream.title, artist: fromStream.artist, station: station.name,
                             stationID: station.id, date: Date(), source: .streamMetadata)
        } else {
            song = nil
        }
        guard let song else {
            PlayerFeedback.play(.failure)
            store.showInformationalOverlay(title: String(localized: "Can't Tag"),
                                           message: String(localized: "The song wasn't recognised and the station sends no song info."))
            return
        }
        let added = store.radio.tag(song)
        PlayerFeedback.play(.success)
        Self.log.info("tag \(song.source.rawValue, privacy: .public): \(song.artist, privacy: .public) — \(song.title, privacy: .public) added=\(added, privacy: .public)")
        store.showInformationalOverlay(title: added ? String(localized: "Tagged") : String(localized: "Already Tagged"),
                                       message: song.artist.isEmpty ? song.title : "\(song.title) — \(song.artist)")
    }

}

@MainActor
enum PlayerFeedback {
    enum Event { case start, stop, success, failure }
    static func play(_ event: Event) {
        #if os(watchOS)
        switch event {
        case .start: WKInterfaceDevice.current().play(.start)
        case .stop: WKInterfaceDevice.current().play(.stop)
        case .success: WKInterfaceDevice.current().play(.success)
        case .failure: WKInterfaceDevice.current().play(.failure)
        }
        #else
        switch event {
        case .start, .stop: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .success, .failure: UINotificationFeedbackGenerator().notificationOccurred(event == .success ? .success : .error)
        }
        #endif
    }
}
