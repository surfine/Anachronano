import Foundation
import Testing
@testable import NanoOnWatchCore

// Milestone 4: the sync plan, the protocol and both engines over a loopback
// transport. WatchConnectivity cannot transfer files in the Simulator, so this is
// where the file path is exercised before a real device.

// MARK: - Random inputs (fixed seeds, reproducible)

enum SyncGen {
    static let artists = ["The Oscillators", "Sine Ensemble", "Ångström Unit", "週波數", "4 Hertz", ""]
    static let albums = ["Waves", "Greatest Hits", "Spectrum", "調和", ""]
    static let genres = ["Electronic", "Classical", "Jazz", "Pop", ""]

    static func meta(_ id: String, _ rng: inout PropertyRNG) -> TrackMetadata {
        TrackMetadata(
            id: id, title: rng.word() + id, artist: rng.pick(artists),
            albumArtist: rng.int(0...3) == 0 ? rng.pick(artists) : "",
            album: rng.pick(albums), genre: rng.pick(genres), composer: rng.word(),
            duration: Double(rng.int(1...600)) + 0.25, mediaKind: rng.pick(MediaKind.allCases),
            trackNumber: rng.int(0...20), discNumber: rng.int(0...2), playCount: rng.int(0...50),
            rating: rng.int(0...5), lastPlayed: rng.int(0...1) == 0 ? nil : Date(timeIntervalSince1970: Double(rng.int(0...1_000_000))),
            releaseDate: rng.int(0...1) == 0 ? nil : Date(timeIntervalSince1970: Double(rng.int(0...1_000_000))),
            lyrics: rng.int(0...4) == 0 ? rng.word() : "",
            sortTitle: rng.int(0...5) == 0 ? rng.word() : nil
        )
    }

    static func library(_ rng: inout PropertyRNG, count: Int? = nil) -> PhoneLibrary {
        let n = count ?? rng.int(0...30)
        let tracks = (0..<n).map { i -> PhoneTrack in
            let avail: TrackAvailability = [.transferable, .transferable, .transferable, .protected, .notDownloaded][rng.int(0...4)]
            return PhoneTrack(metadata: meta("t\(i)", &rng), availability: avail,
                              estimatedBytes: Int64(rng.int(1...10)) * 1_000_000, hasArtwork: rng.int(0...1) == 0)
        }
        let playlists = (0..<rng.int(0...4)).map { p in
            PlaylistMetadata(id: "pl\(p)", name: rng.word() + "\(p)",
                             trackIDs: (0..<rng.int(0...8)).map { _ in n == 0 ? "gone" : (rng.int(0...9) == 0 ? "gone" : "t\(rng.int(0...(n - 1)))") })
        }
        return PhoneLibrary(tracks: tracks, playlists: playlists)
    }

    static func settings(_ rng: inout PropertyRNG, library: PhoneLibrary) -> MusicSyncSettings {
        let ids = library.tracks.map(\.id)
        if rng.int(0...2) == 0 {
            var manual = Set<String>()
            for id in ids where rng.int(0...1) == 0 { manual.insert(id) }
            if rng.int(0...1) == 0 { manual.insert("only-on-watch") }
            return MusicSyncSettings(mode: .manual, manualTrackIDs: manual)
        }
        if rng.int(0...1) == 0 { return MusicSyncSettings() }
        var sel = MusicSelection(entireLibrary: false)
        for p in library.playlists where rng.int(0...1) == 0 { sel.playlists.insert(p.id) }
        for a in library.artists where rng.int(0...2) == 0 { sel.artists.insert(a) }
        for a in library.albums where rng.int(0...2) == 0 { sel.albums.insert(a.key) }
        for g in library.genres where rng.int(0...3) == 0 { sel.genres.insert(g) }
        return MusicSyncSettings(mode: .automatic, selection: sel)
    }

    /// A watch that already holds some of the library (some with stale tags or no
    /// artwork), some tracks the iPhone no longer has, and old playlists.
    static func inventory(_ rng: inout PropertyRNG, library: PhoneLibrary, free: Int64? = nil) -> WatchInventory {
        var tracks: [String: InventoryTrack] = [:]
        for t in library.tracks where rng.int(0...2) == 0 {
            let digest = rng.int(0...3) == 0 ? "stale" : SyncDigest.track(t.metadata)
            tracks[t.id] = InventoryTrack(digest: digest, hasArtwork: rng.int(0...1) == 0, bytes: t.estimatedBytes)
        }
        for i in 0..<rng.int(0...3) {
            tracks["old\(i)"] = InventoryTrack(digest: "x", hasArtwork: false, bytes: 3_000_000)
        }
        if rng.int(0...1) == 0 { tracks["only-on-watch"] = InventoryTrack(digest: "y", hasArtwork: true, bytes: 1_000_000) }
        var playlists: [String: String] = [:]
        for p in library.playlists where rng.int(0...1) == 0 { playlists[p.id] = "stale" }
        if rng.int(0...1) == 0 { playlists["old-pl"] = "z" }
        let freeBytes = free ?? Int64(rng.int(0...400)) * 1_000_000
        return WatchInventory(tracks: tracks, playlists: playlists,
                              capacity: WatchCapacity(totalBytes: 32_000_000_000, freeBytes: freeBytes))
    }

