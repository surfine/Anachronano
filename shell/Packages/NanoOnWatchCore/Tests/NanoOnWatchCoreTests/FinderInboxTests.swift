import Foundation
import Testing
@testable import NanoOnWatchCore

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "finder-inbox-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func write(_ url: URL, _ text: String) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func write(_ url: URL, data: [UInt8]) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(data).write(to: url)
}

private final class ProbeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var failAt: Int?
    var handler: @Sendable (URL) -> InboxAudioMetadata?

    init(handler: @escaping @Sendable (URL) -> InboxAudioMetadata? = { _ in
        InboxAudioMetadata(metadataTitle: nil, artist: "Artist", album: "Album",
                           duration: 12, genre: "Rock", composer: "Composer", year: 1999, isCompilation: false)
    }) {
        self.handler = handler
    }

    func probe(_ url: URL) async throws -> InboxAudioMetadata? {
        let (n, failAt) = lock.withLock { () -> (Int, Int?) in
            calls += 1
            return (calls, self.failAt)
        }
        if let failAt, n == failAt { throw CancellationError() }
        return handler(url)
    }
}

private final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [InboxProgress] = []
    func append(_ p: InboxProgress) {
        lock.lock()
        storage.append(p)
        lock.unlock()
    }
    var values: [InboxProgress] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@Suite("Finder inbox scanning")
struct FinderInboxScanTests {
    @Test("Creates Documents/Music and recursively finds audio and playlists, ignoring hidden and unrelated files")
    func scanRules() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appending(path: "Documents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try InboxScanner.createInbox(documents: docs)
        #expect(FileManager.default.fileExists(atPath: InboxScanner.inboxURL(documents: docs).path))

        // In Documents/Music, recursively.
        try write(docs.appending(path: "Music/a.mp3"), "a")
        try write(docs.appending(path: "Music/sub/b.M4A"), "b")
        try write(docs.appending(path: "Music/sub/deep/c.aiff"), "c")
        try write(docs.appending(path: "Music/Mixed.WAV"), "w")
        try write(docs.appending(path: "Music/list.m3u"), "#EXTM3U")
        try write(docs.appending(path: "Music/sub/list2.m3u8"), "#EXTM3U")
        try write(docs.appending(path: "Music/notes.txt"), "notes")
        try write(docs.appending(path: "Music/cover.jpg"), "jpg")
        try write(docs.appending(path: "Music/.hidden.mp3"), "hidden")
        try write(docs.appending(path: "Music/.hiddenDir/inner.mp3"), "hidden dir")
        try write(docs.appending(path: "Music/sub/.DS_Store"), "junk")

        // Directly in Documents: audio and playlists are collected; other files/folders ignored.
        try write(docs.appending(path: "root.mp3"), "r")
        try write(docs.appending(path: "root.wav"), "r2")
        try write(docs.appending(path: "root.m3u"), "#EXTM3U")
        try write(docs.appending(path: "notes.txt"), "notes")
        try write(docs.appending(path: "nano7-body.json"), "{}")
        try write(docs.appending(path: ".DS_Store"), "junk")
        try write(docs.appending(path: "Voice Memos/memo.m4a"), "memo")

        let scan = try InboxScanner.scan(documents: docs)
        #expect(scan.audio == [
            "Music/a.mp3",
            "Music/Mixed.WAV",
            "Music/sub/b.M4A",
            "Music/sub/deep/c.aiff",
            "root.mp3",
            "root.wav",
        ])
        #expect(scan.playlists == ["Music/list.m3u", "Music/sub/list2.m3u8", "root.m3u"])
        #expect(scan.unsupported == ["Music/cover.jpg", "Music/notes.txt"])
    }

    @Test("Incoming files and folders are staged into Documents/Music with collision-safe names")
    func stageIncoming() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appending(path: "Documents", directoryHint: .isDirectory)
        let inbox = InboxScanner.inboxURL(documents: docs)
        let source = root.appending(path: "incoming", directoryHint: .isDirectory)
        try write(source.appending(path: "song.mp3"), "airdrop-bytes")
        try write(source.appending(path: "folder/sub/track.m4a"), "nested-bytes")

        let first = try InboxStaging.stageIncoming(url: source.appending(path: "song.mp3"), inbox: inbox)
        #expect(first.lastPathComponent == "song.mp3")
        #expect(try String(contentsOf: first, encoding: .utf8) == "airdrop-bytes")
        let second = try InboxStaging.stageIncoming(url: source.appending(path: "song.mp3"), inbox: inbox)
        #expect(second.lastPathComponent == "song 2.mp3")
        let folder = try InboxStaging.stageIncoming(url: source.appending(path: "folder"), inbox: inbox)
        #expect(folder.lastPathComponent == "folder")
        #expect(FileManager.default.fileExists(atPath: inbox.appending(path: "folder/sub/track.m4a").path))
        // The original incoming URL is left untouched for the system's Inbox to clean.
        #expect(FileManager.default.fileExists(atPath: source.appending(path: "song.mp3").path))

        let scan = try InboxScanner.scan(documents: docs)
        #expect(Set(scan.audio) == Set(["Music/song.mp3", "Music/song 2.mp3", "Music/folder/sub/track.m4a"]))
    }

    @Test("All required audio extensions are candidates; unknown extensions are unsupported")
    func extensions() throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appending(path: "Documents", directoryHint: .isDirectory)
        try InboxScanner.createInbox(documents: docs)
        let names = ["a.mp3", "b.m4a", "c.aac", "d.alac", "e.wav", "f.aiff", "g.aif", "h.caf", "i.flac"]
        for n in names { try write(docs.appending(path: "Music/\(n)"), "x") }
        try write(docs.appending(path: "Music/bad.ogg"), "x")
        try write(docs.appending(path: "Music/bad.wma"), "x")
        let scan = try InboxScanner.scan(documents: docs)
        #expect(Set(scan.audio) == Set(names.map { "Music/\($0)" }))
        #expect(scan.unsupported == ["Music/bad.ogg", "Music/bad.wma"])
    }
}

