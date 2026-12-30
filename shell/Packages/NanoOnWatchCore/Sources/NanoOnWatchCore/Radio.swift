import Foundation

// The nano's FM radio, carried onto internet radio (docs/NANO6-WATCH-REAL-DATA.md):
// stations come from the public Radio Browser directory, the tuner dial keeps the
// FM metaphor by giving every station a fixed frequency (`RadioDial`), RDS becomes
// the stream's ICY / timed metadata, and iTunes Tagging becomes ShazamKit.

/// One station from the directory, as `TRadioLocalStationsCntlr` lists it.
public struct RadioStation: Identifiable, Hashable, Codable, Sendable {
    /// Radio Browser `stationuuid`: stable across directory refreshes.
    public let id: String
    public let name: String
    /// `url_resolved`: the stream itself, not a playlist file.
    public let streamURL: String
    /// Upper-cased codec as the directory reports it ("MP3", "AAC", "AAC+", or "UNKNOWN" for some HLS).
    public let codec: String
    public let bitrate: Int
    public let isHLS: Bool
    public let countryCode: String
    public let votes: Int
    public let clickCount: Int
    /// The FM frequency (MHz) the station simulcasts on, read from its directory name
    /// or tags (`RadioFMFrequency`); nil when the directory gives none. Absent in
    /// archives written before it existed.
    public let fmFrequency: Double?
    /// The directory's `favicon`: the station's logo, https only. Nil when it has
    /// none, and in archives written before it existed.
    public let logoURL: URL?

    public init(id: String, name: String, streamURL: String, codec: String = "MP3", bitrate: Int = 128,
                isHLS: Bool = false, countryCode: String = "", votes: Int = 0, clickCount: Int = 0,
                fmFrequency: Double? = nil, logoURL: URL? = nil) {
        self.id = id
        self.name = name
        self.streamURL = streamURL
        self.codec = codec
        self.bitrate = bitrate
        self.isHLS = isHLS
        self.countryCode = countryCode
        self.votes = votes
        self.clickCount = clickCount
        self.fmFrequency = fmFrequency
        self.logoURL = logoURL
    }
}

/// A song heard on the radio (`TRadioTrackHistoryCntlr`) or tagged (`TRadioTagListCntlr`).
public struct RadioSong: Identifiable, Hashable, Codable, Sendable {
    public enum Source: String, Codable, Sendable {
        /// The station's own stream metadata (ICY `StreamTitle` / timed metadata): the RDS of internet radio.
        case streamMetadata
        /// Identified by ShazamKit from the stream audio.
        case shazam
    }

    public let title: String
    public let artist: String
    /// Station name at the time, shown as the subtitle.
    public let station: String
    public let stationID: String?
    public let date: Date
    public let source: Source
    /// Apple Music catalog id from a ShazamKit match, when there is one.
    public let appleMusicID: String?

    /// Same song on the same station: date and source do not make it a different entry.
    public var id: String { "\(stationID ?? station)|\(title)|\(artist)" }

    public init(title: String, artist: String, station: String, stationID: String? = nil,
                date: Date = Date(timeIntervalSince1970: 0), source: Source = .streamMetadata,
                appleMusicID: String? = nil) {
        self.title = title
        self.artist = artist
        self.station = station
        self.stationID = stationID
        self.date = date
        self.source = source
        self.appleMusicID = appleMusicID
    }

    public func sameSong(as other: RadioSong) -> Bool {
        title.caseInsensitiveCompare(other.title) == .orderedSame
            && artist.caseInsensitiveCompare(other.artist) == .orderedSame
    }
}

// MARK: - Dial mapping

/// Stations onto the FM dial. Every region's band is a list of channel slots
/// (`minFreq`, `minFreq + step`, … `maxFreq`). A station's home slot is
/// FNV-1a-64(station id) mod slot count, so the same station keeps the same
/// frequency across refreshes, launches and devices. Stations are placed in the
/// order given (favourites first, then local stations by popularity); a station whose
/// home slot is taken moves up one slot at a time, wrapping to the bottom of the band.
/// A full band leaves the rest unplaced.
public enum RadioDial {
    public static func slotCount(_ region: RadioRegion) -> Int {
        Int(((region.maxFreq - region.minFreq) / region.stepMHz).rounded()) + 1
    }