    static func photos(_ rng: inout PropertyRNG) -> (PhonePhotoCatalog, PhotoSyncSettings) {
        let photos = (0..<rng.int(0...20)).map {
            PhotoMetadata(id: "ph\($0)/L0/001", date: Date(timeIntervalSince1970: Double(rng.int(0...10)) * 86_400 + Double($0)))
        }
        let albums = (0..<rng.int(0...3)).map { a in
            PhotoAlbumMetadata(id: "al\(a)", name: rng.word() + "\(a)",
                               photoIDs: photos.isEmpty ? [] : (0..<rng.int(0...6)).map { _ in rng.pick(photos).id })
        }
        var s = PhotoSyncSettings(enabled: rng.int(0...3) != 0)
        for a in albums where rng.int(0...1) == 0 { s.albumIDs.insert(a.id) }
        for p in photos where rng.int(0...4) == 0 { s.pickedPhotoIDs.append(p.id) }
        return (PhonePhotoCatalog(photos: photos, albums: albums), s)
    }
}

// MARK: - The plan

@Suite("Sync plan properties")
struct SyncPlanTests {
    static let seeds: [UInt64] = Array(1...300)

    @Test("Applying the plan yields the target set; planning again changes nothing", arguments: seeds)
    func convergesAndIsIdempotent(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let lib = SyncGen.library(&rng)
        let settings = SyncGen.settings(&rng, library: lib)
        let inv = SyncGen.inventory(&rng, library: lib)
        let (cat, ps) = SyncGen.photos(&rng)
        let reserve = Int64(rng.int(0...50)) * 1_000_000
        let plan = SyncPlanner.plan(music: lib, musicSettings: settings, photos: cat, photoSettings: ps,
                                    inventory: inv, reserveBytes: reserve)
        let after = inv.applying(plan, library: lib, catalog: cat)
        #expect(Set(after.tracks.keys) == plan.targetTrackIDs)
        #expect(after.photos == plan.targetPhotoIDs)
        let again = SyncPlanner.plan(music: lib, musicSettings: settings, photos: cat, photoSettings: ps,
                                     inventory: after, reserveBytes: reserve)
        #expect(again.isEmpty, "seed \(seed): \(again)")
        #expect(again.targetTrackIDs == plan.targetTrackIDs)
    }

