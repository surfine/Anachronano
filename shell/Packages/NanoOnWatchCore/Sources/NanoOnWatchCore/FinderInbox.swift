import CryptoKit
import Foundation

// Finder "Files" tab drop-in: Documents/Music is the inbox (created on first
// launch), and audio files dropped directly in Documents are collected too.
// Scanning, M3U parsing, playlist path resolution and the resumable import
// transaction live here so they can be unit-tested without a device.

// MARK: - Inbox scanning

/// What one scan of the inbox found, with paths relative to Documents/
/// ("Music/sub/a.mp3", "root.mp3").
public struct InboxPathScan: Equatable, Sendable {
    public var audio: [String]
    public var playlists: [String]
    /// Files inside Documents/Music that are neither audio candidates nor playlists.
    public var unsupported: [String]

    public init(audio: [String] = [], playlists: [String] = [], unsupported: [String] = []) {
        self.audio = audio
        self.playlists = playlists
        self.unsupported = unsupported
    }
}

public enum InboxScanner {
    /// Folder inside Documents/ where Finder drops are collected.
    public static let folderName = "Music"
    public static let playlistExtensions: Set<String> = ["m3u", "m3u8"]
    /// Audio candidates. AVFoundation is asked whether each one is really playable.
    public static let audioExtensions: Set<String> = ImportedSongLibrary.supportedExtensions

    public static func inboxURL(documents: URL) -> URL {
        documents.appending(path: folderName, directoryHint: .isDirectory)
    }

    public static func createInbox(documents: URL, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: inboxURL(documents: documents), withIntermediateDirectories: true)
    }

    /// Scans Documents/Music recursively (including dropped folders) and audio
    /// files directly in Documents. Hidden files and the contents of other
    /// Documents folders (Voice Memos, the debug body file) are ignored.
    public static func scan(documents: URL, fileManager: FileManager = .default) throws -> InboxPathScan {
        var audio: [String] = []
        var playlists: [String] = []
        var unsupported: [String] = []

        let root = try fileManager.contentsOfDirectory(
            at: documents,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [])
        for url in root {
            let name = url.lastPathComponent
            if name.hasPrefix(".") { continue }
            let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard v?.isRegularFile == true, v?.isSymbolicLink != true else { continue }
            let ext = (name as NSString).pathExtension.lowercased()
            if audioExtensions.contains(ext) {
                audio.append(name)
            } else if playlistExtensions.contains(ext) {
                playlists.append(name)
            }
        }

        let inbox = inboxURL(documents: documents)
        if let enumerator = fileManager.enumerator(
            at: inbox,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: { _, _ in true }) {
            for case let url as URL in enumerator {
                let name = url.lastPathComponent
                if name.hasPrefix(".") {
                    let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                    if isDir { enumerator.skipDescendants() }
                    continue
                }
                let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
                if v?.isDirectory == true || v?.isSymbolicLink == true { continue }
                guard v?.isRegularFile == true else { continue }
                guard let rel = relativePath(of: url, under: documents) else { continue }
                let ext = (name as NSString).pathExtension.lowercased()
                if audioExtensions.contains(ext) {
                    audio.append(rel)
                } else if playlistExtensions.contains(ext) {
                    playlists.append(rel)
                } else {
                    unsupported.append(rel)
                }
            }
        }

        return InboxPathScan(audio: sorted(audio), playlists: sorted(playlists), unsupported: sorted(unsupported))
    }

    /// The path of `url` relative to `base`, with "/" separators.
    static func relativePath(of url: URL, under base: URL) -> String? {
        let b = base.standardizedFileURL.path
        let p = url.standardizedFileURL.path
        let prefix = b.hasSuffix("/") ? b : b + "/"
        guard p.hasPrefix(prefix) else { return nil }
        return String(p.dropFirst(prefix.count))
    }

    private static func sorted(_ paths: [String]) -> [String] {
        paths.sorted { a, b in
            let o = a.compare(b, options: [.numeric, .caseInsensitive])
            return o == .orderedSame ? a < b : o == .orderedAscending
        }
    }
}