    /// Frequency of slot `i`, rounded to 0.1 MHz.
    public static func frequency(slot i: Int, region: RadioRegion) -> Double {
        ((region.minFreq + Double(i) * region.stepMHz) * 10).rounded() / 10
    }

    /// The slot nearest to `frequency`, clamped to the band.
    public static func slot(nearest frequency: Double, region: RadioRegion) -> Int {
        let raw = ((frequency - region.minFreq) / region.stepMHz).rounded()
        return max(0, min(slotCount(region) - 1, Int(raw)))
    }

    /// The channel a real FM frequency is on, or nil when it is outside the band or more
    /// than half a step from every channel (an odd-decimal US frequency on a 0.1 grid is
    /// fine; 88.0 on the Americas' 0.2 grid is not).
    public static func channel(for frequency: Double, region: RadioRegion) -> Int? {
        guard frequency.isFinite, frequency >= region.minFreq - 1e-6, frequency <= region.maxFreq + 1e-6 else { return nil }
        let slot = slot(nearest: frequency, region: region)
        return abs(self.frequency(slot: slot, region: region) - frequency) < region.stepMHz / 2 - 1e-6 ? slot : nil
    }

    public static func homeSlot(stationID: String, region: RadioRegion) -> Int {
        Int(fnv1a64(stationID) % UInt64(slotCount(region)))
    }

    /// Station id → frequency. Duplicated ids keep their first placement. An id in
    /// `pinned` (a saved favourite) goes first, on its pinned frequency when that is a
    /// free channel of this region; every other id takes its home slot or the next free
    /// one after it, in list order.
    ///
    /// `known` holds the FM frequency a station simulcasts on (`RadioStation.fmFrequency`).
    /// After the pinned favourites, such a station takes the channel nearest its real
    /// frequency when that channel lies inside this region's band (within half a
    /// step) and is still free; otherwise it falls back to the hashed slot.
    public static func assign(_ stationIDs: [String], region: RadioRegion,
                              pinned: [String: Double] = [:], known: [String: Double] = [:]) -> [String: Double] {
        let count = slotCount(region)
        var taken = [Bool](repeating: false, count: count)
        var result: [String: Double] = [:]
        var placed = 0
        for id in stationIDs where result[id] == nil && placed < count {
            guard let f = pinned[id] else { continue }
            let slot = slot(nearest: f, region: region)
            guard !taken[slot], abs(frequency(slot: slot, region: region) - f) < 1e-6 else { continue }
            taken[slot] = true
            placed += 1
            result[id] = f
        }
        for id in stationIDs where result[id] == nil && placed < count {
            guard let f = known[id], let slot = channel(for: f, region: region), !taken[slot] else { continue }
            taken[slot] = true
            placed += 1
            result[id] = frequency(slot: slot, region: region)
        }
        for id in stationIDs where result[id] == nil {
            guard placed < count else { break }
            var slot = homeSlot(stationID: id, region: region)
            while taken[slot] { slot = (slot + 1) % count }
            taken[slot] = true
            placed += 1
            result[id] = frequency(slot: slot, region: region)
        }
        return result
    }

    static func fnv1a64(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 {
            h ^= UInt64(b)
            h &*= 0x0000_0100_0000_01b3
        }
        return h
    }
}

// MARK: - Stream metadata (RDS)

