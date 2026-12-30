import AVFoundation
import Darwin
import Foundation
import NanoOnWatchCore
import Observation
import os

/// Songs imported from the Files app and from Finder's Files tab: copies in
/// Application Support/ImportedSongs, listed in `index.json` (`ImportedSongLibrary`).
/// Finder drops land in Documents/Music (and directly in Documents); the inbox is
/// scanned when the app returns to the foreground and watched while it is open.
/// They play through `ImportedSongPlayer` and are sync candidates for the watch.
@MainActor
@Observable
final class ImportedSongStore {
    static let shared = ImportedSongStore()
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "imported-songs")

    let folder: URL
    let inboxFolder: URL
    private(set) var library = ImportedSongLibrary()
    private(set) var lastResult: String?
    /// A batch import from the Finder inbox is running (Music menu shows the loading box).
    private(set) var isImporting = false
    private(set) var importProgress: InboxProgress?
    /// One-line nano-style notice (for example an unsupported file left in the inbox).
    private(set) var hint: String?

    @ObservationIgnored private var watcher: InboxDirectoryWatcher?
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    @ObservationIgnored private var hintTask: Task<Void, Never>?
    @ObservationIgnored private var isScanning = false
    @ObservationIgnored private var pendingScan = false
    @ObservationIgnored private var scanToken: UUID?
    @ObservationIgnored private var notifiedRejections: Set<String> = []

    init(folder: URL = URL.applicationSupportDirectory.appending(path: ImportedSongLibrary.folderName, directoryHint: .isDirectory)) {
        self.folder = folder
        let documents = URL.documentsDirectory
        self.inboxFolder = InboxScanner.inboxURL(documents: documents)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? InboxScanner.createInbox(documents: documents)
        let loaded = ImportedSongLibraryFile.load(folder: folder)
        if !loaded.corrupt {
            ImportedSongLibraryFile.cleanupOrphans(library: loaded.library, folder: folder)
        }
        library = loaded.library
    }

    func fileURL(id: String) -> URL? {
        if id == ClioCarol.id { return ClioCarol.file }
        return library.song(id: id).map { folder.appending(path: $0.storedName) }
    }

    /// A song that plays from a file: an imported one, or the one that comes with ClioPod.
    func song(id: String) -> ImportedSong? {
        id == ClioCarol.id ? ClioCarol.song : library.song(id: id)
    }

    // MARK: Foreground scan and directory monitoring

    /// App became active: scan what Finder dropped while we were away, then watch
    /// Documents and Documents/Music while the app stays in front.
    func becameActive() {
        try? InboxScanner.createInbox(documents: URL.documentsDirectory)
        startMonitoring()
        scheduleScan(after: 0)
    }

    func becameInactive() {
        watcher?.stop()
        debounceTask?.cancel()
        debounceTask = nil
    }

    /// AirDrop / "Open in iPod nano": copy the delivered file or folder into
    /// Documents/Music, then run the same inbox scan as a Finder drop.
    func receiveIncoming(url: URL) async {
        guard url.isFileURL else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try InboxScanner.createInbox(documents: URL.documentsDirectory)
            _ = try InboxStaging.stageIncoming(url: url, inbox: inboxFolder)
            await scanInbox()
        } catch {
            Self.log.error("incoming file failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startMonitoring() {
        if watcher == nil { watcher = InboxDirectoryWatcher() }
        watcher?.start(urls: [URL.documentsDirectory, inboxFolder]) { [weak self] in
            self?.scheduleScan(after: 0.4)
        }
    }

    private func scheduleScan(after delay: Double) {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            }
            guard !Task.isCancelled else { return }
            await self?.scanInbox()
        }
    }

    /// Scans the inbox through the Core importer. Safe to call again while a scan is
    /// running: one more scan is queued after it.
    func scanInbox() async {
        if isScanning {
            pendingScan = true
            return
        }
        isScanning = true
        let token = UUID()
        scanToken = token
        defer {
            isScanning = false
            if pendingScan {
                pendingScan = false
                scheduleScan(after: 0.1)
            }
        }
        // Books dropped in Finder go to their own shelf.
        for place in [URL.documentsDirectory, inboxFolder] {
            let files = (try? FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension.lowercased() == "m4b" {
                if await AudiobookShelf.add([file]) != nil { try? FileManager.default.removeItem(at: file) }
            }
        }
        let importer = InboxImporter(documents: URL.documentsDirectory, libraryFolder: folder) { url in
            await Self.readAudioMetadata(url)
        }
        let progress: @Sendable (InboxProgress) -> Void = { [weak self] p in
            guard p.total > 0 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.scanToken == token, self.isScanning else { return }
                self.isImporting = true
                self.importProgress = p
            }
        }
        do {
            let report = try await importer.run(progress: progress)
            let currentSignatures = Set(report.rejections.map(Self.rejectionSignature))
            let newRejections = report.rejections.filter { !notifiedRejections.contains(Self.rejectionSignature($0)) }
            notifiedRejections = currentSignatures
            scanToken = nil
            library = report.library
            isImporting = false
            importProgress = nil
            if report.importedCount > 0 || report.duplicateCount > 0 || report.playlistCount > 0 || !newRejections.isEmpty {
                lastResult = Self.summary(report, newRejectionCount: newRejections.count)
            }
            if !newRejections.isEmpty {
                showHint(Self.hintText(for: newRejections))
            }
        } catch is CancellationError {
            scanToken = nil
            isImporting = false
            importProgress = nil
        } catch {
            scanToken = nil
            isImporting = false
            importProgress = nil
            Self.log.error("inbox scan failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func showHint(_ text: String) {
        hint = text
        hintTask?.cancel()
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.hint = nil
        }
    }

    private static func rejectionSignature(_ r: InboxRejection) -> String {
        "\(r.fileName)|\(r.reason)"
    }

    static func hintText(for rejections: [InboxRejection]) -> String {
        AppText.importRejectionText(rejections)
    }

    static func summary(_ report: InboxImportReport, newRejectionCount: Int) -> String {
        AppText.importSummaryText(report, newRejectionCount)
    }

    // MARK: Files app picker import

    /// Copies each picked file into the library using the same Core import path
    /// as the inbox (tags, genre, composer, content-hash dedupe).
    func importFiles(_ urls: [URL]) async {
        let scoped = urls.map { $0.startAccessingSecurityScopedResource() }
        defer {
            for (i, url) in urls.enumerated() where scoped[i] {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            let importer = ImportedSongFileImporter(libraryFolder: folder) { url in
                await Self.readAudioMetadata(url)
            }
            let report = try await importer.importFiles(urls)
            library = report.library
            var parts = ["已匯入 \(report.addedCount) 首"]
            if report.duplicateCount > 0 { parts.append("\(report.duplicateCount) 首已在資料庫") }
            if report.refusedCount > 0 { parts.append("\(report.refusedCount) 個檔案無法匯入（不是可播放的音訊）") }
            lastResult = parts.joined(separator: "，") + "。"
        } catch {
            Self.log.error("import failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: AVFoundation tags (shared by both import paths)

    /// The existing tag reading: common title/artist/album, format-specific genre,
    /// composer and year, compilation flag. Nil means AVFoundation cannot play it.
    nonisolated static func readAudioMetadata(_ url: URL) async -> InboxAudioMetadata? {
        let asset = AVURLAsset(url: url)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        guard playable else { return nil }
        let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
        guard duration.isFinite, duration > 0 else { return nil }
        let meta = (try? await asset.load(.commonMetadata)) ?? []
        let all = (try? await asset.load(.metadata)) ?? []
        func tag(_ id: AVMetadataIdentifier) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: meta, filteredByIdentifier: id).first else { return nil }
            return try? await item.load(.stringValue)
        }
        /// The first non-empty value of these format-specific tags (MP4, ID3, QuickTime).
        func firstTag(_ ids: [AVMetadataIdentifier]) async -> String? {
            for id in ids {
                for item in AVMetadataItem.metadataItems(from: all, filteredByIdentifier: id) {
                    if let v = try? await item.load(.stringValue)?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return v }
                }
            }
            return nil
        }
        let compilationItem = AVMetadataItem.metadataItems(from: all, filteredByIdentifier: .iTunesMetadataDiscCompilation).first
        let compilation = (try? await compilationItem?.load(.numberValue))?.boolValue
        let more = await readMoreTags(all)
        return InboxAudioMetadata(
            metadataTitle: await tag(.commonIdentifierTitle),
            artist: await tag(.commonIdentifierArtist) ?? "",
            album: await tag(.commonIdentifierAlbumName) ?? "",
            duration: duration,
            genre: await firstTag([.iTunesMetadataUserGenre, .id3MetadataContentType, .quickTimeMetadataGenre]),
            composer: await firstTag([.iTunesMetadataComposer, .id3MetadataComposer, .quickTimeMetadataComposer]),
            year: ImportedSong.year(fromTag: await firstTag([.iTunesMetadataReleaseDate, .id3MetadataYear,
                                                             .id3MetadataRecordingTime, .quickTimeMetadataYear])),
            isCompilation: compilation == true ? true : nil,
            albumArtist: more.albumArtist, trackNumber: more.track, discNumber: more.disc,
            rating: more.rating, lyrics: more.lyrics)
    }

    /// Album artist, track and disc numbers, star rating and lyrics (`TrackTags`).
    /// MP4 files have no user rating tag: `rtng` is the explicit-content flag.
    nonisolated private static func readMoreTags(_ all: [AVMetadataItem])
        async -> (albumArtist: String?, track: Int?, disc: Int?, rating: Int?, lyrics: String?) {
        func items(_ id: AVMetadataIdentifier) -> [AVMetadataItem] {
            AVMetadataItem.metadataItems(from: all, filteredByIdentifier: id)
        }
        func text(_ ids: [AVMetadataIdentifier]) async -> String? {
            for id in ids {
                for item in items(id) {
                    if let v = try? await item.load(.stringValue)?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return v }
                }
            }
            return nil
        }
        /// MP4 `trkn`/`disk` come as 8 bytes; ID3 TRCK/TPOS as "3/12".
        func number(mp4 id: AVMetadataIdentifier, id3: AVMetadataIdentifier) async -> Int? {
            for item in items(id) {
                if let d = try? await item.load(.dataValue), let n = TrackTags.numberPair(mp4Data: d).number { return n }
                if let n = try? await item.load(.numberValue)?.intValue, n > 0 { return n }
            }
            return TrackTags.numberPair(await text([id3])).number
        }
        var lyrics = TrackTags.normalizedLyrics(await text([.iTunesMetadataLyrics]))
        if lyrics == nil {
            for item in items(.id3MetadataUnsynchronizedLyric) {
                if let s = TrackTags.normalizedLyrics(try? await item.load(.stringValue)) { lyrics = s; break }
                if let d = try? await item.load(.dataValue), let s = TrackTags.usltText(frame: d) { lyrics = s; break }
            }
        }
        var rating: Int?
        for item in items(.id3MetadataPopularimeter) {
            if let d = try? await item.load(.dataValue), let b = TrackTags.popmRating(frame: d) {
                rating = TrackTags.stars(popmByte: b)
                break
            }
            if let n = try? await item.load(.numberValue)?.intValue {
                rating = TrackTags.stars(popmByte: n)
                break
            }
        }
        return (await text([.iTunesMetadataAlbumArtist, .id3MetadataBand]),
                await number(mp4: .iTunesMetadataTrackNumber, id3: .id3MetadataTrackNumber),
                await number(mp4: .iTunesMetadataDiscNumber, id3: .id3MetadataPartOfASet),
                rating, lyrics)
    }

    func delete(id: String) {
        guard let s = library.remove(id: id) else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: s.storedName))
        save()
    }

    private func save() {
        do {
            try ImportedSongLibraryFile.save(library, folder: folder)
        } catch {
            Self.log.error("save failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Watches Documents and Documents/Music for Finder drops while the app is in front.
@MainActor
final class InboxDirectoryWatcher {
    private var sources: [DispatchSourceFileSystemObject] = []
    private var onChange: (@MainActor () -> Void)?

    func start(urls: [URL], onChange: @escaping @MainActor () -> Void) {
        stop()
        self.onChange = onChange
        for url in urls {
            let fd = open(url.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete, .extend], queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor in self?.onChange?() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
    }

    func stop() {
        for s in sources { s.cancel() }
        sources.removeAll()
        onChange = nil
    }
}

/// Plays imported files with AVPlayer, one queue at a time.
@MainActor
@Observable
final class ImportedSongPlayer {
    private let store: ImportedSongStore
    private var player: AVPlayer?
    private var queue: [MusicEntry] = []
    /// Play order, repeat and shuffle (Core `PlayerPlayQueue`).
    private(set) var order = PlayerPlayQueue(items: [], startAt: 0)
    private var index: Int { order.currentItemIndex ?? 0 }
    private(set) var nowPlaying: NowPlayingInfo?
    /// The queue played to its end (so an interruption has nothing to resume).
    private(set) var isFinished = false
    /// The current file's embedded cover, for the lock screen.
    private(set) var artwork: ClioImage?
    /// App playback volume 0...1 (watch remote). AVPlayer.volume.
    private(set) var volume: Double = 1.0
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?

    init(store: ImportedSongStore) {
        self.store = store
    }

    /// The song loaded now (Genius seed, track list).
    var currentEntry: MusicEntry? { queue.indices.contains(index) ? queue[index] : nil }

    /// The songs ⏭ would play next, in order.
    func upNext(limit: Int) -> [MusicEntry] {
        order.upcoming(limit).compactMap { queue.indices.contains($0) ? queue[$0] : nil }
    }

    /// Up next edited by hand (ClioPod F9b): only the play order changes, so
    /// the song playing goes on without a break.
    func moveUpNext(from: IndexSet, to: Int) { order.moveUpcoming(from: from, to: to) }
    func removeUpNext(at offsets: IndexSet) { order.removeUpcoming(at: offsets) }
    func playUpNext(at offset: Int) { if order.jump(toUpcoming: offset) { start() } }
    func enqueue(_ songs: [MusicEntry], next: Bool) {
        queue += songs
        order.enqueue(songs.map(\.id), next: next)
    }

    func play(_ songs: [MusicEntry], startAt i: Int, from position: TimeInterval = 0, playing: Bool = true) {
        queue = songs
        var next = PlayerPlayQueue(items: songs.map(\.id), startAt: i)
        next.repeatMode = order.repeatMode
        if order.shuffled { next.setShuffle(true) }
        order = next
        start(at: position, playing: playing)
    }

    private func start(at position: TimeInterval = 0, playing: Bool = true) {
        guard queue.indices.contains(index), let url = store.fileURL(id: queue[index].id) else {
            stop()
            return
        }
        isFinished = false
        if playing { PlayerAudioSession.activateForPlayback() }
        let item = AVPlayerItem(url: url)
        loadArtwork(item.asset)
        if player == nil {
            player = AVPlayer()
            timeObserver = player?.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        player?.volume = Float(volume)
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.songEnded() }
        }
        player?.replaceCurrentItem(with: item)
        if position > 0 { player?.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
        if playing { player?.play() }
        refresh()
    }

    private func loadArtwork(_ asset: AVAsset) {
        artworkTask?.cancel()
        artwork = nil
        artworkTask = Task { [weak self] in
            let meta = (try? await asset.load(.commonMetadata)) ?? []
            let item = AVMetadataItem.metadataItems(from: meta, filteredByIdentifier: .commonIdentifierArtwork).first
            let data = try? await item?.load(.dataValue)
            guard !Task.isCancelled else { return }
            self?.artwork = data.flatMap(ClioImage.init(data:))
        }
    }

    /// After a media services reset every AVPlayer is dead: build a new one at the
    /// same song and position, paused (Apple QA1749).
    func rebuildAfterMediaReset() {
        guard let old = player, queue.indices.contains(index) else { return }
        let position = CMTimeGetSeconds(old.currentTime())
        if let timeObserver { old.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player = nil
        start(at: position.isFinite ? position : 0, playing: false)
    }

    private func refresh() {
        guard queue.indices.contains(index), let player else { nowPlaying = nil; return }
        let e = queue[index]
        let elapsed = CMTimeGetSeconds(player.currentTime())
        let d = player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? 0
        nowPlaying = NowPlayingInfo(title: e.title, artist: e.artist, album: e.album,
                                    duration: d.isFinite ? d : Double(e.durationMs ?? 0) / 1000,
                                    elapsed: elapsed.isFinite ? elapsed : 0, isPlaying: player.rate > 0)
    }

    func togglePlayPause() {
        guard let player else { return }
        if player.rate > 0 { pause() } else { resume() }
    }

    func resume() {
        guard let player, player.currentItem != nil else { return }
        PlayerAudioSession.activateForPlayback()
        if isFinished { isFinished = false }
        player.play()
        refresh()
    }

    func pause() {
        player?.pause()
        refresh()
    }

    func skipForward() {
        if order.skipForward() { start() } else { finish() }
    }

    /// The song played to its end: Repeat One plays it again, Repeat All wraps.
    private func songEnded() {
        if order.advanceAfterEnd() { start() } else { finish() }
    }

    private func finish() {
        player?.pause()
        player?.seek(to: .zero)
        isFinished = true
        refresh()
    }

    func setModes(repeat mode: PlayerRepeatMode, shuffle: Bool) {
        order.repeatMode = mode
        order.setShuffle(shuffle)
    }

    /// Shake to Shuffle: shuffle on and a random other song.
    func shakeToRandom() {
        guard queue.count > 1 else { return }
        var g = SystemRandomNumberGenerator()
        order.shakeToRandom(using: &g)
        start()
    }

    /// Back to the start of the song, or the previous song within the first 3 seconds.
    /// The song before. That ⏮ first restarts a song that has played is decided
    /// before this is called (`PlayerPlayback.handle`); Previous Song never does.
    func skipBackward() {
        if order.skipBackward() {
            start()
        } else {
            player?.seek(to: .zero)
            refresh()
        }
    }

    func seek(to seconds: TimeInterval) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        refresh()
    }

    func setVolume(_ value: Double) {
        volume = WatchRemoteMapping.clampVolume(value)
        player?.volume = Float(volume)
    }

    func stop() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        queue = []
        order = PlayerPlayQueue(items: [], startAt: 0)
        nowPlaying = nil
        artwork = nil
    }
}