    @Test("Only wanted, transferable tracks are added; adds and removals are disjoint", arguments: seeds)
    func addsAreSound(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let lib = SyncGen.library(&rng)
        let settings = SyncGen.settings(&rng, library: lib)
        let inv = SyncGen.inventory(&rng, library: lib)
        let plan = SyncPlanner.plan(music: lib, musicSettings: settings, inventory: inv, reserveBytes: 0)
        let wanted = SyncPlanner.wantedTrackIDs(library: lib, settings: settings)
        let added = Set(plan.addTracks.map(\.id))
        #expect(added.isDisjoint(with: plan.removeTrackIDs))
        #expect(added.isDisjoint(with: inv.tracks.keys))
        #expect(added.isSubset(of: wanted))
        for id in added { #expect(lib.track(id: id)?.availability == .transferable) }
        #expect(plan.targetTrackIDs.isSubset(of: wanted))
        #expect(Set(plan.notTransferable).isDisjoint(with: plan.targetTrackIDs))
        for id in plan.notTransferable { #expect(lib.track(id: id)?.availability != .transferable) }
        // Playlists only name tracks the watch will hold, and are never empty.
        for p in plan.upsertPlaylists {
            #expect(!p.trackIDs.isEmpty)
            #expect(Set(p.trackIDs).isSubset(of: plan.targetTrackIDs))
        }
    }

    @Test("Adds never exceed the free space (plus what removals free, minus the reserve)", arguments: seeds)
    func respectsCapacity(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let lib = SyncGen.library(&rng)
        let settings = SyncGen.settings(&rng, library: lib)
        let inv = SyncGen.inventory(&rng, library: lib)
        let reserve = Int64(rng.int(0...30)) * 1_000_000
        let plan = SyncPlanner.plan(music: lib, musicSettings: settings, inventory: inv, reserveBytes: reserve)
        let freed = plan.removeTrackIDs.reduce(Int64(0)) { $0 + (inv.tracks[$1]?.bytes ?? 0) }
        let added = plan.addTracks.reduce(Int64(0)) { $0 + (lib.track(id: $1.id)?.estimatedBytes ?? 0) }
        #expect(added <= max(0, inv.capacity.freeBytes + freed - reserve))
    }

    @Test("Automatic, entire library, room to spare: the watch mirrors the iPhone", arguments: seeds)
    func mirror(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let lib = SyncGen.library(&rng)
        let inv = SyncGen.inventory(&rng, library: lib, free: 100_000_000_000)
        let plan = SyncPlanner.plan(music: lib, musicSettings: MusicSyncSettings(), inventory: inv)
        let transferable = Set(lib.tracks.filter { $0.availability == .transferable }.map(\.id))
        let keptUnsendable = Set(inv.tracks.keys).intersection(lib.tracks.map(\.id))
        #expect(plan.targetTrackIDs == transferable.union(keptUnsendable))
        #expect(plan.skippedForSpace.isEmpty)
        // Tracks the iPhone no longer has are removed.
        for id in inv.tracks.keys where lib.track(id: id) == nil { #expect(plan.removeTrackIDs.contains(id)) }
    }

    @Test("Manual mode removes exactly what the user took off, never anything else", arguments: seeds)
    func manualRemovesOnlyUnchecked(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let lib = SyncGen.library(&rng)
        let inv = SyncGen.inventory(&rng, library: lib, free: 100_000_000_000)
        var settings = MusicSyncSettings().switching(to: .manual, inventory: inv)
        #expect(settings.manualTrackIDs == Set(inv.tracks.keys))
        // Switching alone changes no tracks.
        let first = SyncPlanner.plan(music: lib, musicSettings: settings, inventory: inv)
        #expect(first.removeTrackIDs.isEmpty)
        #expect(first.addTracks.isEmpty)
        // Take some off, put some on.
        let taken = Set(inv.tracks.keys.filter { _ in rng.int(0...2) == 0 })
        settings.manualTrackIDs.subtract(taken)
        let put = lib.tracks.filter { _ in rng.int(0...3) == 0 }.map(\.id)
        settings.manualTrackIDs.formUnion(put)
        let plan = SyncPlanner.plan(music: lib, musicSettings: settings, inventory: inv)
        #expect(Set(plan.removeTrackIDs) == taken.subtracting(put))
    }

    @Test("Transfers still in flight are not queued twice and count as arriving", arguments: seeds)
    func inFlight(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let lib = SyncGen.library(&rng)
        let settings = SyncGen.settings(&rng, library: lib)
        let inv = SyncGen.inventory(&rng, library: lib, free: 100_000_000_000)
        let first = SyncPlanner.plan(music: lib, musicSettings: settings, inventory: inv)
        let flying = Set(first.addTracks.filter { _ in rng.int(0...1) == 0 }.map { TransferItem.trackKey($0.id) })
        let second = SyncPlanner.plan(music: lib, musicSettings: settings, inventory: inv, inFlight: flying)
        #expect(Set(second.addTracks.map { TransferItem.trackKey($0.id) }).isDisjoint(with: flying))
        #expect(second.targetTrackIDs == first.targetTrackIDs)
        #expect(second.addTracks.count == first.addTracks.count - flying.count)
    }

    @Test("Switching to automatic replaces the watch's music with the selection")
    func manualToAutomatic() {
        var rng = PropertyRNG(7)
        let lib = SyncGen.library(&rng, count: 12)
        let inv = SyncGen.inventory(&rng, library: lib, free: 100_000_000_000)
        let manual = MusicSyncSettings().switching(to: .manual, inventory: inv)
        let auto = manual.switching(to: .automatic, inventory: inv)
        #expect(auto.mode == .automatic)
        let plan = SyncPlanner.plan(music: lib, musicSettings: auto, inventory: inv)
        #expect(!plan.targetTrackIDs.contains("old0"))
    }

    @Test("An empty selection empties the watch; disabled photos remove every photo")
    func emptySelection() {
        var rng = PropertyRNG(3)
        let lib = SyncGen.library(&rng, count: 10)
        var inv = SyncGen.inventory(&rng, library: lib, free: 1_000_000_000)
        inv.photos = ["a", "b"]
        inv.photoAlbums = ["al": "x"]
        let plan = SyncPlanner.plan(music: lib, musicSettings: MusicSyncSettings(selection: MusicSelection(entireLibrary: false)),
                                    photos: PhonePhotoCatalog(), photoSettings: PhotoSyncSettings(enabled: false),
                                    inventory: inv)
        #expect(Set(plan.removeTrackIDs) == Set(inv.tracks.keys))
        #expect(plan.targetTrackIDs.isEmpty)
        #expect(Set(plan.removePhotoIDs) == ["a", "b"])
        #expect(plan.removePhotoAlbumIDs == ["al"])
    }
}

// MARK: - Digests, messages, files

@Suite("Sync protocol")
struct SyncProtocolTests {
    @Test("The iPhone's digest of a track equals the watch's after import", arguments: Array(UInt64(1)...200))
    func digestAgreesAcrossSides(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let m = SyncGen.meta("d\(seed)", &rng)
        var lib = MusicLibrary.empty
        lib.upsert(m, fileName: "x.m4a", artworkFile: nil)
        // Plays and a rating on the watch do not change the digest.
        lib.recordPlay(id: m.id, at: Date(timeIntervalSince1970: 5))
        lib.setRating(id: m.id, stars: 3)
        #expect(SyncDigest.track(lib.track(id: m.id)!) == SyncDigest.track(m))
        var changed = m
        changed.title += "!"
        #expect(SyncDigest.track(changed) != SyncDigest.track(m))
    }

    @Test("Field boundaries matter to the digest")
    func digestBoundaries() {
        #expect(SyncDigest.fnv(["ab", "c"]) != SyncDigest.fnv(["a", "bc"]))
        #expect(SyncDigest.playlist(PlaylistMetadata(id: "p", name: "a", trackIDs: ["1", "2"]))
                != SyncDigest.playlist(PlaylistMetadata(id: "p", name: "a", trackIDs: ["2", "1"])))
    }

    static let messages: [SyncMessage] = [
        .requestInventory,
        .inventory(WatchInventory(tracks: ["1": InventoryTrack(digest: "d", hasArtwork: true, bytes: 9)],
                                  playlists: ["p": "q"], photos: ["ph/1"], photoAlbums: ["a": "b"],
                                  memosAwaitingTransfer: 2, capacity: WatchCapacity(totalBytes: 10, freeBytes: 4, musicBytes: 3),
                                  generatedAt: Date(timeIntervalSince1970: 100))),
        .removeTracks(["1", "2"]),
        .updateTracks([TrackMetadata(id: "1", title: "周波", duration: 3.5)]),
        .upsertPlaylists([PlaylistMetadata(id: "p", name: "n", trackIDs: ["1"])]),
        .removePlaylists(["p"]),
        .removePhotos(["ph/1"]),
        .upsertPhotoAlbums([PhotoAlbumMetadata(id: "a", name: "n", photoIDs: ["ph/1"])]),
        .removePhotoAlbums(["a"]),
        .memoReceived("m1"),
    ]

    @Test("Every message survives the dictionary round trip", arguments: messages)
    func messageRoundTrip(message: SyncMessage) throws {
        #expect(try SyncMessage(dictionary: message.dictionary()) == message)
    }

    @Test("A newer protocol is refused, other dictionaries are not mistaken for sync")
    func versioning() throws {
        let newer = try JSONSerialization.data(withJSONObject: ["v": SyncProtocol.version + 1, "message": ["requestInventory": [:]]])
        #expect(throws: SyncDecodeError.unsupportedVersion(SyncProtocol.version + 1)) {
            try SyncMessage(dictionary: [SyncProtocol.messageKey: newer])
        }
        #expect(throws: SyncDecodeError.notASyncPayload) { try SyncMessage(dictionary: ["other": 1]) }
        #expect(throws: SyncDecodeError.malformed) { try SyncMessage(dictionary: [SyncProtocol.messageKey: Data("{}".utf8)]) }
        #expect(throws: SyncDecodeError.notASyncPayload) { try TransferItem(metadata: nil) }
    }

    @Test("Transfer metadata round-trips and keys are distinct per kind")
    func transferItems() throws {
        let items: [TransferItem] = [
            .track(TrackMetadata(id: "1", title: "t", duration: 1)), .artwork(trackID: "1"),
            .photo(PhotoMetadata(id: "1", date: Date(timeIntervalSince1970: 0))),
            .voiceMemo(VoiceMemoRecord(id: "1", date: Date(timeIntervalSince1970: 0), duration: 2, tag: .idea, fileName: "f.m4a")),
            .inventory,
        ]
        for i in items { #expect(try TransferItem(metadata: i.metadata()) == i) }
        #expect(Set(items.map(\.key)).count == items.count)
        // The metadata dictionary is a property list (WCSession requires it).
        for i in items {
            #expect(PropertyListSerialization.propertyList(try i.metadata(), isValidFor: .binary))
        }
    }

    @Test("Batching keeps every entry, in order, at most maxBatch per message", arguments: [0, 1, 199, 200, 201, 999])
    func batching(count: Int) {
        let ids = (0..<count).map(String.init)
        let msgs = SyncMessage.batched(ids, SyncMessage.removeTracks)
        var all: [String] = []
        for m in msgs {
            guard case let .removeTracks(part) = m else { Issue.record("wrong case"); return }
            #expect(!part.isEmpty && part.count <= SyncProtocol.maxBatch)
            all += part
        }
        #expect(all == ids)
    }

    @Test("Photo downscale: long side at most 640, never enlarged, shape kept",
          arguments: [(4032, 3024), (3024, 4032), (640, 480), (100, 50), (1, 5000), (5000, 1), (0, 10), (641, 641)])
    func downscale(w: Int, h: Int) {
        let s = PhotoDownscale.targetPixelSize(width: w, height: h)
        if w <= 0 || h <= 0 { #expect(s.width == 0 && s.height == 0); return }
        #expect(max(s.width, s.height) <= max(PhotoDownscale.maxLongSide, 0))
        #expect(s.width <= w && s.height <= h)
        #expect(s.width >= 1 && s.height >= 1)
        if max(w, h) > 640 {
            let r0 = Double(w) / Double(h), r1 = Double(s.width) / Double(s.height)
            #expect(abs(r0 - r1) / r0 < 0.5 || min(s.width, s.height) == 1)
        }
    }

    @Test("Inventories over the context limit go as a file")
    func inventoryDelivery() throws {
        #expect(InventoryDelivery.choose(encodedBytes: 100) == .context)
        #expect(InventoryDelivery.choose(encodedBytes: InventoryDelivery.contextLimit + 1) == .file)
        var tracks: [String: InventoryTrack] = [:]
        for i in 0..<3000 { tracks["\(1_000_000_000_000 + i)"] = InventoryTrack(digest: "0123456789abcdef", hasArtwork: true, bytes: 5_000_000) }
        let big = try SyncMessage.inventory(WatchInventory(tracks: tracks, capacity: WatchCapacity(totalBytes: 1, freeBytes: 1))).dictionary()
        let bytes = (big[SyncProtocol.messageKey] as! Data).count
        #expect(InventoryDelivery.choose(encodedBytes: bytes) == .file, "3000 tracks = \(bytes) bytes")
    }

    @Test("Capacity: other = total − free − our files, never negative")
    func capacity() {
        #expect(WatchCapacity(totalBytes: 100, freeBytes: 40, musicBytes: 30, photoBytes: 10, memoBytes: 5).otherBytes == 15)
        #expect(WatchCapacity(totalBytes: 10, freeBytes: 40).otherBytes == 0)
    }
}

// MARK: - Watch photo library

@Suite("Watch photo library")
struct PhotoLibraryTests {
    @Test("Upsert is idempotent; albums show only photos on the watch; events group by day")
    func basics() {
        var lib = PhotoLibrary.empty
        let day = 86_400.0
        let a = PhotoMetadata(id: "a", date: Date(timeIntervalSince1970: day * 10 + 5))
        let b = PhotoMetadata(id: "b", date: Date(timeIntervalSince1970: day * 10 + 1))
        let c = PhotoMetadata(id: "c", date: Date(timeIntervalSince1970: day * 12))
        for p in [a, b, c, a] { lib.upsert(p, fileName: PhotoLibrary.fileName(id: p.id)) }
        #expect(lib.photos.map(\.id) == ["b", "a", "c"])
        lib.upsert(PhotoAlbumMetadata(id: "x", name: "Zoo", photoIDs: ["c", "missing", "a"]))
        lib.upsert(PhotoAlbumMetadata(id: "y", name: "Empty", photoIDs: ["missing"]))
        #expect(lib.visibleAlbums.map(\.album.id) == ["x"])
        #expect(lib.visibleAlbums[0].photos.map(\.id) == ["c", "a"])
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let events = lib.events(calendar: utc)
        #expect(events.map { $0.photos.map(\.id) } == [["c"], ["b", "a"]])
        #expect(lib.remove(photoID: "a") == "a.jpg")
        #expect(lib.remove(photoID: "a") == nil)
        #expect(PhotoLibrary.fileName(id: "ABC/L0/001") == "ABC_L0_001.jpg")
    }
}

// MARK: - Both engines over a loopback transport

/// Queues everything; `pump` delivers in order. Files are copied when queued (as
/// WatchConnectivity does), so the sender may delete its own copy at once.
@MainActor
final class LoopbackTransport: SyncTransport {
    enum Packet {
        case message(SyncMessage)
        case inventory(WatchInventory)
        case file(URL, TransferItem)
    }

    var queue: [Packet] = []
    var deliver: ((Packet) -> Void)?
    var finished: ((TransferItem, Error?) -> Void)?
    let spool: URL
    /// Every file ever queued, by key, to catch duplicates.
    var queuedCount: [String: Int] = [:]

    init(spool: URL) {
        self.spool = spool
        try? FileManager.default.createDirectory(at: spool, withIntermediateDirectories: true)
    }

    var outstandingTransferKeys: Set<String> {
        Set(queue.compactMap { if case let .file(_, item) = $0 { item.key } else { nil } })
    }

    func send(_ message: SyncMessage) {
        // Through the real dictionary encoding, as WatchConnectivity would carry it.
        let decoded = try! SyncMessage(dictionary: message.dictionary())
        queue.append(.message(decoded))
    }

    func publish(_ inventory: WatchInventory) {
        queue.removeAll { if case .inventory = $0 { true } else { false } } // latest wins
        queue.append(.inventory(inventory))
    }

    func transferFile(_ url: URL, item: TransferItem) {
        #expect(!outstandingTransferKeys.contains(item.key), "\(item.key) queued while already in flight")
        let copy = spool.appending(path: UUID().uuidString + "-" + url.lastPathComponent)
        try! FileManager.default.copyItem(at: url, to: copy)
        let decoded = try! TransferItem(metadata: item.metadata())
        queue.append(.file(copy, decoded))
        queuedCount[item.key, default: 0] += 1
    }

    /// Deliver up to `limit` packets.
    func pump(limit: Int = .max) {
        var n = 0
        while n < limit, !queue.isEmpty {
            let p = queue.removeFirst()
            deliver?(p)
            if case let .file(url, item) = p {
                try? FileManager.default.removeItem(at: url) // WCSessionFile is gone after the callback
                finished?(item, nil)
            }
            n += 1
        }
    }

    /// The system gave up on these file transfers.
    func failFiles(where predicate: (TransferItem) -> Bool) {
        var kept: [Packet] = []
        for p in queue {
            if case let .file(_, item) = p, predicate(item) {
                finished?(item, CocoaError(.fileWriteUnknown))
            } else {
                kept.append(p)
            }
        }
        queue = kept
    }

    /// The app was killed: messages already handed over still arrive (the system
    /// owns them), and so do files.
}

/// The watch app's library and memos, in memory, through the same Core rules
/// `LibraryStore` uses.
@MainActor
final class FakeWatchHost: WatchSyncHost {
    var library = MusicLibrary.empty
    var photos = PhotoLibrary.empty
    var memos = VoiceMemoState()
    let folder: URL
    var total: Int64 = 64_000_000_000
    var imports: [String: Int] = [:]

    init(folder: URL) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func bytes(_ name: String) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: folder.appending(path: name).path)[.size] as? Int64) ?? 0
    }