/// Stages files delivered by AirDrop / "Open in iPod nano" into Documents/Music,
/// where the normal inbox scan imports them. A name collision gets " 2", " 3", ... .
public enum InboxStaging {
    public static func stageIncoming(url: URL, inbox: URL, fileManager: FileManager = .default) throws -> URL {
        try fileManager.createDirectory(at: inbox, withIntermediateDirectories: true)
        let name = url.lastPathComponent
        var destination = inbox.appending(path: name)
        if fileManager.fileExists(atPath: destination.path) {
            let base = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            var n = 2
            repeat {
                let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
                destination = inbox.appending(path: candidate)
                n += 1
            } while fileManager.fileExists(atPath: destination.path)
        }
        try fileManager.copyItem(at: url, to: destination)
        return destination
    }
}

// MARK: - M3U / M3U8

public enum M3UParser {
    /// UTF-8 (with or without BOM), UTF-16 with BOM, else Latin-1.
    public static func decode(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(2))
        if bytes == [0xFF, 0xFE], let s = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) { return s }
        if bytes == [0xFE, 0xFF], let s = String(data: data.dropFirst(2), encoding: .utf16BigEndian) { return s }
        if let s = String(data: data, encoding: .utf8) {
            return s.hasPrefix("\u{FEFF}") ? String(s.dropFirst()) : s
        }
        return String(data: data, encoding: .isoLatin1) ?? ""
    }

    /// Playlist path lines: comments (#EXTM3U, #EXTINF, ...), blank lines and
    /// CR/LF/CRLF line endings are skipped. Backslashes become "/".
    public static func parse(data: Data) -> [String] {
        entries(from: decode(data))
    }

    public static func entries(from text: String) -> [String] {
        var out: [String] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for raw in normalized.split(separator: "\n") {
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            line = line.replacingOccurrences(of: "\\", with: "/")
            line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { out.append(line) }
        }
        return out
    }
}

public struct PlaylistResolution: Equatable, Sendable {
    public var name: String
    public var songIDs: [String]
    public var unmatchedCount: Int

    public init(name: String, songIDs: [String], unmatchedCount: Int) {
        self.name = name
        self.songIDs = songIDs
        self.unmatchedCount = unmatchedCount
    }
}

public enum PlaylistPathResolver {
    /// Resolves relative entries against the playlist's folder and maps them to
    /// the songs imported in this batch. Entries that are absolute, URLs, escape
    /// the Documents root, or match no imported file are counted as unmatched.
    public static func resolve(playlistRelativePath: String, entries: [String],
                               songIDsByRelativePath: [String: String]) -> PlaylistResolution {
        let name = ImportedPlaylist.name(fromFileName: playlistRelativePath)
        let dir = (playlistRelativePath as NSString).deletingLastPathComponent
        let base = dir.isEmpty ? [] : dir.split(separator: "/").map(String.init)

        var exact: [String: String] = [:]
        var folded: [String: String] = [:]
        for (path, id) in songIDsByRelativePath {
            let key = normalize(path)
            exact[key] = id
            folded[key.lowercased()] = id
        }

        var ids: [String] = []
        var unmatched = 0
        for entry in entries {
            var candidates: [String] = []
            if let c = resolve(entry, base: base) { candidates.append(c) }
            if let decoded = entry.removingPercentEncoding, decoded != entry,
               let c = resolve(decoded, base: base) { candidates.append(c) }
            var found: String?
            for c in candidates {
                if let id = exact[c] { found = id; break }
            }
            if found == nil {
                for c in candidates {
                    if let id = folded[c.lowercased()] { found = id; break }
                }
            }
            if let id = found {
                ids.append(id)
            } else {
                unmatched += 1
            }
        }
        return PlaylistResolution(name: name, songIDs: ids, unmatchedCount: unmatched)
    }

    static func resolve(_ entry: String, base: [String]) -> String? {
        var e = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if e.isEmpty { return nil }
        e = e.replacingOccurrences(of: "\\", with: "/")
        if e.hasPrefix("/") || e.contains("://") { return nil }
        if e.count >= 3, e[e.index(e.startIndex, offsetBy: 1)] == ":" { return nil }
        var comps = base
        for part in e.split(separator: "/", omittingEmptySubsequences: true) {
            let s = String(part)
            if s == "." { continue }
            if s == ".." {
                guard !comps.isEmpty else { return nil }
                comps.removeLast()
            } else {
                comps.append(s)
            }
        }
        guard !comps.isEmpty else { return nil }
        return comps.joined(separator: "/")
    }