public enum StreamTitle {
    /// Parse an ICY `StreamTitle` ("Artist - Title") into title and artist. Accepts the
    /// raw `StreamTitle='…';` form too. Returns nil for an empty title or one that is
    /// only the station name (many stations send their name between songs).
    public static func parse(_ raw: String, stationName: String? = nil) -> (title: String, artist: String)? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("StreamTitle=") {
            s.removeFirst("StreamTitle=".count)
            if let end = s.range(of: "';") { s = String(s[..<end.lowerBound]) }
            s = s.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
        }
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // iHeartRadio marks what is not a song (liners, ads, voice tracks) with a
        // `song_spot` other than "M": those are not titles.
        if let spot = attribute("song_spot", in: s), spot != "M" { return nil }
        if s.hasPrefix("- ") { s.removeFirst(2) }
        guard !s.isEmpty else { return nil }
        if let stationName, s.caseInsensitiveCompare(stationName.trimmingCharacters(in: .whitespaces)) == .orderedSame {
            return nil
        }
        if let dash = s.range(of: " - ") {
            let artist = s[..<dash.lowerBound].trimmingCharacters(in: .whitespaces)
            let title = iHeartText(s[dash.upperBound...].trimmingCharacters(in: .whitespaces))
            if title.isEmpty { return artist.isEmpty ? nil : (artist, "") }
            return (title, artist)
        }
        return (iHeartText(s), "")
    }

    /// iHeartRadio streams put attributes after the artist:
    /// `Artist - text="Title" song_spot="M" MediaBaseId="…"`. Keep the text value.
    static func iHeartText(_ s: String) -> String {
        attribute("text", in: s) ?? s
    }

    static func attribute(_ name: String, in s: String) -> String? {
        guard let start = s.range(of: name + "=\""),
              let end = s[start.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(s[start.upperBound..<end])
    }
}

// MARK: - Live Pause

/// "即時暫停" (user guide p.30): the radio can be paused and resumed up to 15 minutes
/// behind the live broadcast. Pure bookkeeping; the engine maps it onto AVPlayer.
public struct LivePauseState: Equatable, Sendable {
    /// The firmware's limit: older content is dropped.
    public static let window: TimeInterval = 15 * 60
    public static let skipInterval: TimeInterval = 30

    public private(set) var pausedAt: Date?
    /// How far behind live the playback was when last resumed or skipped.
    public private(set) var offset: TimeInterval = 0

    public init() {}

    public var isPaused: Bool { pausedAt != nil }

    /// Seconds behind the live broadcast at `now`, never more than the window.
    public func behindLive(at now: Date) -> TimeInterval {
        var behind = offset
        if let pausedAt { behind += max(0, now.timeIntervalSince(pausedAt)) }
        return min(Self.window, behind)
    }

    /// Paused for the whole window without resuming: the buffer is cleared (p.30).
    public func isExpired(at now: Date) -> Bool {
        guard let pausedAt else { return false }
        return now.timeIntervalSince(pausedAt) >= Self.window
    }

    public mutating func pause(at now: Date) {
        guard pausedAt == nil else { return }
        pausedAt = now
    }

    /// The bar was dragged: `seconds` behind live.
    public mutating func move(toBehind seconds: TimeInterval, at now: Date) {
        offset = min(Self.window, max(0, seconds))
        if pausedAt != nil { pausedAt = now }
    }

    public mutating func resume(at now: Date) {
        guard pausedAt != nil else { return }
        if isExpired(at: now) {
            clear()
            return
        }
        offset = behindLive(at: now)
        pausedAt = nil
    }

    /// Back 30 s, limited to what the stream still holds (`available` seconds behind live).
    public mutating func skipBack(at now: Date, available: TimeInterval) {
        let target = min(min(Self.window, available), behindLive(at: now) + Self.skipInterval)
        if let pausedAt {
            offset = max(0, target - max(0, now.timeIntervalSince(pausedAt)))
        } else {
            offset = max(offset, target)
        }
    }

    /// Forward 30 s; reaching live clears the pause.
    public mutating func skipForward(at now: Date) {
        let target = max(0, behindLive(at: now) - Self.skipInterval)
        if pausedAt != nil { resume(at: now) }
        offset = target
    }

    /// Changing station, playing other media or recording clears the paused radio (p.30).
    public mutating func clear() {
        pausedAt = nil
        offset = 0
    }
}

// MARK: - Radio state

/// What `TRadioNowPlayingCntlr` and the radio lists show.
public struct RadioState: Equatable, Sendable {
    /// The dial drawing's scale (the region band is narrower in the Americas and Japan).
    public static let minFreq: Double = 87.5
    public static let maxFreq: Double = 108.0
    /// Recent Songs keeps this many; Tagged Songs this many.
    public static let historyLimit = 50
    public static let tagLimit = 100