    func inventory() -> WatchInventory {
        WatchInventory.describing(library: library, photos: photos, memosAwaiting: memos.pendingTransfers.count,
                                  capacity: WatchCapacity(totalBytes: total, freeBytes: total / 2), fileBytes: bytes)
    }

    func move(_ url: URL, to name: String) throws {
        let dest = folder.appending(path: name)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: url, to: dest)
    }

    func importTrack(fileAt url: URL, metadata: TrackMetadata) throws {
        let name = LibraryFiles.audioFileName(id: metadata.id, sourceExtension: url.pathExtension)
        try move(url, to: name)
        let art = LibraryFiles.artworkFileName(id: metadata.id)
        library.upsert(metadata, fileName: name,
                       artworkFile: FileManager.default.fileExists(atPath: folder.appending(path: art).path) ? art : nil)
        imports[metadata.id, default: 0] += 1
    }

    func importArtwork(fileAt url: URL, trackID: String) throws {
        let name = LibraryFiles.artworkFileName(id: trackID)
        try move(url, to: name)
        if let i = library.tracks.firstIndex(where: { $0.id == trackID }) { library.tracks[i].artworkFile = name }
    }

    func updateTracks(_ metadata: [TrackMetadata]) throws {
        for m in metadata where library.track(id: m.id) != nil { library.upsert(m, fileName: nil, artworkFile: nil) }
    }

    func removeTracks(_ ids: [String]) throws {
        for id in ids { for f in library.remove(trackID: id) { try? FileManager.default.removeItem(at: folder.appending(path: f)) } }
    }

    func upsertPlaylists(_ playlists: [PlaylistMetadata]) throws { for p in playlists { library.upsert(p) } }
    func removePlaylists(_ ids: [String]) throws { for id in ids { library.remove(playlistID: id) } }

    func importPhoto(fileAt url: URL, metadata: PhotoMetadata) throws {
        let name = PhotoLibrary.fileName(id: metadata.id)
        try move(url, to: name)
        photos.upsert(metadata, fileName: name)
    }

    func removePhotos(_ ids: [String]) throws {
        for id in ids { if let f = photos.remove(photoID: id) { try? FileManager.default.removeItem(at: folder.appending(path: f)) } }
    }

    func upsertPhotoAlbums(_ albums: [PhotoAlbumMetadata]) throws { for a in albums { photos.upsert(a) } }
    func removePhotoAlbums(_ ids: [String]) throws { for id in ids { photos.remove(albumID: id) } }

    func memosAwaitingTransfer() -> [(memo: VoiceMemoRecord, file: URL)] {
        memos.pendingTransfers.map { ($0, folder.appending(path: $0.fileName!)) }
    }

    func sendingMemoIDs() -> [String] { memos.memos.filter { $0.transfer == .sending }.map(\.id) }
    func markMemoSending(id: String) { memos.markSending(id: id) }
    func memoTransferFailed(id: String) { memos.transferFailed(id: id) }

    @discardableResult
    func confirmMemoTransferred(id: String) -> Bool {
        guard let m = memos.confirmTransferred(id: id) else { return false }
        try? FileManager.default.removeItem(at: folder.appending(path: m.fileName!))
        return true
    }

    func record(id: String, at t: Double) {
        let date = Date(timeIntervalSince1970: t)
        memos.toggleRecord(id: id, date: date)
        memos.elapsed = 3
        let m = memos.stopAndSave()!
        try! Data("memo \(id)".utf8).write(to: folder.appending(path: m.fileName!))
    }
}