@Suite("M3U playlists")
struct M3UPlaylistTests {
    @Test("UTF-8 with BOM, CRLF, comments, #EXTINF and backslash paths")
    func utf8BOMAndCRLF() {
        let text = "\u{FEFF}#EXTM3U\r\n#EXTINF:123,Artist - Song\r\n\r\n  ./sub\\a b.mp3  \r\n# a comment\r\n../up.m4a\r\n"
        let entries = M3UParser.parse(data: Data(text.utf8))
        #expect(entries == ["./sub/a b.mp3", "../up.m4a"])
    }

    @Test("UTF-8 without BOM keeps CJK and accented names")
    func utf8() {
        let entries = M3UParser.parse(data: Data("歌曲/張學友.mp3\n".utf8))
        #expect(entries == ["歌曲/張學友.mp3"])
    }

    @Test("Latin-1 fallback decodes bytes that are not valid UTF-8")
    func latin1() throws {
        var bytes = Array("Café.mp3\r\n".data(using: .isoLatin1)!)
        bytes[3] = 0xE9 // invalid UTF-8 on purpose
        let entries = M3UParser.parse(data: Data(bytes))
        #expect(entries == ["Café.mp3"])
    }

    @Test("Relative entries resolve against the playlist folder; absolute, URL, escaping and missing entries are unmatched")
    func resolution() {
        let map = [
            "Music/sub/a.mp3": "file:1",
            "Music/sub/b é.mp3": "file:2",
            "Music/c.mp3": "file:3",
            "Music/sub/deep/d.wav": "file:4",
        ]
        let entries = [
            "a.mp3",
            "./b é.mp3",
            "../c.mp3",
            "deep/d.wav",
            "A.MP3",
            "b%20%C3%A9.mp3",
            "missing.mp3",
            "/abs/a.mp3",
            "http://example.com/x.mp3",
            "../../../escape.mp3",
            "D:\\music\\a.mp3",
        ]
        let r = PlaylistPathResolver.resolve(playlistRelativePath: "Music/sub/list.m3u",
                                             entries: entries, songIDsByRelativePath: map)
        #expect(r.name == "list")
        #expect(r.songIDs == ["file:1", "file:2", "file:3", "file:4", "file:1", "file:2"])
        #expect(r.unmatchedCount == 5)
    }

