#if NANO_QEMU
import Foundation
import NanoOnWatchCore
import Observation

/// The emulated nano's music library, built on the iPhone
/// (tools/self-qemu/library): the chosen songs are exported to
/// NanoQEMU/library/Music, NanoSync builds the iTunes database next to them,
/// and nanolib writes a new NAND from the never-booted one
/// (nand.pristine.n7pg). QEMU keeps nand.n7pg open while it runs, so the new
/// NAND waits as nand.next.n7pg and replaces nand.n7pg at the next launch.
@MainActor
@Observable
final class NanoLibraryBuilder {
    enum Phase: Equatable {
        case idle
        case exporting(done: Int, of: Int)
        case building
        case ready(tracks: Int)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// Songs in the stage folder, i.e. in the last library built.
    private(set) var staged: Set<String> = []

    static var folder: URL { NanoQEMUEngine.folder }
    static var stage: URL { folder.appending(path: "library", directoryHint: .isDirectory) }
    static var music: URL { stage.appending(path: "Music", directoryHint: .isDirectory) }
    static var current: URL { folder.appending(path: "nand.n7pg") }
    static var pristine: URL { folder.appending(path: "nand.pristine.n7pg") }
    static var next: URL { folder.appending(path: "nand.next.n7pg") }

    init() {
        staged = Self.stagedIDs()
    }

    var isWorking: Bool {
        switch phase {
        case .exporting, .building: true
        default: false
        }
    }

    /// A new NAND waits for the next launch of the app.
    var hasPending: Bool { FileManager.default.fileExists(atPath: Self.next.path) }