    public enum DirectoryStatus: Equatable, Sendable {
        case idle
        case loading
        case loaded(Date)
        case failed(String)
    }

    public var region: RadioRegion = .asia {
        didSet {
            guard region != oldValue else { return }
            // Another band has other channels: favourites are placed afresh.
            presetPins.removeAll()
            rebuildDial()
            pinUnpinnedPresets()
            tune(to: frequencyMHz)
        }
    }
    public var livePauseEnabled: Bool = true {
        didSet { if !livePauseEnabled { livePause.clear() } }
    }
    public private(set) var frequencyMHz: Double = 98.7
    /// The radio is the audio source (playing, or live-paused).
    public var isPlaying: Bool = false {
        didSet { if !isPlaying { livePause.clear(); nowPlayingSong = nil } }
    }
    public var livePause = LivePauseState()
    public private(set) var localStations: [RadioStation] = []
    /// Favourites, in the order saved. Stored with the station so a favourite that
    /// drops out of the directory still plays and keeps its place on the dial.
    public private(set) var presets: [RadioStation] = []
    /// The frequency each favourite had when it was saved. Saving a station must not
    /// move it: before this, a station that sat on a probed slot jumped to another
    /// frequency the moment it was saved (docs/NANO6-INVARIANTS.md, R3).
    public private(set) var presetPins: [String: Double] = [:]
    public private(set) var taggedSongs: [RadioSong] = []
    public private(set) var history: [RadioSong] = []
    /// The song the stream says is playing now (RDS).
    public private(set) var nowPlayingSong: RadioSong?
    public var directoryStatus: DirectoryStatus = .idle
    /// Station id → frequency (`RadioDial`).
    public private(set) var dial: [String: Double] = [:]

    public init() {}

    public var isLivePaused: Bool { livePause.isPaused }

    // MARK: Stations and dial

    /// Replace the local stations (directory refresh or cache load).
    public mutating func setLocalStations(_ stations: [RadioStation]) {
        localStations = stations
        rebuildDial()
    }

    private mutating func rebuildDial() {
        var known: [String: Double] = [:]
        for s in presets + localStations {
            if let f = s.fmFrequency, known[s.id] == nil { known[s.id] = f }
        }
        dial = RadioDial.assign(presets.map(\.id) + localStations.map(\.id), region: region,
                                pinned: presetPins, known: known)
        var seen = Set<String>()
        dialStations = (presets + localStations)
            .filter { dial[$0.id] != nil && seen.insert($0.id).inserted }
            .sorted { (dial[$0.id] ?? 0) < (dial[$1.id] ?? 0) }
    }

    /// Favourites without a pinned frequency (saved by an older build, or after a region
    /// change) keep the one they have now.
    private mutating func pinUnpinnedPresets() {
        for p in presets where presetPins[p.id] == nil {
            presetPins[p.id] = dial[p.id]
        }
    }

    /// Every station on the dial, favourites included, lowest frequency first. Kept with
    /// `dial` (both change only in `rebuildDial`): the engine asks for the current
    /// station on every 0.1 s tick, and sorting the list each time showed up in profiles.
    public private(set) var dialStations: [RadioStation] = []

    public func frequency(of station: RadioStation) -> Double? { dial[station.id] }

    public func station(at frequency: Double) -> RadioStation? {
        dialStations.first { abs((dial[$0.id] ?? -1) - frequency) < 0.05 }
    }

    public func station(id: String) -> RadioStation? {
        presets.first { $0.id == id } ?? localStations.first { $0.id == id }
    }

    public var currentStation: RadioStation? { station(at: frequencyMHz) }

    /// Yellow triangles on the dial.
    public var presetFrequencies: [Double] { presets.compactMap { dial[$0.id] } }

    // MARK: Tuning

    /// Tune to the channel nearest `freq`. Changing station clears Live Pause and the RDS song.
    public mutating func tune(to freq: Double) {
        let before = currentStation?.id
        let slot = RadioDial.slot(nearest: freq, region: region)
        frequencyMHz = RadioDial.frequency(slot: slot, region: region)
        if currentStation?.id != before {
            livePause.clear()
            nowPlayingSong = nil
        }
    }