    @Test("A playlist in Documents root resolves paths relative to Documents")
    func rootPlaylist() {
        let r = PlaylistPathResolver.resolve(playlistRelativePath: "Road Trip.m3u8",
                                             entries: ["Music\\a\\\\b.mp3", "b.mp3"],
                                             songIDsByRelativePath: ["Music/a/b.mp3": "file:9", "b.mp3": "file:8"])
        #expect(r.name == "Road Trip")
        #expect(r.songIDs == ["file:9", "file:8"])
        #expect(r.unmatchedCount == 0)
    }
}

@Suite("Imported playlists in the library")
struct ImportedPlaylistTests {
    private func song(_ title: String, hash: String, id: String) -> ImportedSong {
        ImportedSong(id: id, storedName: ImportedSongLibrary.storedName(id: id, originalName: "x.mp3") ?? "",
                     originalName: "\(title).mp3", title: title, duration: 1, byteCount: 1,
                     contentHash: hash, addedAt: Date(timeIntervalSince1970: 1))
    }

    @Test("Old index JSON without playlists still decodes")
    func backwardCompatible() throws {
        let s = song("A", hash: "h1", id: "file:1")
        let data = try ImportedSongLibrary(songs: [s]).encoded()
        var obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        obj.removeValue(forKey: "playlists")
        let old = try JSONSerialization.data(withJSONObject: obj)
        let decoded = try ImportedSongLibrary.decode(old)
        #expect(decoded.songs == [s])
        #expect(decoded.playlists.isEmpty)
    }

    @Test("Same playlist name replaces in place and keeps its ID; removing a song prunes playlist entries")
    func addReplaceRemove() {
        var lib = ImportedSongLibrary()
        let a = song("A", hash: "1", id: "file:1")
        let b = song("B", hash: "2", id: "file:2")
        lib.add(a); lib.add(b)
        let p = lib.addPlaylist(name: "Mix", songIDs: [a.id, b.id])
        let again = lib.addPlaylist(name: "mix", songIDs: [b.id])
        #expect(lib.playlists.count == 1)
        #expect(again.id == p.id)
        #expect(lib.entries(inPlaylist: p.id).map(\.title) == ["B"])
        #expect(lib.playlistEntries.map(\.id) == [p.id])
        #expect(lib.playlistEntries.first?.kind == .playlist)
        lib.removePlaylist(id: p.id)
        #expect(lib.playlists.isEmpty)

        let q = lib.addPlaylist(name: "Lists", songIDs: [a.id, b.id])
        lib.remove(id: a.id)
        #expect(lib.songs(inPlaylist: q.id).map(\.title) == ["B"])
        #expect(lib.entries(inPlaylist: q.id).map(\.id) == [b.id])
    }
}

