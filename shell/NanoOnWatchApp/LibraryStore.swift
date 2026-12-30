import AVFoundation
import Foundation
import NanoOnWatchCore
import struct NanoOnWatchCore.MusicTrack
import os
import SwiftData

// The watch's copy of Library.itdb, persisted with SwiftData. The pure rules
// (merge, sort, group, queue) live in NanoOnWatchCore; this file only stores rows
// and files. The iPhone sync batch calls `importTrack`, `removeTrack`,
// `upsertPlaylist`, `removePlaylist`, the stats report pair and the voice-memo
// transfer trio below.

@Model
final class LibraryItemEntity {
    @Attribute(.unique) var id: String
    var title: String
    var artist: String
    var albumArtist: String
    var album: String
    var genre: String
    var composer: String
    var duration: Double
    var mediaKindRaw: String
    var trackNumber: Int
    var discNumber: Int
    var playCount: Int
    var playsSinceSync: Int
    var rating: Int
    var ratingEditedOnWatch: Bool
    var lastPlayed: Date?
    var releaseDate: Date?
    var bookmark: Double
    var lyrics: String
    /// Lyrics too long for the iPhone to send (`TrackTags.syncLyrics`). New
    /// attribute with a default, so SwiftData migrates existing stores by itself.
    var lyricsUnavailable: Bool = false
    var sortTitle: String?
    var sortArtist: String?
    var sortAlbum: String?
    var fileName: String?
    var artworkFile: String?
    var dateAdded: Date
    var isCompilation: Bool = false

    init(_ t: MusicTrack) {
        id = t.id
        title = t.title
        artist = t.artist
        albumArtist = t.albumArtist
        album = t.album
        genre = t.genre
        composer = t.composer
        duration = t.duration
        mediaKindRaw = t.mediaKind.rawValue
        trackNumber = t.trackNumber
        discNumber = t.discNumber
        playCount = t.playCount
        playsSinceSync = t.playsSinceSync
        rating = t.rating
        ratingEditedOnWatch = t.ratingEditedOnWatch
        lastPlayed = t.lastPlayed
        releaseDate = t.releaseDate
        bookmark = t.bookmark
        lyrics = t.lyrics
        lyricsUnavailable = t.lyricsUnavailable
        sortTitle = t.sortTitle
        sortArtist = t.sortArtist
        sortAlbum = t.sortAlbum
        fileName = t.fileName
        artworkFile = t.artworkFile
        isCompilation = t.isCompilation
        dateAdded = Date()
    }

    func update(from t: MusicTrack) {
        title = t.title
        artist = t.artist
        albumArtist = t.albumArtist
        album = t.album
        genre = t.genre
        composer = t.composer
        duration = t.duration
        mediaKindRaw = t.mediaKind.rawValue
        trackNumber = t.trackNumber
        discNumber = t.discNumber
        playCount = t.playCount
        playsSinceSync = t.playsSinceSync
        rating = t.rating
        ratingEditedOnWatch = t.ratingEditedOnWatch
        lastPlayed = t.lastPlayed
        releaseDate = t.releaseDate
        bookmark = t.bookmark
        lyrics = t.lyrics
        lyricsUnavailable = t.lyricsUnavailable
        sortTitle = t.sortTitle
        sortArtist = t.sortArtist
        sortAlbum = t.sortAlbum
        fileName = t.fileName
        artworkFile = t.artworkFile
        isCompilation = t.isCompilation
    }

    var track: MusicTrack {
        MusicTrack(
            id: id, title: title, artist: artist, album: album, genre: genre, composer: composer,
            duration: duration, lyrics: lyrics, lyricsUnavailable: lyricsUnavailable, rating: rating,
            albumArtist: albumArtist,
            mediaKind: MediaKind(rawValue: mediaKindRaw) ?? .song,
            trackNumber: trackNumber, discNumber: discNumber, playCount: playCount,
            playsSinceSync: playsSinceSync, ratingEditedOnWatch: ratingEditedOnWatch,
            lastPlayed: lastPlayed, releaseDate: releaseDate, bookmark: bookmark,
            sortTitle: sortTitle, sortArtist: sortArtist, sortAlbum: sortAlbum,
            artworkFile: artworkFile, fileName: fileName, source: .local, isCompilation: isCompilation
        )
    }
}