@MainActor
final class FakeMedia: SyncMediaSource {
    let folder: URL
    var failing: Set<String> = []
    init(folder: URL) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    func write(_ name: String) throws -> URL {
        let url = folder.appending(path: name)
        try Data(name.utf8).write(to: url)
        return url
    }
    func exportTrack(id: String) async throws -> URL {
        if failing.contains(id) { throw CocoaError(.fileReadNoPermission) }
        return try write("\(LibraryFiles.safe(id)).m4a")
    }
    func exportArtwork(trackID: String) async throws -> URL? { try write("\(LibraryFiles.safe(trackID))-art.jpg") }
    func renderPhoto(id: String) async throws -> URL {
        if failing.contains(id) { throw CocoaError(.fileReadNoPermission) }
        return try write("\(LibraryFiles.safe(id)).jpg")
    }
}

@MainActor
final class FakeInbox: MemoInbox {
    var saved: [String: VoiceMemoRecord] = [:]
    var saves = 0
    var failNext = false
    func contains(memoID: String) -> Bool { saved[memoID] != nil }
    func save(fileAt url: URL, record: VoiceMemoRecord) throws {
        if failNext { failNext = false; throw CocoaError(.fileWriteOutOfSpace) }
        _ = try Data(contentsOf: url)
        saved[record.id] = record
        saves += 1
    }
}