@Suite("Resumable Finder inbox import")
struct FinderInboxImportTests {
    private func setup() throws -> (root: URL, docs: URL, library: URL) {
        let root = try makeTempDirectory()
        let docs = root.appending(path: "Documents", directoryHint: .isDirectory)
        let library = root.appending(path: "Application Support/ImportedSongs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try InboxScanner.createInbox(documents: docs)
        return (root, docs, library)
    }

    @Test("Interrupted halfway: next run resumes without duplicating or losing songs; playlist matches the same batch")
    func resumeAfterInterruption() async throws {
        let env = try setup()
        defer { try? FileManager.default.removeItem(at: env.root) }
        try write(env.docs.appending(path: "Music/one.mp3"), "one-bytes")
        try write(env.docs.appending(path: "Music/sub/two.m4a"), "two-bytes")
        try write(env.docs.appending(path: "Music/three.wav"), "three-bytes")
        try write(env.docs.appending(path: "Music/unsupported.txt"), "hello")
        try write(env.docs.appending(path: "Music/list.m3u"),
                  "#EXTM3U\r\n#EXTINF:1,A - One\r\none.mp3\r\nmissing.mp3\r\nsub/two.m4a\r\n../../escape.mp3\r\n")

        let box = ProbeBox()
        box.failAt = 2 // system kills the app during the second probe
        let first = InboxImporter(documents: env.docs, libraryFolder: env.library, probe: box.probe)
        var threw = false
        do {
            _ = try await first.run()
        } catch is CancellationError {
            threw = true
        }
        #expect(threw)
        // The first song was committed to the index; every inbox source is still there.
        let mid = ImportedSongLibraryFile.load(folder: env.library).library
        #expect(mid.songs.count == 1)
        #expect(mid.songs.first?.title == "one")
        for rel in ["one.mp3", "sub/two.m4a", "three.wav", "list.m3u", "unsupported.txt"] {
            #expect(FileManager.default.fileExists(atPath: env.docs.appending(path: "Music/\(rel)").path))
        }
        // The committed song keeps its copy; no staged copy was left by the failed probe.
        let midFiles = try FileManager.default.contentsOfDirectory(atPath: env.library.path)
        #expect(Set(midFiles) == Set(["index.json", try #require(mid.songs.first?.storedName)]))

        box.failAt = nil
        let progress = ProgressBox()
        let second = InboxImporter(documents: env.docs, libraryFolder: env.library, probe: box.probe)
        let report = try await second.run(progress: { progress.append($0) })

        #expect(report.importedCount == 2)
        #expect(report.duplicateCount == 1)
        #expect(report.playlistCount == 1)
        #expect(report.unmatchedPlaylistEntryCount == 2)
        #expect(report.rejections == [InboxRejection(fileName: "unsupported.txt",
                                                     reason: .unsupportedFormat("txt"))])
        #expect(report.library.songs.count == 3)
        #expect(report.library.playlists.count == 1)
        let playlist = try #require(report.library.playlists.first)
        #expect(playlist.name == "list")
        let titles = report.library.entries(inPlaylist: playlist.id).map(\.title)
        #expect(titles == ["one", "two"])
        #expect(Set(report.library.songs.map(\.title)) == ["one", "two", "three"])

        // Sources are gone after success; the unsupported file stays in place.
        for rel in ["one.mp3", "sub/two.m4a", "three.wav", "list.m3u"] {
            #expect(!FileManager.default.fileExists(atPath: env.docs.appending(path: "Music/\(rel)").path))
        }
        #expect(FileManager.default.fileExists(atPath: env.docs.appending(path: "Music/unsupported.txt").path))
        #expect(!FileManager.default.fileExists(atPath: env.docs.appending(path: "Music/sub").path))

        let p = try #require(progress.values.first)
        #expect(p == InboxProgress(completed: 0, total: 4))
        #expect(progress.values.last == InboxProgress(completed: 4, total: 4))
    }

    @Test("Dropping the same batch again keeps one song per content and one playlist per name")
    func idempotentSecondDrop() async throws {
        let env = try setup()
        defer { try? FileManager.default.removeItem(at: env.root) }
        let files: [(String, String)] = [("Music/a.mp3", "aaa"), ("Music/sub/b.mp3", "bbb")]
        let m3u = "#EXTM3U\na.mp3\nsub/b.mp3\n"
        for (rel, text) in files { try write(env.docs.appending(path: rel), text) }
        try write(env.docs.appending(path: "Music/mix.m3u"), m3u)

        let box = ProbeBox()
        let importer = InboxImporter(documents: env.docs, libraryFolder: env.library, probe: box.probe)
        let one = try await importer.run()
        #expect(one.importedCount == 2 && one.playlistCount == 1)
        let playlistID = try #require(one.library.playlists.first?.id)

        // Simulate a kill after the index was saved but before the inbox was cleared:
        // the same files are still in the inbox on the next run.
        for (rel, text) in files { try write(env.docs.appending(path: rel), text) }
        try write(env.docs.appending(path: "Music/mix.m3u"), m3u)
        let two = try await importer.run()
        #expect(two.importedCount == 0)
        #expect(two.duplicateCount == 2)
        #expect(two.playlistCount == 1)
        #expect(two.library.songs.count == 2)
        #expect(two.library.playlists.count == 1)
        #expect(two.library.playlists.first?.id == playlistID)
        #expect(two.library.playlists.first?.songIDs.count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: env.docs.appending(path: "Music").path).isEmpty)
    }

    @Test("Duplicate rule is file content (SHA-256): same bytes under another name is skipped; same tags with other bytes is kept")
    func duplicateRule() async throws {
        let env = try setup()
        defer { try? FileManager.default.removeItem(at: env.root) }
        try write(env.docs.appending(path: "Music/orig.mp3"), "same-bytes")
        try write(env.docs.appending(path: "Music/copy.mp3"), "same-bytes")
        try write(env.docs.appending(path: "Music/same-tags.mp3"), "different-bytes")

        // The probe gives every file identical tags, proving tags alone do not dedupe.
        let box = ProbeBox { _ in
            InboxAudioMetadata(metadataTitle: "Same", artist: "A", album: "B", duration: 10)
        }
        let importer = InboxImporter(documents: env.docs, libraryFolder: env.library, probe: box.probe)
        let report = try await importer.run()
        #expect(report.importedCount == 2)
        #expect(report.duplicateCount == 1)
        #expect(report.library.songs.count == 2)
        #expect(try FileManager.default.contentsOfDirectory(atPath: env.docs.appending(path: "Music").path).isEmpty)
    }

    @Test("Unplayable audio files stay in the inbox and are reported")
    func unplayableStays() async throws {
        let env = try setup()
        defer { try? FileManager.default.removeItem(at: env.root) }
        try write(env.docs.appending(path: "Music/bad.flac"), "not really audio")
        let box = ProbeBox { _ in nil }
        let importer = InboxImporter(documents: env.docs, libraryFolder: env.library, probe: box.probe)
        let report = try await importer.run()
        #expect(report.importedCount == 0)
        #expect(report.rejections == [InboxRejection(fileName: "bad.flac", reason: .unplayable)])
        #expect(FileManager.default.fileExists(atPath: env.docs.appending(path: "Music/bad.flac").path))
    }

    @Test("Orphaned copies from a crash are cleaned up; a corrupt index is left untouched")
    func orphanCleanup() async throws {
        let env = try setup()
        defer { try? FileManager.default.removeItem(at: env.root) }
        try write(env.docs.appending(path: "Music/a.mp3"), "aaa")
        let box = ProbeBox()
        let importer = InboxImporter(documents: env.docs, libraryFolder: env.library, probe: box.probe)
        let first = try await importer.run()
        let stored = try #require(first.library.songs.first?.storedName)
        // A crash between copying a new file and saving index.json leaves an unreferenced file.
        try write(env.library.appending(path: "orphan.mp3"), "oops")
        _ = try await importer.run()
        let files = try FileManager.default.contentsOfDirectory(atPath: env.library.path)
        #expect(Set(files) == Set(["index.json", stored]))

        // A corrupt index must not trigger deleting the stored songs.
        try write(env.library.appending(path: "index.json"), "{broken")
        _ = try await importer.run()
        #expect(FileManager.default.fileExists(atPath: env.library.appending(path: stored).path))
    }

    @Test("Files picker import shares the same content-hash dedupe and never deletes the source")
    func pickedFiles() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appending(path: "ImportedSongs", directoryHint: .isDirectory)
        let picked = root.appending(path: "picked.mp3")
        try write(picked, "picked-bytes")
        let box = ProbeBox()
        let importer = ImportedSongFileImporter(libraryFolder: library, probe: box.probe)
        let one = try await importer.importFiles([picked, picked])
        #expect(one.addedCount == 1)
        #expect(one.duplicateCount == 1)
        #expect(one.library.songs.count == 1)
        #expect(FileManager.default.fileExists(atPath: picked.path))
    }
}