    public mutating func tune(to station: RadioStation) {
        guard let f = dial[station.id] else { return }
        tune(to: f)
    }

    /// One channel step (Digital Crown fine tuning).
    public mutating func step(by steps: Int) {
        tune(to: frequencyMHz + Double(steps) * region.stepMHz)
    }

    /// ⏮ / ⏭ (user guide p.28): with favourites saved, cycle through them; otherwise go
    /// to the next or previous station on the dial. Wraps around the band.
    public mutating func seek(forward: Bool) {
        let targets = presets.isEmpty ? dialStations.compactMap { dial[$0.id] }
                                      : presetFrequencies.sorted()
        guard !targets.isEmpty else { return }
        let next: Double
        if forward {
            next = targets.first { $0 > frequencyMHz + 0.05 } ?? targets[0]
        } else {
            next = targets.last { $0 < frequencyMHz - 0.05 } ?? targets[targets.count - 1]
        }
        tune(to: next)
    }

    /// nano 7 ⏮ / ⏭ (user guide 2015 p.30, "Seek the next tunable FM station"): the next
    /// or previous station on the dial, favourites or not, wrapping round the band.
    /// `skipping` leaves out stations known not to play (`RadioStreamFailover`).
    public mutating func seekStation(forward: Bool, skipping: Set<String> = []) {
        let targets = dialStations.filter { !skipping.contains($0.id) }.compactMap { dial[$0.id] }
        guard !targets.isEmpty else { return }
        let next: Double
        if forward {
            next = targets.first { $0 > frequencyMHz + 0.05 } ?? targets[0]
        } else {
            next = targets.last { $0 < frequencyMHz - 0.05 } ?? targets[targets.count - 1]
        }
        tune(to: next)
    }

    /// Remove one favourite (Favourites › Edit › Delete).
    public mutating func removePreset(id: String) {
        guard let i = presets.firstIndex(where: { $0.id == id }) else { return }
        presets.remove(at: i)
        presetPins[id] = nil
        rebuildDial()
    }

    // MARK: Favourites

    public var isCurrentPreset: Bool {
        guard let id = currentStation?.id else { return false }
        return presets.contains { $0.id == id }
    }

    /// ☆ on the tuner. An empty frequency has no stream to save, so it does nothing.
    @discardableResult
    public mutating func togglePreset() -> Bool {
        guard let station = currentStation else { return false }
        if let idx = presets.firstIndex(where: { $0.id == station.id }) {
            presets.remove(at: idx)
            presetPins[station.id] = nil
        } else {
            presets.append(station)
            presetPins[station.id] = dial[station.id]
        }
        rebuildDial()
        return true
    }

    public mutating func clearPresets() {
        presets.removeAll()
        presetPins.removeAll()
        rebuildDial()
    }

    // MARK: Songs

    /// New stream metadata for the station playing. Returns the song when it is new,
    /// after adding it to Recent Songs.
    @discardableResult
    public mutating func applyStreamMetadata(_ raw: String, at date: Date) -> RadioSong? {
        guard let station = currentStation else { return nil }
        guard let parsed = StreamTitle.parse(raw, stationName: station.name) else {
            nowPlayingSong = nil
            return nil
        }
        let song = RadioSong(title: parsed.title, artist: parsed.artist, station: station.name,
                             stationID: station.id, date: date, source: .streamMetadata)
        if let current = nowPlayingSong, current.sameSong(as: song), current.stationID == song.stationID {
            return nil
        }
        nowPlayingSong = song
        recordHistory(song)
        return song
    }