@MainActor
struct Rig {
    let host: FakeWatchHost
    let watch: WatchSyncEngine
    let phone: PhoneSyncEngine
    let toWatch: LoopbackTransport
    let toPhone: LoopbackTransport
    let media: FakeMedia
    let inbox: FakeInbox

    init() {
        let root = FileManager.default.temporaryDirectory.appending(path: "nano-sync-\(UUID().uuidString)")
        host = FakeWatchHost(folder: root.appending(path: "watch"))
        toWatch = LoopbackTransport(spool: root.appending(path: "spool-w"))
        toPhone = LoopbackTransport(spool: root.appending(path: "spool-p"))
        media = FakeMedia(folder: root.appending(path: "phone-media"))
        inbox = FakeInbox()
        watch = WatchSyncEngine(host: host, transport: toPhone)
        phone = PhoneSyncEngine(transport: toWatch, media: media, inbox: inbox)
        phone.reserveBytes = 0
        let (watch, phone) = (watch, phone)
        toWatch.deliver = { p in
            switch p {
            case let .message(m): watch.receive(m)
            case let .file(url, item): watch.receiveFile(url, item: item)
            case .inventory: break
            }
        }
        toWatch.finished = { _, _ in }
        toPhone.deliver = { p in
            switch p {
            case let .message(m): phone.receive(m)
            case let .inventory(inv): phone.receive(.inventory(inv))
            case let .file(url, item): phone.receiveFile(url, item: item)
            }
        }
        toPhone.finished = { item, error in watch.transferFinished(item, error: error) }
    }