@Model
final class PlaylistEntity {
    @Attribute(.unique) var id: String
    var name: String
    var trackIDs: [String]

    init(id: String, name: String, trackIDs: [String]) {
        self.id = id
        self.name = name
        self.trackIDs = trackIDs
    }
}

@Model
final class VoiceMemoEntity {
    @Attribute(.unique) var id: String
    var date: Date
    var duration: Double
    var tagRaw: String
    var fileName: String?
    var transferRaw: String

    init(_ m: VoiceMemoRecord) {
        id = m.id
        date = m.date
        duration = m.duration
        tagRaw = m.tag.rawValue
        fileName = m.fileName
        transferRaw = m.transfer.rawValue
    }

    var record: VoiceMemoRecord {
        VoiceMemoRecord(
            id: id, date: date, duration: duration, tag: VoiceMemoTag(rawValue: tagRaw) ?? .memo,
            fileName: fileName, transfer: MemoTransferState(rawValue: transferRaw) ?? .pending
        )
    }
}

@MainActor
final class LibraryStore {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "library")

    private let store: PlayerOSStore
    private let container: ModelContainer
    private var context: ModelContext { container.mainContext }

    /// Application Support/NanoLibrary/{Music,Artwork,Recordings,Photos}.
    let musicFolder: URL
    let artworkFolder: URL
    let recordingsFolder: URL
    let photosFolder: URL
    /// A memo was saved or deleted: the sync sends it / reports the change.
    var onMemosChanged: (() -> Void)?
    /// A song was given stars on the watch; the iPhone keeps them for every face.
    var onRated: ((MusicTrack, Int) -> Void)?

    init(store: PlayerOSStore, inMemory: Bool = false) throws {
        self.store = store
        let config = ModelConfiguration(AppIdentity.watchLibrary, isStoredInMemoryOnly: inMemory)
        container = try ModelContainer(
            for: LibraryItemEntity.self, PlaylistEntity.self, VoiceMemoEntity.self,
            configurations: config
        )
        let base = URL.applicationSupportDirectory.appending(path: AppIdentity.watchLibrary, directoryHint: .isDirectory)
        musicFolder = base.appending(path: "Music", directoryHint: .isDirectory)
        artworkFolder = base.appending(path: "Artwork", directoryHint: .isDirectory)
        recordingsFolder = base.appending(path: "Recordings", directoryHint: .isDirectory)
        photosFolder = base.appending(path: "Photos", directoryHint: .isDirectory)
        for folder in [musicFolder, artworkFolder, recordingsFolder, photosFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        store.onLibraryEvent = { [weak self] event in self?.apply(event) }
        store.onVoiceMemoEvent = { [weak self] event in self?.apply(event) }
    }

    /// Read everything into the store.
    func load() {
        let items = (try? context.fetch(FetchDescriptor<LibraryItemEntity>())) ?? []
        let playlists = (try? context.fetch(FetchDescriptor<PlaylistEntity>())) ?? []
        store.localLibrary = MusicLibrary(
            tracks: items.map(\.track),
            playlists: playlists.map { LibraryPlaylist(id: $0.id, name: $0.name, trackIDs: $0.trackIDs) }
        )
        let memos = (try? context.fetch(FetchDescriptor<VoiceMemoEntity>(sortBy: [SortDescriptor(\.date, order: .reverse)]))) ?? []
        store.voiceMemo.memos = memos.map(\.record)
        recoverRecordings()
        if let data = try? Data(contentsOf: notesURL), let notes = try? JSONDecoder().decode([MemoNote].self, from: data) {
            store.voiceMemo.notes = notes
        }
        store.photoLibrary = loadPhotoIndex()
        Self.log.info("loaded \(items.count, privacy: .public) tracks, \(playlists.count, privacy: .public) playlists, \(memos.count, privacy: .public) memos")
    }

    func audioURL(for track: MusicTrack) -> URL? {
        #if os(iOS)
        if ImportedSongLibrary.isImportedID(track.id) { return ImportedSongStore.shared.fileURL(id: track.id) }
        #endif
        guard let name = track.fileName else { return nil }
        return musicFolder.appending(path: name)
    }

    func artworkURL(for track: MusicTrack) -> URL? {
        guard let name = track.artworkFile else { return nil }
        return artworkFolder.appending(path: name)
    }

    func recordingURL(fileName: String) -> URL {
        recordingsFolder.appending(path: fileName)
    }

    // MARK: - Sync API (called by the iPhone sync batch)

    /// Add or update one track from a file that has arrived in the app container.
    /// Idempotent on `metadata.id`: the same file and metadata twice leave one row.
    /// The file is moved into the library folder (copied if `move` is false).
    func importTrack(fileAt source: URL, metadata: TrackMetadata, artwork: Data? = nil, move: Bool = true) throws {
        let fm = FileManager.default
        let fileName = LibraryFiles.audioFileName(id: metadata.id, sourceExtension: source.pathExtension)
        let destination = musicFolder.appending(path: fileName)
        if source.standardizedFileURL != destination.standardizedFileURL {
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            if move {
                try fm.moveItem(at: source, to: destination)
            } else {
                try fm.copyItem(at: source, to: destination)
            }
        }
        var artworkName: String?
        let artName = LibraryFiles.artworkFileName(id: metadata.id)
        if let artwork {
            try artwork.write(to: artworkFolder.appending(path: artName), options: .atomic)
            artworkName = artName
        } else if fm.fileExists(atPath: artworkFolder.appending(path: artName).path) {
            // The artwork's own transfer arrived before the audio.
            artworkName = artName
        }
        var library = store.localLibrary
        library.upsert(metadata, fileName: fileName, artworkFile: artworkName)
        if let track = library.track(id: metadata.id) { save(track) }
        try context.save()
        store.localLibrary = library
        Self.log.info("imported \(metadata.id, privacy: .public) → \(fileName, privacy: .public)")
    }

    /// Remove a track and its files; it also leaves every playlist.
    func removeTrack(id: String) throws {
        var library = store.localLibrary
        let files = library.remove(trackID: id)
        for name in files {
            let url = name.hasSuffix("-art.jpg") ? artworkFolder.appending(path: name) : musicFolder.appending(path: name)
            try? FileManager.default.removeItem(at: url)
        }
        if let row = entity(id: id) { context.delete(row) }
        for p in library.playlists { savePlaylist(p) }
        try context.save()
        store.localLibrary = library
    }

    func upsertPlaylist(_ playlist: PlaylistMetadata) throws {
        var library = store.localLibrary
        library.upsert(playlist)
        if let p = library.playlists.first(where: { $0.id == playlist.id }) { savePlaylist(p) }
        try context.save()
        store.localLibrary = library
    }

    func removePlaylist(id: String) throws {
        var library = store.localLibrary
        library.remove(playlistID: id)
        if let row = playlistEntity(id: id) { context.delete(row) }
        try context.save()
        store.localLibrary = library
    }

    /// Plays and ratings to send back to the iPhone.
    func pendingStatsReports() -> [TrackStatsReport] {
        store.localLibrary.pendingStatsReports()
    }

    func markStatsReported(_ reports: [TrackStatsReport]) {
        var library = store.localLibrary
        library.markStatsReported(reports)
        for r in reports { if let t = library.track(id: r.id) { save(t) } }
        try? context.save()
        store.localLibrary = library
    }

    /// Recordings that were never closed (the battery, a crash): kept up to that moment.
    private func recoverRecordings() {
        let known = Set(store.voiceMemo.memos.compactMap(\.fileName))
        let files = (try? FileManager.default.contentsOfDirectory(at: recordingsFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for file in files where file.pathExtension == VoiceMemoNaming.recordingExtension && !known.contains(file.lastPathComponent) {
            guard let sound = try? AVAudioFile(forReading: file), sound.length > 0 else { continue }
            let memo = VoiceMemoRecord(id: UUID().uuidString,
                                       date: (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date(),
                                       duration: Double(sound.length) / sound.processingFormat.sampleRate, tag: .memo,
                                       fileName: file.lastPathComponent)
            context.insert(VoiceMemoEntity(memo))
            store.voiceMemo.memos.append(memo)
        }
        store.voiceMemo.memos.sort { $0.date > $1.date }
        try? context.save()
    }

    private var notesURL: URL { recordingsFolder.appending(path: ".notes.json") }

    func keepMemoNotes(_ notes: [MemoNote]) {
        store.voiceMemo.notes = notes
        try? JSONEncoder().encode(notes).write(to: notesURL, options: .atomic)
    }

    /// Memos waiting to go to the iPhone, with their files.
    func memosAwaitingTransfer() -> [(memo: VoiceMemoRecord, file: URL)] {
        store.voiceMemo.pendingTransfers.compactMap { m in
            guard let name = m.fileName else { return nil }
            return (m, recordingURL(fileName: name))
        }
    }

    func markMemoSending(id: String) {
        store.voiceMemo.markSending(id: id)
        persistMemo(id: id)
    }

    func memoTransferFailed(id: String) {
        store.voiceMemo.transferFailed(id: id)
        persistMemo(id: id)
    }

    // MARK: - Events from the store

    private func apply(_ event: LibraryEvent) {
        let id: String
        switch event {
        case let .played(i, _), let .rated(i, _), let .bookmarked(i, _): id = i
        case let .playlistSaved(p):
            savePlaylist(p)
            try? context.save()
            return
        case let .playlistDeleted(i):
            if let row = playlistEntity(id: i) { context.delete(row) }
            try? context.save()
            return
        }
        if let t = store.localLibrary.track(id: id) {
            save(t)
            try? context.save()
            if case let .rated(_, stars) = event { onRated?(t, stars) }
        }
    }

    private func apply(_ event: VoiceMemoEvent) {
        switch event {
        case let .saved(m), let .updated(m):
            if let row = memoEntity(id: m.id) {
                row.tagRaw = m.tag.rawValue
                row.transferRaw = m.transfer.rawValue
                row.duration = m.duration
            } else {
                context.insert(VoiceMemoEntity(m))
            }
            try? context.save()
        case let .deleted(m):
            deleteMemoRow(m)
        }
        onMemosChanged?()
    }

    // MARK: - Rows

    private func save(_ t: MusicTrack) {
        if let row = entity(id: t.id) {
            row.update(from: t)
        } else {
            context.insert(LibraryItemEntity(t))
        }
    }

    private func savePlaylist(_ p: LibraryPlaylist) {
        if let row = playlistEntity(id: p.id) {
            row.name = p.name
            row.trackIDs = p.trackIDs
        } else {
            context.insert(PlaylistEntity(id: p.id, name: p.name, trackIDs: p.trackIDs))
        }
    }

    private func persistMemo(id: String) {
        guard let m = store.voiceMemo.memos.first(where: { $0.id == id }), let row = memoEntity(id: id) else { return }
        row.transferRaw = m.transfer.rawValue
        try? context.save()
    }

    private func deleteMemoRow(_ m: VoiceMemoRecord) {
        if let name = m.fileName {
            try? FileManager.default.removeItem(at: recordingURL(fileName: name))
        }
        if let row = memoEntity(id: m.id) { context.delete(row) }
        try? context.save()
    }

    private func entity(id: String) -> LibraryItemEntity? {
        var d = FetchDescriptor<LibraryItemEntity>(predicate: #Predicate { $0.id == id })
        d.fetchLimit = 1
        return try? context.fetch(d).first
    }

    private func playlistEntity(id: String) -> PlaylistEntity? {
        var d = FetchDescriptor<PlaylistEntity>(predicate: #Predicate { $0.id == id })
        d.fetchLimit = 1
        return try? context.fetch(d).first
    }

    private func memoEntity(id: String) -> VoiceMemoEntity? {
        var d = FetchDescriptor<VoiceMemoEntity>(predicate: #Predicate { $0.id == id })
        d.fetchLimit = 1
        return try? context.fetch(d).first
    }
}

// MARK: - iPhone sync (milestone 4)

extension LibraryStore: WatchSyncHost {
    func inventory() -> WatchInventory {
        let music = Self.folderBytes(musicFolder) + Self.folderBytes(artworkFolder)
        let photos = Self.folderBytes(photosFolder)
        let memos = Self.folderBytes(recordingsFolder)
        let volume = Self.volume()
        let capacity = WatchCapacity(
            totalBytes: volume.total,
            freeBytes: volume.free,
            musicBytes: music, photoBytes: photos, memoBytes: memos
        )
        let folder = musicFolder
        return WatchInventory.describing(
            library: store.localLibrary, photos: store.photoLibrary,
            memosAwaiting: store.voiceMemo.pendingTransfers.count, capacity: capacity,
            fileBytes: { Self.fileBytes(folder.appending(path: $0)) }
        )
    }

    func importTrack(fileAt url: URL, metadata: TrackMetadata) throws {
        try importTrack(fileAt: url, metadata: metadata, artwork: nil, move: true)
    }

    func importArtwork(fileAt url: URL, trackID: String) throws {
        let name = LibraryFiles.artworkFileName(id: trackID)
        let dest = artworkFolder.appending(path: name)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: url, to: dest)
        var library = store.localLibrary
        guard let i = library.tracks.firstIndex(where: { $0.id == trackID }) else { return } // audio not here yet
        library.tracks[i].artworkFile = name
        save(library.tracks[i])
        try context.save()
        store.localLibrary = library
    }

    func updateTracks(_ metadata: [TrackMetadata]) throws {
        var library = store.localLibrary
        for m in metadata where library.track(id: m.id) != nil {
            library.upsert(m, fileName: nil, artworkFile: nil)
            if let t = library.track(id: m.id) { save(t) }
        }
        try context.save()
        store.localLibrary = library
    }

    func removeTracks(_ ids: [String]) throws {
        #if DEBUG
        // Tests run with a paired iPhone, which removes the songs it did not send.
        if UserDefaults.standard.bool(forKey: "nano6DebugSeedLibrary") { return }
        #endif
        for id in ids { try removeTrack(id: id) }
    }

    func upsertPlaylists(_ playlists: [PlaylistMetadata]) throws {
        for p in playlists { try upsertPlaylist(p) }
    }

    func removePlaylists(_ ids: [String]) throws {
        for id in ids { try removePlaylist(id: id) }
    }

    func importPhoto(fileAt url: URL, metadata: PhotoMetadata) throws {
        let name = PhotoLibrary.fileName(id: metadata.id)
        let dest = photosFolder.appending(path: name)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: url, to: dest)
        var photos = store.photoLibrary
        photos.upsert(metadata, fileName: name)
        try savePhotoIndex(photos)
        store.photoLibrary = photos
    }

    func removePhotos(_ ids: [String]) throws {
        var photos = store.photoLibrary
        for id in ids {
            if let name = photos.remove(photoID: id) {
                try? FileManager.default.removeItem(at: photosFolder.appending(path: name))
            }
        }
        try savePhotoIndex(photos)
        store.photoLibrary = photos
    }

    func upsertPhotoAlbums(_ albums: [PhotoAlbumMetadata]) throws {
        var photos = store.photoLibrary
        for a in albums { photos.upsert(a) }
        try savePhotoIndex(photos)
        store.photoLibrary = photos
    }

    func removePhotoAlbums(_ ids: [String]) throws {
        var photos = store.photoLibrary
        for id in ids { photos.remove(albumID: id) }
        try savePhotoIndex(photos)
        store.photoLibrary = photos
    }

    func sendingMemoIDs() -> [String] {
        store.voiceMemo.memos.filter { $0.transfer == .sending }.map(\.id)
    }

    /// The iPhone confirmed it saved the memo: only now is it deleted from the watch.
    @discardableResult
    func confirmMemoTransferred(id: String) -> Bool {
        guard let removed = store.voiceMemo.confirmTransferred(id: id) else {
            Self.log.error("ignored a transfer confirmation for \(id, privacy: .public): not being sent")
            return false
        }
        deleteMemoRow(removed)
        Self.log.info("memo \(id, privacy: .public) confirmed by the iPhone and deleted")
        return true
    }

    // MARK: Photo index (a small JSON file beside the photos; SwiftData holds music)

    private var photoIndexURL: URL { photosFolder.appending(path: "index.json") }

    func loadPhotoIndex() -> PhotoLibrary {
        guard let data = try? Data(contentsOf: photoIndexURL),
              let lib = try? JSONDecoder().decode(PhotoLibrary.self, from: data) else { return .empty }
        return lib
    }

    private func savePhotoIndex(_ lib: PhotoLibrary) throws {
        try JSONEncoder().encode(lib).write(to: photoIndexURL, options: .atomic)
    }

    /// Total and available bytes of the volume holding the library. (watchOS has no
    /// "available for important usage" key; this is the plain available capacity.)
    nonisolated static func volume() -> (total: Int64, free: Int64) {
        let v = try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        return (Int64(v?.volumeTotalCapacity ?? 0), Int64(v?.volumeAvailableCapacity ?? 0))
    }

    nonisolated static func fileBytes(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
    }

    nonisolated static func folderBytes(_ folder: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in e { total += fileBytes(url) }
        return total
    }
}