    /// Recent Songs: newest first, the same song on the same station only once in a row.
    public mutating func recordHistory(_ song: RadioSong) {
        if let first = history.first, first.sameSong(as: song), first.stationID == song.stationID { return }
        history.insert(song, at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
    }

    public func isTagged(_ song: RadioSong) -> Bool {
        taggedSongs.contains { $0.sameSong(as: song) }
    }

    /// Add a tagged song (newest first). Returns false when the song is already tagged.
    @discardableResult
    public mutating func tag(_ song: RadioSong) -> Bool {
        guard !song.title.isEmpty, !isTagged(song) else { return false }
        taggedSongs.insert(song, at: 0)
        if taggedSongs.count > Self.tagLimit { taggedSongs.removeLast(taggedSongs.count - Self.tagLimit) }
        return true
    }

    public mutating func clearTaggedSongs() { taggedSongs.removeAll() }

    /// Removes one tagged song (every entry with its id).
    public mutating func untag(_ song: RadioSong) {
        taggedSongs.removeAll { $0.id == song.id }
    }
    public mutating func clearHistory() { history.removeAll() }

    // MARK: Persistence

    /// What survives a relaunch: the cached directory, favourites, songs and the dial position.
    public struct Archive: Codable, Equatable, Sendable {
        public var version = 1
        public var stations: [RadioStation]
        public var fetchedAt: Date?
        public var countryCode: String?
        public var presets: [RadioStation]
        public var taggedSongs: [RadioSong]
        public var history: [RadioSong]
        public var frequencyMHz: Double
        /// Absent in archives written before favourites were pinned.
        public var presetPins: [String: Double]?

        public init(stations: [RadioStation], fetchedAt: Date?, countryCode: String?, presets: [RadioStation],
                    taggedSongs: [RadioSong], history: [RadioSong], frequencyMHz: Double,
                    presetPins: [String: Double]? = nil) {
            self.stations = stations
            self.fetchedAt = fetchedAt
            self.countryCode = countryCode
            self.presets = presets
            self.taggedSongs = taggedSongs
            self.history = history
            self.frequencyMHz = frequencyMHz
            self.presetPins = presetPins
        }
    }

    public func archive(countryCode: String?) -> Archive {
        var fetched: Date?
        if case let .loaded(d) = directoryStatus { fetched = d }
        return Archive(stations: localStations, fetchedAt: fetched, countryCode: countryCode, presets: presets,
                       taggedSongs: taggedSongs, history: history, frequencyMHz: frequencyMHz,
                       presetPins: presetPins)
    }

    public mutating func restore(_ a: Archive) {
        presets = a.presets
        presetPins = a.presetPins ?? [:]
        taggedSongs = a.taggedSongs
        history = a.history
        localStations = a.stations
        rebuildDial()
        pinUnpinnedPresets()
        if let fetched = a.fetchedAt { directoryStatus = .loaded(fetched) }
        tune(to: a.frequencyMHz)
    }
}

// MARK: - Radio Browser directory

/// The public Radio Browser API (https://api.radio-browser.info). Pure request
/// building and response selection; the app does the networking.
public enum RadioBrowser {
    /// Sent as User-Agent, as the API asks: a descriptive name, nothing personal.
    #if CLIO_STORE
    public static let userAgent = "ClioPod/1.0"
    #else
    public static let userAgent = "NanoOnWatch/1.0"
    #endif
    /// How many stations "Local Stations" keeps (and the dial carries).
    public static let localLimit = 40