    /// Run both queues until quiet.
    func settle() {
        for _ in 0..<50 where !(toWatch.queue.isEmpty && toPhone.queue.isEmpty) {
            toWatch.pump()
            toPhone.pump()
        }
    }
}

@Suite("Loopback sync (both engines, real encoding, files on disk)")
struct LoopbackSyncTests {
    @Test("A sync lands on the watch library exactly as planned; a second sync is empty",
          arguments: Array(UInt64(1)...40))
    @MainActor
    func endToEnd(seed: UInt64) async throws {
        var rng = PropertyRNG(seed)
        let rig = Rig()
        let lib = SyncGen.library(&rng)
        let settings = SyncGen.settings(&rng, library: lib)
        let (cat, ps) = SyncGen.photos(&rng)
        rig.watch.start()
        rig.settle()
        #expect(rig.phone.inventory != nil)
        let plan = try #require(await rig.phone.sync(music: lib, musicSettings: settings, photos: cat, photoSettings: ps))
        rig.settle()
        let inv = rig.host.inventory()
        #expect(Set(inv.tracks.keys) == plan.targetTrackIDs)
        #expect(inv.photos == plan.targetPhotoIDs)
        #expect(rig.phone.inventory.map { Set($0.tracks.keys) } == Set(inv.tracks.keys))
        // Every track that has artwork on the iPhone has it on the watch.
        for id in plan.targetTrackIDs where lib.track(id: id)?.hasArtwork == true {
            #expect(rig.host.library.track(id: id)?.artworkFile != nil)
        }
        // Metadata on the watch is the iPhone's.
        for id in plan.targetTrackIDs {
            #expect(SyncDigest.track(rig.host.library.track(id: id)!) == SyncDigest.track(lib.track(id: id)!.metadata))
        }
        let again = try #require(rig.phone.plan(music: lib, musicSettings: settings, photos: cat, photoSettings: ps))
        #expect(again.isEmpty)
        #expect(rig.host.imports.values.allSatisfy { $0 == 1 })
        #expect(rig.watch.lastError == nil)
    }

    @Test("An interrupted sync resumes: nothing is queued twice while in flight, failures are retried",
          arguments: Array(UInt64(1)...40))
    @MainActor
    func resumesAfterInterruption(seed: UInt64) async throws {
        var rng = PropertyRNG(seed)
        let rig = Rig()
        let lib = SyncGen.library(&rng, count: rng.int(5...25))
        let settings = MusicSyncSettings()
        rig.watch.start()
        rig.settle()
        _ = await rig.phone.sync(music: lib, musicSettings: settings, photos: PhonePhotoCatalog(), photoSettings: PhotoSyncSettings())
        // Half the queue arrives, some transfers fail, then the user syncs again
        // with the rest still in flight (LoopbackTransport.transferFile checks the
        // "never twice in flight" rule).
        rig.toWatch.pump(limit: rng.int(0...rig.toWatch.queue.count))
        rig.toWatch.failFiles { _ in rng.int(0...2) == 0 }
        rig.toPhone.pump()
        _ = await rig.phone.sync(music: lib, musicSettings: settings, photos: PhonePhotoCatalog(), photoSettings: PhotoSyncSettings())
        rig.settle()
        // Failed ones were not re-queued yet if the inventory came before; a last
        // sync after everything settled fills any gap.
        _ = await rig.phone.sync(music: lib, musicSettings: settings, photos: PhonePhotoCatalog(), photoSettings: PhotoSyncSettings())
        rig.settle()
        let transferable = Set(lib.tracks.filter { $0.availability == .transferable }.map(\.id))
        #expect(Set(rig.host.inventory().tracks.keys) == transferable)
        let final = try #require(rig.phone.plan(music: lib, musicSettings: settings, photos: PhonePhotoCatalog(), photoSettings: PhotoSyncSettings()))
        #expect(final.isEmpty)
    }