    private static func normalize(_ path: String) -> String {
        let p = path.replacingOccurrences(of: "\\", with: "/")
        var comps: [String] = []
        for part in p.split(separator: "/", omittingEmptySubsequences: true) {
            let s = String(part)
            if s == "." { continue }
            if s == "..", !comps.isEmpty { comps.removeLast(); continue }
            comps.append(s)
        }
        return comps.joined(separator: "/")
    }
}

// MARK: - Library file and resumable import

public enum InboxRejectionReason: Equatable, Sendable {
    case unsupportedFormat(String)
    case unplayable
    case unreadable
}

public struct InboxRejection: Equatable, Sendable {
    public var fileName: String
    public var reason: InboxRejectionReason

    public init(fileName: String, reason: InboxRejectionReason) {
        self.fileName = fileName
        self.reason = reason
    }
}

public struct InboxProgress: Equatable, Sendable {
    public var completed: Int
    public var total: Int

    public init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }
}

public struct InboxImportReport: Equatable, Sendable {
    public var library: ImportedSongLibrary
    public var importedCount: Int
    public var duplicateCount: Int
    public var playlistCount: Int
    public var unmatchedPlaylistEntryCount: Int
    public var rejections: [InboxRejection]

    public init(library: ImportedSongLibrary, importedCount: Int = 0, duplicateCount: Int = 0,
                playlistCount: Int = 0, unmatchedPlaylistEntryCount: Int = 0,
                rejections: [InboxRejection] = []) {
        self.library = library
        self.importedCount = importedCount
        self.duplicateCount = duplicateCount
        self.playlistCount = playlistCount
        self.unmatchedPlaylistEntryCount = unmatchedPlaylistEntryCount
        self.rejections = rejections
    }

    public var hadActivity: Bool {
        importedCount > 0 || duplicateCount > 0 || playlistCount > 0 || !rejections.isEmpty
    }
}

/// Tags read from an audio file by AVFoundation in the app target.
public struct InboxAudioMetadata: Equatable, Sendable {
    public var metadataTitle: String?
    public var artist: String
    public var album: String
    public var duration: TimeInterval
    public var genre: String?
    public var composer: String?
    public var year: Int?
    public var isCompilation: Bool?
    public var albumArtist: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var rating: Int?
    public var lyrics: String?

    public init(metadataTitle: String? = nil, artist: String = "", album: String = "", duration: TimeInterval,
                genre: String? = nil, composer: String? = nil, year: Int? = nil, isCompilation: Bool? = nil,
                albumArtist: String? = nil, trackNumber: Int? = nil, discNumber: Int? = nil,
                rating: Int? = nil, lyrics: String? = nil) {
        self.metadataTitle = metadataTitle
        self.artist = artist
        self.album = album
        self.duration = duration
        self.genre = genre
        self.composer = composer
        self.year = year
        self.isCompilation = isCompilation
        self.albumArtist = albumArtist
        self.trackNumber = trackNumber
        self.discNumber = discNumber
        self.rating = rating
        self.lyrics = lyrics
    }
}

/// Reads and writes ImportedSongs/index.json; also clears orphaned files left
/// by an interrupted copy. The duplicate rule is content-based: SHA-256 of the
/// file bytes (exact identity, independent of missing or wrong tags).
public enum ImportedSongLibraryFile {
    public static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Loads the index and drops rows whose stored file is gone. `corrupt` is
    /// true when an index file exists but cannot be decoded; callers must not
    /// delete files in that case.
    public static func load(folder: URL, fileManager: FileManager = .default) -> (library: ImportedSongLibrary, corrupt: Bool) {
        let index = folder.appending(path: ImportedSongLibrary.indexName)
        guard fileManager.fileExists(atPath: index.path) else { return (ImportedSongLibrary(), false) }
        guard let data = try? Data(contentsOf: index), let decoded = try? ImportedSongLibrary.decode(data) else {
            return (ImportedSongLibrary(), true)
        }
        var kept = decoded
        for s in decoded.songs where !fileManager.fileExists(atPath: folder.appending(path: s.storedName).path) {
            kept.remove(id: s.id)
        }
        return (kept, false)
    }