    /// Discovered servers first (deduplicated, in the order given), then the fallbacks.
    /// The addresses live in the personal build (Shared/RadioBrowserServers.swift):
    /// strings here would end up in ClioPod's binary, which has no directory.
    public static func serverOrder(discovered: [String], fallback: [String]) -> [String] {
        var seen = Set<String>()
        return (discovered + fallback).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    public static func parseServers(_ data: Data) -> [String] {
        struct Server: Decodable { let name: String }
        return ((try? JSONDecoder().decode([Server].self, from: data)) ?? []).map(\.name)
    }

    /// Stations for one country (ISO 3166-1 alpha-2), or the whole directory for nil,
    /// most voted first. Broken and non-https streams are filtered by the server too.
    /// The country list plus, with a place, searches by the city's and region's names
    /// (`name=` and `state=`), so a city's own stations are found even when they are not
    /// among the country's most voted.
    public static func searchURLs(server: String, countryCode: String?, locality: RadioLocality?) -> [URL] {
        var urls = [searchURL(server: server, countryCode: countryCode)]
        for q in locality?.directoryQueries ?? [] {
            urls.append(searchURL(server: server, countryCode: countryCode, limit: 100, filter: (q.field, q.term)))
        }
        return urls
    }

    /// Several result lists as one, each station once (first seen wins).
    public static func merge(_ lists: [[Entry]]) -> [Entry] {
        var seen = Set<String>()
        return lists.flatMap { $0 }.filter { seen.insert($0.stationuuid).inserted }
    }

    public static func searchURL(server: String, countryCode: String?, limit: Int = 200,
                                 filter: (field: String, term: String)? = nil) -> URL {
        var c = URLComponents()
        c.scheme = "https"
        c.host = server
        c.path = "/json/stations/search"
        var items = [
            URLQueryItem(name: "hidebroken", value: "true"),
            URLQueryItem(name: "is_https", value: "true"),
            URLQueryItem(name: "order", value: "votes"),
            URLQueryItem(name: "reverse", value: "true"),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let cc = countryCode, !cc.isEmpty {
            items.insert(URLQueryItem(name: "countrycode", value: cc.uppercased()), at: 0)
        }
        if let f = filter { items.insert(URLQueryItem(name: f.field, value: f.term), at: 0) }
        c.queryItems = items
        return c.url!
    }

    /// A logo link is used only when it is https (App Transport Security) and
    /// parses as a URL; plain-http and empty links mean no logo.
    public static func logoURL(_ favicon: String) -> URL? {
        let text = favicon.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("https://"), let url = URL(string: text), url.host != nil else { return nil }
        return url
    }

    /// One entry of `/json/stations/search`, with only the fields used.
    public struct Entry: Decodable, Sendable {
        public let stationuuid: String
        public let name: String
        public let url_resolved: String
        public let codec: String
        public let bitrate: Int
        public let hls: Int
        public let lastcheckok: Int
        public let countrycode: String
        public let votes: Int
        public let clickcount: Int
        /// Comma-separated directory tags ("pop,fm 98.7,news").
        public let tags: String
        /// The directory's region field ("Taipei", "California"); often empty.
        public var state: String = ""
        /// The station's logo as the directory links it ("" when none).
        public var favicon: String = ""
        /// Station coordinates when the directory has them.
        public var geoLatitude: Double?
        public var geoLongitude: Double?

        public init(stationuuid: String, name: String, url_resolved: String, codec: String, bitrate: Int,
                    hls: Int, lastcheckok: Int, countrycode: String, votes: Int, clickcount: Int, tags: String = "") {
            self.stationuuid = stationuuid
            self.name = name
            self.url_resolved = url_resolved
            self.codec = codec
            self.bitrate = bitrate
            self.hls = hls
            self.lastcheckok = lastcheckok
            self.countrycode = countrycode
            self.votes = votes
            self.clickcount = clickcount
            self.tags = tags
        }

        enum CodingKeys: String, CodingKey {
            case stationuuid, name, url_resolved, codec, bitrate, hls, lastcheckok, countrycode, votes, clickcount, tags
            case state, geo_lat, geo_long, favicon
        }

        /// Lenient: a missing or mistyped field takes a neutral value instead of failing the list.
        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func int(_ k: CodingKeys) -> Int {
                if let v = try? c.decode(Int.self, forKey: k) { return v }
                if let s = try? c.decode(String.self, forKey: k), let v = Int(s) { return v }
                return 0
            }
            stationuuid = (try? c.decode(String.self, forKey: .stationuuid)) ?? ""
            name = (try? c.decode(String.self, forKey: .name)) ?? ""
            url_resolved = (try? c.decode(String.self, forKey: .url_resolved)) ?? ""
            codec = (try? c.decode(String.self, forKey: .codec)) ?? ""
            countrycode = (try? c.decode(String.self, forKey: .countrycode)) ?? ""
            tags = (try? c.decode(String.self, forKey: .tags)) ?? ""
            state = (try? c.decode(String.self, forKey: .state)) ?? ""
            favicon = (try? c.decode(String.self, forKey: .favicon)) ?? ""
            geoLatitude = try? c.decode(Double.self, forKey: .geo_lat)
            geoLongitude = try? c.decode(Double.self, forKey: .geo_long)
            bitrate = int(.bitrate)
            hls = int(.hls)
            lastcheckok = int(.lastcheckok)
            votes = int(.votes)
            clickcount = int(.clickcount)
        }
    }

    public static func parseStations(_ data: Data) throws -> [Entry] {
        try JSONDecoder().decode([Entry].self, from: data)
    }

    /// Codecs AVPlayer plays on watchOS. Ogg/Opus, FLAC and WMA streams are left out.
    public static func isPlayable(_ e: Entry) -> Bool {
        let codec = e.codec.uppercased()
        if e.hls == 1 { return codec == "AAC" || codec == "AAC+" || codec == "MP3" || codec == "UNKNOWN" || codec.isEmpty }
        return codec == "MP3" || codec == "AAC" || codec == "AAC+"
    }

    /// One station listed once per stream format ("广东文体广播（HLS）", "两广之声音乐台(AAC)")
    /// counts once: the most voted copy is kept.
    static func dedupeKey(_ name: String) -> String {
        let pattern = #"\s*[（(]\s*(hls|aac\+?|mp3|hq|lq|hd|\d+\s*k(bps)?)\s*[)）]\s*$"#
        return name.lowercased().replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
    }

    /// "Local Stations": working https streams in a playable codec, one per name and per
    /// stream, most votes first (then clicks, then name), at most `limit`.
    ///
    /// With `preferFMIn` (the iPhone's nano 7 radio), stations that name the FM
    /// frequency they simulcast on inside that region's band come first, so the dial is
    /// mostly real local FM stations on their real frequencies.
    ///
    /// With `near` (where the user is, resolved on the device), stations of the user's
    /// own city or county come first: the nano's Local Stations are the stations its
    /// tuner receives where it is. Only the country code goes to the directory; the
    /// matching is done here.
    public static func selectStations(_ entries: [Entry], limit: Int = localLimit,
                                      preferFMIn region: RadioRegion? = nil,
                                      near locality: RadioLocality? = nil) -> [RadioStation] {
        let candidates = entries.filter { e in
            e.lastcheckok == 1 && !e.stationuuid.isEmpty
                && !e.name.trimmingCharacters(in: .whitespaces).isEmpty
                && e.url_resolved.lowercased().hasPrefix("https://")
                && isPlayable(e)
        }
        var fm: [String: Double] = [:]
        if let region {
            for e in candidates {
                if let f = RadioFMFrequency.parse(name: e.name, tags: e.tags),
                   RadioDial.channel(for: f, region: region) != nil {
                    fm[e.stationuuid] = f
                }
            }
        }
        var tier: [String: RadioLocality.Tier] = [:]
        if let locality {
            for e in candidates { tier[e.stationuuid] = locality.tier(e) }
        }
        let sorted = candidates.sorted { a, b in
            let ta = tier[a.stationuuid] ?? .elsewhere, tb = tier[b.stationuuid] ?? .elsewhere
            if ta != tb { return ta > tb }
            let fa = fm[a.stationuuid] != nil, fb = fm[b.stationuuid] != nil
            if fa != fb { return fa }
            if a.votes != b.votes { return a.votes > b.votes }
            if a.clickcount != b.clickcount { return a.clickcount > b.clickcount }
            if a.name != b.name { return a.name < b.name }
            return a.stationuuid < b.stationuuid
        }
        var names = Set<String>()
        var urls = Set<String>()
        var out: [RadioStation] = []
        for e in sorted where out.count < limit {
            let name = e.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard names.insert(dedupeKey(name)).inserted, urls.insert(e.url_resolved).inserted else { continue }
            out.append(RadioStation(id: e.stationuuid, name: name, streamURL: e.url_resolved,
                                    codec: e.codec.uppercased(), bitrate: e.bitrate, isHLS: e.hls == 1,
                                    countryCode: e.countrycode.uppercased(), votes: e.votes, clickCount: e.clickcount,
                                    fmFrequency: fm[e.stationuuid],
                                    logoURL: Self.logoURL(e.favicon)))
        }
        return out
    }
}