    @Test("Export failures are reported and the track is simply not on the watch")
    @MainActor
    func exportFailure() async throws {
        var rng = PropertyRNG(11)
        let rig = Rig()
        let lib = SyncGen.library(&rng, count: 10)
        let victim = try #require(lib.tracks.first { $0.availability == .transferable })
        rig.media.failing = [victim.id]
        rig.watch.start()
        rig.settle()
        _ = await rig.phone.sync(music: lib, musicSettings: MusicSyncSettings(), photos: PhonePhotoCatalog(), photoSettings: PhotoSyncSettings())
        rig.settle()
        #expect(rig.phone.exportFailures == [victim.id])
        #expect(rig.host.library.track(id: victim.id) == nil)
        rig.media.failing = []
        _ = await rig.phone.sync(music: lib, musicSettings: MusicSyncSettings(), photos: PhonePhotoCatalog(), photoSettings: PhotoSyncSettings())
        rig.settle()
        #expect(rig.host.library.track(id: victim.id) != nil)
    }
}

@Suite("Voice memos go to the iPhone and are deleted only after it confirms")
struct MemoTransferTests {
    enum Step: CaseIterable { case record, start, sync, pumpWatchSide, pumpPhoneSide, failTransfers, restart, inboxFails, strayAck }

    @Test("Random interleavings never lose a memo and end with every memo on the iPhone exactly once",
          arguments: Array(UInt64(1)...200))
    @MainActor
    func neverLost(seed: UInt64) {
        var rng = PropertyRNG(seed)
        let rig = Rig()
        var recorded: [String] = []
        for step in 0..<rng.int(5...40) {
            switch rng.pick(Step.allCases) {
            case .record:
                let id = "m\(step)"
                rig.host.record(id: id, at: Double(step))
                recorded.append(id)
            case .start: rig.watch.start()
            case .sync: rig.phone.requestInventory()
            case .pumpWatchSide: rig.toPhone.pump(limit: rng.int(0...3))
            case .pumpPhoneSide: rig.toWatch.pump(limit: rng.int(0...3))
            case .failTransfers: rig.toPhone.failFiles { _ in rng.int(0...1) == 0 }
            case .restart:
                // The watch app is relaunched: transfers it had queued are lost.
                rig.toPhone.queue.removeAll { if case .file = $0 { true } else { false } }
                rig.watch.start()
            case .inboxFails: rig.inbox.failNext = true
            case .strayAck: rig.watch.receive(.memoReceived("never-recorded-\(rng.int(0...40))"))
            }
            // Invariant: a memo is gone from the watch only if the iPhone has it.
            let onWatch = Set(rig.host.memos.memos.map(\.id))
            for id in recorded where !onWatch.contains(id) {
                #expect(rig.inbox.contains(memoID: id), "seed \(seed): \(id) deleted before the iPhone had it")
            }
        }
        // Then the devices stay connected until quiet.
        rig.inbox.failNext = false
        rig.watch.start()
        rig.phone.requestInventory()
        rig.settle()
        rig.watch.start()
        rig.phone.requestInventory()
        rig.settle()
        #expect(rig.host.memos.memos.isEmpty, "seed \(seed): left on watch \(rig.host.memos.memos.map(\.id))")
        #expect(Set(rig.inbox.saved.keys) == Set(recorded))
        #expect(rig.inbox.saves == recorded.count, "saved once each")
    }

    @Test("Memos wait for the iPhone's sync; they are not sent when recorded or at launch")
    @MainActor
    func memosWaitForSync() {
        let rig = Rig()
        rig.host.record(id: "a", at: 1)
        rig.watch.start()
        rig.settle()
        #expect(rig.inbox.saved.isEmpty)
        #expect(rig.host.memos.memos.count == 1)
        rig.phone.requestInventory()
        rig.settle()
        #expect(rig.inbox.saved.keys.sorted() == ["a"])
        #expect(rig.host.memos.memos.isEmpty)
    }

    @Test("A confirmation for a memo that is not being sent deletes nothing")
    @MainActor
    func strayConfirmation() {
        let rig = Rig()
        rig.host.record(id: "keep", at: 1)
        rig.watch.receive(.memoReceived("keep"))
        #expect(rig.host.memos.memos.map(\.id) == ["keep"])
    }

    @Test("Cut-off transfers are resent at launch; in-flight ones are left alone")
    func reconciler() {
        #expect(MemoTransferReconciler.memosToResend(sending: ["a", "b"], outstandingKeys: ["memo:a"]) == ["b"])
        #expect(MemoTransferReconciler.memosToResend(sending: [], outstandingKeys: ["memo:a"]).isEmpty)
    }
}