    public static func save(_ library: ImportedSongLibrary, folder: URL, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try library.encoded().write(to: folder.appending(path: ImportedSongLibrary.indexName), options: .atomic)
    }

    /// Removes files in the songs folder that the index does not reference.
    @discardableResult
    public static func cleanupOrphans(library: ImportedSongLibrary, folder: URL,
                                      fileManager: FileManager = .default) -> Int {
        guard let contents = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return 0 }
        var keep = Set(library.songs.map(\.storedName))
        keep.insert(ImportedSongLibrary.indexName)
        var removed = 0
        for url in contents {
            let name = url.lastPathComponent
            if keep.contains(name) || name.hasPrefix(".") { continue }
            if (try? fileManager.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    static func makeSong(id: String, storedName: String, originalName: String,
                         destination: URL, hash: String, metadata: InboxAudioMetadata) -> ImportedSong {
        let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        return ImportedSong(
            id: id, storedName: storedName, originalName: originalName,
            title: ImportedSongLibrary.displayTitle(metadataTitle: metadata.metadataTitle, originalName: originalName),
            artist: metadata.artist, album: metadata.album,
            duration: metadata.duration.isFinite ? metadata.duration : 0,
            byteCount: Int64(size), contentHash: hash, addedAt: Date(),
            genre: metadata.genre, composer: metadata.composer,
            year: metadata.year, isCompilation: metadata.isCompilation,
            albumArtist: metadata.albumArtist, trackNumber: metadata.trackNumber, discNumber: metadata.discNumber,
            rating: metadata.rating, lyrics: metadata.lyrics)
    }
}

/// Imports the inbox transactionally. Files are copied and the index saved
/// after each song; the inbox sources are only removed after every song and
/// playlist of the batch has been committed. If the app is killed halfway, the
/// next run finds the sources still in place, treats already-saved files as
/// duplicates by content hash, cleans any orphaned copy, and finishes the rest.
public struct InboxImporter: Sendable {
    public let documents: URL
    public let libraryFolder: URL
    public let probe: @Sendable (URL) async throws -> InboxAudioMetadata?

    public init(documents: URL, libraryFolder: URL,
                probe: @escaping @Sendable (URL) async throws -> InboxAudioMetadata?) {
        self.documents = documents
        self.libraryFolder = libraryFolder
        self.probe = probe
    }

    public func run(progress: (@Sendable (InboxProgress) -> Void)? = nil) async throws -> InboxImportReport {
        let fm = FileManager.default
        try InboxScanner.createInbox(documents: documents, fileManager: fm)
        try fm.createDirectory(at: libraryFolder, withIntermediateDirectories: true)

        let loaded = ImportedSongLibraryFile.load(folder: libraryFolder, fileManager: fm)
        var library = loaded.library
        if !loaded.corrupt {
            ImportedSongLibraryFile.cleanupOrphans(library: library, folder: libraryFolder, fileManager: fm)
            // Persist a pruned index if rows for missing files were dropped.
            if fileExists(libraryFolder.appending(path: ImportedSongLibrary.indexName), fm) {
                try? ImportedSongLibraryFile.save(library, folder: libraryFolder, fileManager: fm)
            }
        }

        let scan = try InboxScanner.scan(documents: documents, fileManager: fm)
        var rejections: [InboxRejection] = scan.unsupported.map { rel in
            let name = (rel as NSString).lastPathComponent
            let ext = (name as NSString).pathExtension.lowercased()
            return InboxRejection(fileName: name, reason: .unsupportedFormat(ext))
        }

        let total = scan.audio.count + scan.playlists.count
        var completed = 0
        progress?(InboxProgress(completed: 0, total: total))

        var imported = 0
        var duplicates = 0
        var playlistsImported = 0
        var unmatched = 0
        var pathToSongID: [String: String] = [:]
        var audioSourcesToRemove: [String] = []

        for rel in scan.audio {
            try Task.checkCancellation()
            let source = documents.appending(path: rel)
            let originalName = source.lastPathComponent
            guard fileExists(source, fm) else {
                completed += 1
                progress?(InboxProgress(completed: completed, total: total))
                continue
            }

            let hash: String
            do {
                hash = try ImportedSongLibraryFile.sha256(source)
            } catch {
                rejections.append(InboxRejection(fileName: originalName, reason: .unreadable))
                completed += 1
                progress?(InboxProgress(completed: completed, total: total))
                continue
            }

            // Duplicate rule: identical file bytes (SHA-256), even under a new name.
            if let existing = library.songs.first(where: { $0.contentHash == hash }),
               fileExists(libraryFolder.appending(path: existing.storedName), fm) {
                duplicates += 1
                pathToSongID[rel] = existing.id
                audioSourcesToRemove.append(rel)
                completed += 1
                progress?(InboxProgress(completed: completed, total: total))
                continue
            }

            let id = ImportedSongLibrary.newID()
            guard let stored = ImportedSongLibrary.storedName(id: id, originalName: originalName) else {
                rejections.append(InboxRejection(fileName: originalName,
                                                 reason: .unsupportedFormat((originalName as NSString).pathExtension.lowercased())))
                completed += 1
                progress?(InboxProgress(completed: completed, total: total))
                continue
            }
            let dest = libraryFolder.appending(path: stored)
            try? fm.removeItem(at: dest)
            try fm.copyItem(at: source, to: dest)

            let metadata: InboxAudioMetadata?
            do {
                metadata = try await probe(dest)
            } catch {
                try? fm.removeItem(at: dest)
                throw error
            }
            guard let metadata else {
                try? fm.removeItem(at: dest)
                rejections.append(InboxRejection(fileName: originalName, reason: .unplayable))
                completed += 1
                progress?(InboxProgress(completed: completed, total: total))
                continue
            }

            let song = ImportedSongLibraryFile.makeSong(id: id, storedName: stored, originalName: originalName,
                                                        destination: dest, hash: hash, metadata: metadata)
            let previous = library
            switch library.add(song) {
            case .added:
                do {
                    try ImportedSongLibraryFile.save(library, folder: libraryFolder, fileManager: fm)
                } catch {
                    library = previous
                    try? fm.removeItem(at: dest)
                    throw error
                }
                imported += 1
                pathToSongID[rel] = song.id
            case .duplicate(let existing):
                try? fm.removeItem(at: dest)
                duplicates += 1
                pathToSongID[rel] = existing.id
            }
            audioSourcesToRemove.append(rel)
            completed += 1
            progress?(InboxProgress(completed: completed, total: total))
        }

        // Playlists resolve against the songs imported in this same batch. The
        // audio sources stay in the inbox until all playlist files are removed,
        // so a crash here can still resolve every relative path on the next run.
        for rel in scan.playlists {
            try Task.checkCancellation()
            let source = documents.appending(path: rel)
            guard fileExists(source, fm) else {
                completed += 1
                progress?(InboxProgress(completed: completed, total: total))
                continue
            }
            let data: Data
            do {
                data = try Data(contentsOf: source)
            } catch {
                rejections.append(InboxRejection(fileName: source.lastPathComponent, reason: .unreadable))
                completed += 1
                progress?(InboxProgress(completed: completed, total: total))
                continue
            }
            let entries = M3UParser.parse(data: data)
            let resolution = PlaylistPathResolver.resolve(playlistRelativePath: rel, entries: entries,
                                                           songIDsByRelativePath: pathToSongID)
            let previous = library
            library.addPlaylist(name: resolution.name, songIDs: resolution.songIDs)
            do {
                try ImportedSongLibraryFile.save(library, folder: libraryFolder, fileManager: fm)
            } catch {
                library = previous
                throw error
            }
            try fm.removeItem(at: source)
            playlistsImported += 1
            unmatched += resolution.unmatchedCount
            completed += 1
            progress?(InboxProgress(completed: completed, total: total))
        }

        // All playlists are committed and gone: now move the audio files out.
        for rel in audioSourcesToRemove {
            let url = documents.appending(path: rel)
            if fileExists(url, fm) {
                try fm.removeItem(at: url)
            }
        }
        removeEmptySubdirectories(in: InboxScanner.inboxURL(documents: documents), fm)

        return InboxImportReport(library: library, importedCount: imported, duplicateCount: duplicates,
                                 playlistCount: playlistsImported, unmatchedPlaylistEntryCount: unmatched,
                                 rejections: rejections)
    }

    private func fileExists(_ url: URL, _ fm: FileManager) -> Bool {
        fm.fileExists(atPath: url.path)
    }

    private func removeEmptySubdirectories(in inbox: URL, _ fm: FileManager) {
        guard let enumerator = fm.enumerator(at: inbox, includingPropertiesForKeys: [.isDirectoryKey], options: []) else { return }
        var dirs: [URL] = []
        for case let url as URL in enumerator {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if url.standardizedFileURL != inbox.standardizedFileURL { dirs.append(url) }
            }
        }
        for dir in dirs.sorted(by: { $0.path.count > $1.path.count }) {
            let contents = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
            if contents.allSatisfy({ $0.lastPathComponent.hasPrefix(".") }) {
                try? fm.removeItem(at: dir)
            }
        }
    }
}

// MARK: - Files app picker import (shared path, no source removal)

public struct PickedFilesImportReport: Equatable, Sendable {
    public var library: ImportedSongLibrary
    public var addedCount: Int
    public var duplicateCount: Int
    public var refusedCount: Int