    /// Export the songs in `selection` that are not in the stage yet, drop the
    /// ones no longer chosen, then build nand.next.n7pg.
    func build(selection: Set<String>, tracks: [PhoneTrack], source: PhoneMusicSource) async {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: Self.music, withIntermediateDirectories: true)
            for id in staged.subtracting(selection) {
                try? fm.removeItem(at: Self.file(id))
            }
            let missing = tracks.filter { selection.contains($0.id) && !staged.contains($0.id) }
            let needed = missing.reduce(Int64(0)) { $0 + $1.estimatedBytes } + Self.size(of: Self.base) + (200 << 20)
            if let free = Self.freeBytes(), free < needed {
                throw Failure("iPhone 空間不足：需要約 \(Self.megabytes(needed))，只剩 \(Self.megabytes(free))。")
            }
            for (i, track) in missing.enumerated() {
                phase = .exporting(done: i, of: missing.count)
                let out = Self.file(track.id)
                do {
                    _ = try await source.exportAudio(id: track.id, to: out)
                } catch {
                    try? fm.removeItem(at: out)
                    throw Failure("「\(track.metadata.title)」\(error.localizedDescription)")
                }
            }
            staged = Self.stagedIDs()
            phase = .building
            // NanoSync writes these again from the songs in Music/.
            try? fm.removeItem(at: Self.stage.appending(path: "iPod_Control"))
            try? fm.removeItem(at: Self.stage.appending(path: "Apps"))
            let base = Self.base.path, stage = Self.stage.path, out = Self.next.path
            let result = await Task.detached { Self.makeLibrary(base: base, stage: stage, out: out) }.value
            if let message = result.error {
                throw Failure(message.contains("booted")
                    ? "找不到沒開過機的 NAND。把原始的 nand.n7pg 複製一份，命名為 nand.pristine.n7pg，放進 NanoQEMU 資料夾。"
                    : message)
            }
            phase = .ready(tracks: result.tracks)
        } catch {
            staged = Self.stagedIDs()
            phase = .failed((error as? Failure)?.message ?? error.localizedDescription)
        }
    }

    /// Before QEMU opens the NAND: put a waiting library in place (the old
    /// NAND and device state are kept as *.previous), and keep a never-booted
    /// copy of the NAND as the base for later libraries.
    static func prepareForLaunch() {
        let fm = FileManager.default
        if fm.fileExists(atPath: next.path) {
            let previous = folder.appending(path: "nand.previous.n7pg")
            let state = folder.appending(path: "state"), oldState = folder.appending(path: "state.previous")
            try? fm.removeItem(at: previous)
            try? fm.moveItem(at: current, to: previous)
            try? fm.removeItem(at: oldState)
            try? fm.moveItem(at: state, to: oldState)
            try? fm.moveItem(at: next, to: current)
        }
        if !fm.fileExists(atPath: pristine.path), fm.fileExists(atPath: current.path),
           nanolib_nand_check(current.path, nil, 0) == 0 {
            // APFS clone: no extra space until the guest writes to nand.n7pg.
            try? fm.copyItem(at: current, to: pristine)
        }
    }

    // MARK: -

    private struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private static var base: URL {
        FileManager.default.fileExists(atPath: pristine.path) ? pristine : current
    }

    private static func file(_ id: String) -> URL {
        music.appending(path: "\(id).m4a")
    }

    private static func stagedIDs() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: music.path)) ?? []
        return Set(names.filter { $0.hasSuffix(".m4a") }.map { String($0.dropLast(4)) })
    }

    private static func size(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private static func freeBytes() -> Int64? {
        try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    private static func megabytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// NanoSync + nanolib, off the main actor (also -nanoBenchLibrary).
    nonisolated static func makeLibrary(base: String, stage: String, out: String)
        -> (tracks: Int, error: String?) {
        var err = [CChar](repeating: 0, count: 512)
        var tracks: Int32 = 0
        let rc = nanolib_make_library(base, stage, out, nil, nil, &tracks, &err, err.count)
        guard rc != 0 else { return (Int(tracks), nil) }
        let bytes = err.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return (0, String(decoding: bytes, as: UTF8.self))
    }
}
#endif

#if NANO_QEMU
import MediaPlayer
import UIKit

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// Syncs the iPhone's music to the emulated iPod. It outlives the sheet, so
/// closing the sheet does not lose track of a sync under way.
@MainActor
@Observable
final class NanoMusicSync {
    static let shared = NanoMusicSync()

    enum Mode: Int, CaseIterable, Identifiable {
        case automatic = 1, music = 0, files = 2
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .automatic: ft("Automatic")
            case .music: ft("Always Use Music App")
            case .files: ft("Music Files Only")
            }
        }
        var bridge: NanoQEMUSyncMode { NanoQEMUSyncMode(rawValue: rawValue) ?? .hybrid }
    }

    struct Song: Identifiable, Hashable, Sendable {
        let id, title, artist, album, owner, albumKey: String
        let order, ms: Int
        let local: Bool
    }

    struct SongSet: Identifiable, Hashable, Sendable {
        let id, name, detail: String
        let songs: [String]
    }

    enum Phase: Equatable { case idle, working, mounting }

    private(set) var phase = Phase.idle
    private(set) var done = 0
    private(set) var total = 0
    private(set) var stage = ""
    private(set) var message: String?
    private(set) var failed = false
    private(set) var tracks = 0
    private(set) var proxyTracks = 0
    private(set) var waiting = false

    private(set) var songs: [Song] = []
    private(set) var albums: [SongSet] = []
    private(set) var playlists: [SongSet] = []
    private(set) var loading = false
    private(set) var access = MPMediaLibrary.authorizationStatus()

    var mode = Mode.automatic { didSet { if mode != oldValue { save(); loadCatalog() } } }
    var chooses = false { didSet { if chooses != oldValue { save() } } }
    var chosen: Set<String> = [] { didSet { save() } }

    private var six = false
    private var restoring = false
    private var generation = 0
    private var watch: Task<Void, Never>?
    private var background = UIBackgroundTaskIdentifier.invalid

    private var key: String { six ? "nanoMusicSync.6" : "nanoMusicSync.7" }
    private var media: String { NanoQEMUEngine.folder(for: six ? "osos" : "nano7").appending(path: "media").path }
    var effectiveMode: Mode { six ? .files : mode }
    var allowed: Bool {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-nanoFakeMusic") { return true }
        #endif
        return access == .authorized
    }
    var chosenCount: Int { songs.reduce(0) { $0 + (chosen.contains($1.id) ? 1 : 0) } }
    var canSync: Bool { phase == .idle && !loading && (chooses ? chosenCount > 0 : !songs.isEmpty) }

    /// Bytes the chosen songs take on the iPod.
    var estimate: Int64 {
        songs.reduce(0) { sum, s in
            guard !chooses || chosen.contains(s.id) else { return sum }
            let copy = s.local && effectiveMode != .music
            return sum + Int64(s.ms) * (copy ? 32 : 1)
        }
    }

    /// The counts alone, for the Sync sheet.
    func peek() {
        guard phase == .idle else { return }
        six = NanoQEMUEngine.shared.isSix
        refresh()
    }

    func open() {
        if phase == .idle, six != NanoQEMUEngine.shared.isSix { message = nil }
        guard phase == .idle else { return }
        six = NanoQEMUEngine.shared.isSix
        let d = UserDefaults.standard
        restoring = true
        mode = (d.object(forKey: key + ".mode") as? Int).flatMap(Mode.init) ?? .automatic
        chooses = d.bool(forKey: key + ".chooses")
        chosen = Set(d.stringArray(forKey: key + ".chosen") ?? nano_qemu_bridge_synced_ids(media))
        restoring = false
        access = MPMediaLibrary.authorizationStatus()
        refresh()
        if waiting { follow(nil) }
        loadCatalog()
    }

    private func save() {
        guard !restoring else { return }
        let d = UserDefaults.standard
        d.set(mode.rawValue, forKey: key + ".mode")
        d.set(chooses, forKey: key + ".chooses")
        d.set(Array(chosen), forKey: key + ".chosen")
    }

    func refresh() {
        let info = nano_qemu_bridge_media_summary(media)
        tracks = info["tracks"]?.intValue ?? 0
        proxyTracks = info["proxyTracks"]?.intValue ?? 0
        waiting = info["waiting"]?.boolValue ?? false
    }

    func requestAccess() async {
        access = await withCheckedContinuation { c in
            MPMediaLibrary.requestAuthorization { @Sendable status in c.resume(returning: status) }
        }
        loadCatalog()
    }

    func importFiles(_ urls: [URL]) async {
        let before = Set(ImportedSongStore.shared.library.songs.map(\.id))
        await ImportedSongStore.shared.importFiles(urls)
        message = ImportedSongStore.shared.lastResult
        failed = false
        let added = ImportedSongStore.shared.library.songs.map(\.id).filter { !before.contains($0) }
        if chooses { chosen.formUnion(added.map { String(Self.hash($0)) }) }
        loadCatalog()
    }

    /// libHash in nano_library.inc.
    private static func hash(_ s: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        h &= 0x7fff_ffff_ffff_ffff
        return h == 0 ? 1 : h
    }

    private func files() -> ([[AnyHashable: Any]], [[AnyHashable: Any]]) {
        let store = ImportedSongStore.shared
        let songs: [[AnyHashable: Any]] = store.library.songs.compactMap { s in
            guard let url = store.fileURL(id: s.id) else { return nil }
            var d: [AnyHashable: Any] = ["key": s.id, "path": url.path, "title": s.title,
                                         "artist": s.artist, "album": s.album]
            d["albumArtist"] = s.albumArtist ?? ""
            d["genre"] = s.genre ?? ""
            d["composer"] = s.composer ?? ""
            d["year"] = s.year ?? 0
            d["track"] = s.trackNumber ?? 0
            d["disc"] = s.discNumber ?? 0
            d["rating"] = s.rating ?? 0
            d["compilation"] = s.isCompilation ?? false
            d["ms"] = Int(s.duration * 1000)
            return d
        }
        let lists: [[AnyHashable: Any]] = store.library.playlists.map { l -> [AnyHashable: Any] in
            ["key": l.id, "name": l.name, "keys": l.songIDs]
        }
        return (songs, lists)
    }

    func loadCatalog() {
        guard !restoring else { return }
        generation += 1
        let turn = generation
        loading = true
        let (files, lists) = files()
        let unknown = ft("Unknown Album")
        nano_qemu_bridge_catalog(effectiveMode.bridge, media, files, lists) { @Sendable raw, rawLists in
            func text(_ d: [String: Any], _ k: String) -> String { d[k] as? String ?? "" }
            func number(_ d: [String: Any], _ k: String) -> Int { (d[k] as? NSNumber)?.intValue ?? 0 }
            let songs = raw.map {
                Song(id: text($0, "id"), title: text($0, "title"), artist: text($0, "artist"),
                     album: text($0, "album"), owner: text($0, "owner"), albumKey: text($0, "albumKey"),
                     order: number($0, "order"), ms: number($0, "ms"), local: number($0, "local") != 0)
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            var albums: [SongSet] = []
            for (key, list) in Dictionary(grouping: songs, by: { $0.albumKey }) {
                let first = list[0]
                let name = first.album.isEmpty ? unknown : first.album
                let ids = list.sorted { $0.order < $1.order }.map { $0.id }
                albums.append(SongSet(id: key, name: name, detail: first.owner, songs: ids))
            }
            albums.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let sets = albums
            let playlists = rawLists.map {
                SongSet(id: text($0, "id"), name: text($0, "name"), detail: "", songs: $0["tracks"] as? [String] ?? [])
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            Task { @MainActor in
                let me = NanoMusicSync.shared
                guard me.generation == turn else { return }
                me.songs = songs
                me.albums = sets
                me.playlists = playlists
                me.loading = false
            }
        }
    }

    func sync() {
        guard canSync else { return }
        try? FileManager.default.createDirectory(atPath: media, withIntermediateDirectories: true)
        phase = .working
        done = 0; total = 0; stage = ft("Reading your library")
        message = nil; failed = false
        UIApplication.shared.isIdleTimerDisabled = true
        background = UIApplication.shared.beginBackgroundTask(withName: "NanoMusicSync") { [weak self] in
            Task { @MainActor in self?.endBackground() }
        }
        Task {
            await NanoQEMUEngine.shared.flushSixDisk()
            begin()
        }
    }

    private func begin() {
        let (files, lists) = files()
        let only = chooses ? songs.map(\.id).filter(chosen.contains) : nil
        nano_qemu_bridge_sync_library(effectiveMode.bridge, media, files, lists, only, { @Sendable d, t, s in
            Task { @MainActor in
                let me = NanoMusicSync.shared
                guard me.phase == .working else { return }
                me.done = d; me.total = t; me.stage = s
            }
        }, { @Sendable ok, text, info in
            let n = info.mapValues(\.intValue)
            Task { @MainActor in NanoMusicSync.shared.finished(ok, text, n) }
        })
    }

    func cancel() { nano_qemu_bridge_cancel_sync() }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    private func finished(_ ok: Bool, _ text: String, _ n: [String: Int]) {
        endBackground()
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .idle
        refresh()
        guard ok else {
            if n["cancelled"] != 1 { failed = true; message = text }
            return
        }
        var lines = [String(format: ft("Songs synced: %lld"), n["tracks"] ?? 0)]
        if let l = n["playlists"], l > 0 { lines.append(String(format: ft("Playlists synced: %lld"), l)) }
        if let d = n["duplicates"], d > 0 { lines.append(String(format: ft("Duplicates skipped: %lld"), d)) }
        if let s = n["skipped"], s > 0 { lines.append(String(format: ft("Unreadable songs skipped: %lld"), s)) }
        let result = lines.joined(separator: "\n")
        if six {
            message = result
            Task { await NanoQEMUEngine.shared.hotReloadNano6Disk(toastText: ft("Music synced to iPod")) }
        } else {
            follow(result)
        }
    }

    func remove() {
        message = nil; failed = false
        let done = ft("Music removed from iPod")
        let fail = ft("Couldn't remove music. Try again.")
        if six {
            phase = .mounting
            Task {
                let ok = await NanoQEMUEngine.shared.dropSixMusic()
                phase = .idle
                refresh()
                failed = !ok
                message = ok ? done : fail
            }
            return
        }
        guard nano_qemu_bridge_clear_media_overlay(media) else {
            failed = true; message = fail
            return
        }
        refresh()
        follow(done)
    }

    /// The iPod takes a new library once it has been left alone for a while.
    private func follow(_ result: String?) {
        phase = .mounting
        watch?.cancel()
        watch = Task {
            let start = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                refresh()
                if !waiting {
                    phase = .idle
                    message = result
                    NanoQEMUEngine.shared.showToast(tracks > 0 ? ft("Music synced to iPod") : ft("Music removed from iPod"))
                    return
                }
                if Date().timeIntervalSince(start) > 120 {
                    phase = .idle
                    failed = true
                    message = ft("iPod hasn't loaded the new music yet. End any workout or recording, then wait on the Home Screen.")
                    return
                }
            }
        }
    }
}
#endif