    public init(library: ImportedSongLibrary, addedCount: Int = 0, duplicateCount: Int = 0, refusedCount: Int = 0) {
        self.library = library
        self.addedCount = addedCount
        self.duplicateCount = duplicateCount
        self.refusedCount = refusedCount
    }
}

/// The Files picker path, using the same copy/probe/hash/dedupe/SHA-256 index
/// code as the inbox, but never deleting the picked source.
public struct ImportedSongFileImporter: Sendable {
    public let libraryFolder: URL
    public let probe: @Sendable (URL) async throws -> InboxAudioMetadata?

    public init(libraryFolder: URL, probe: @escaping @Sendable (URL) async throws -> InboxAudioMetadata?) {
        self.libraryFolder = libraryFolder
        self.probe = probe
    }

    public func importFiles(_ urls: [URL]) async throws -> PickedFilesImportReport {
        let fm = FileManager.default
        try fm.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
        var library = ImportedSongLibraryFile.load(folder: libraryFolder, fileManager: fm).library
        var added = 0
        var duplicates = 0
        var refused = 0
        for source in urls {
            try Task.checkCancellation()
            let originalName = source.lastPathComponent
            let hash: String
            do {
                hash = try ImportedSongLibraryFile.sha256(source)
            } catch {
                refused += 1
                continue
            }
            if library.songs.contains(where: { $0.contentHash == hash }) {
                duplicates += 1
                continue
            }
            let id = ImportedSongLibrary.newID()
            guard let stored = ImportedSongLibrary.storedName(id: id, originalName: originalName) else {
                refused += 1
                continue
            }
            let dest = libraryFolder.appending(path: stored)
            do {
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: source, to: dest)
                guard let metadata = try await probe(dest) else {
                    try? fm.removeItem(at: dest)
                    refused += 1
                    continue
                }
                let song = ImportedSongLibraryFile.makeSong(id: id, storedName: stored, originalName: originalName,
                                                            destination: dest, hash: hash, metadata: metadata)
                let previous = library
                switch library.add(song) {
                case .added:
                    do {
                        try ImportedSongLibraryFile.save(library, folder: libraryFolder, fileManager: fm)
                    } catch {
                        library = previous
                        try? fm.removeItem(at: dest)
                        throw error
                    }
                    added += 1
                case .duplicate:
                    try? fm.removeItem(at: dest)
                    duplicates += 1
                }
            } catch is CancellationError {
                try? fm.removeItem(at: dest)
                throw CancellationError()
            } catch {
                try? fm.removeItem(at: dest)
                refused += 1
            }
        }
        return PickedFilesImportReport(library: library, addedCount: added, duplicateCount: duplicates, refusedCount: refused)
    }
}
