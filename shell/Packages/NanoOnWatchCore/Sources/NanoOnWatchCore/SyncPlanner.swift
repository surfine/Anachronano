import Foundation

/// What one sync does to the watch: the difference between what is on the watch
/// (its inventory) and what the user's settings ask for.
public struct SyncPlan: Equatable, Sendable {
    // Music
    public var removeTrackIDs: [String] = []
    /// Tracks whose audio file must be sent, in library order.
    public var addTracks: [TrackMetadata] = []
    /// Tracks already on the watch whose title, album… changed on the iPhone.
    public var updateTracks: [TrackMetadata] = []
    /// Artwork to send: for added tracks, and for tracks on the watch without it.
    public var sendArtwork: [String] = []
    public var upsertPlaylists: [PlaylistMetadata] = []
    public var removePlaylistIDs: [String] = []
    /// Wanted but cannot be copied (Apple Music DRM, not downloaded): shown, not sent.
    public var notTransferable: [String] = []
    /// Wanted but did not fit in the watch's free space.
    public var skippedForSpace: [String] = []
    /// The tracks the watch will hold when this plan (and the transfers already in
    /// flight) have arrived.
    public var targetTrackIDs: Set<String> = []

    // Photos
    public var removePhotoIDs: [String] = []
    public var addPhotos: [PhotoMetadata] = []
    public var upsertPhotoAlbums: [PhotoAlbumMetadata] = []
    public var removePhotoAlbumIDs: [String] = []
    public var skippedPhotosForSpace: [String] = []
    public var targetPhotoIDs: Set<String> = []

    public init() {}

    /// Nothing to change on the watch. (Items that cannot be sent are not changes.)
    public var isEmpty: Bool {
        removeTrackIDs.isEmpty && addTracks.isEmpty && updateTracks.isEmpty && sendArtwork.isEmpty
            && upsertPlaylists.isEmpty && removePlaylistIDs.isEmpty && removePhotoIDs.isEmpty
            && addPhotos.isEmpty && upsertPhotoAlbums.isEmpty && removePhotoAlbumIDs.isEmpty
    }

    /// Files this plan will queue, for progress.
    public var fileCount: Int { addTracks.count + sendArtwork.count + addPhotos.count }
}

public enum SyncPlanner {
    /// Space kept free on the watch so a sync never fills it to the last byte.
    public static let defaultReserveBytes: Int64 = 200 * 1024 * 1024

    /// The tracks the user's settings ask for, before availability and space.
    public static func wantedTrackIDs(library: PhoneLibrary, settings: MusicSyncSettings) -> Set<String> {
        switch settings.mode {
        case .manual:
            return settings.manualTrackIDs
        case .automatic:
            let sel = settings.selection
            if sel.entireLibrary { return Set(library.tracks.map(\.id)) }
            var ids = Set<String>()
            for p in library.playlists where sel.playlists.contains(p.id) { ids.formUnion(p.trackIDs) }
            for t in library.tracks
            where sel.artists.contains(t.artistKey) || sel.albums.contains(t.albumKey) || sel.genres.contains(t.genreKey) {
                ids.insert(t.id)
            }
            // A playlist may name a track the library no longer has.
            return ids.intersection(library.tracks.map(\.id))
        }
    }

    /// Plan a sync.
    /// - inFlight: `TransferItem.key`s of files already queued by an earlier,
    ///   interrupted sync. They are not queued again, and count as arriving.
    /// - detail: fills in what the iPhone reads only for songs on the watch
    ///   (lyrics), so a 30,000-song library is not read in full. Called only for
    ///   songs being added or compared.
    public static func plan(
        music library: PhoneLibrary, musicSettings: MusicSyncSettings,
        photos catalog: PhonePhotoCatalog = PhonePhotoCatalog(), photoSettings: PhotoSyncSettings = PhotoSyncSettings(),
        inventory: WatchInventory, inFlight: Set<String> = [], reserveBytes: Int64 = defaultReserveBytes,
        detail: (TrackMetadata) -> TrackMetadata = { $0 }
    ) -> SyncPlan {
        var plan = SyncPlan()
        let phone = library.byID
        let onWatch = Set(inventory.tracks.keys)
        let wanted = wantedTrackIDs(library: library, settings: musicSettings)
        let transferable = Set(library.tracks.filter { $0.availability == .transferable }.map(\.id))

        // Keep what is wanted and already there (even if it could not be sent today);
        // add what is wanted and can be sent.
        var target = wanted.intersection(onWatch).union(wanted.intersection(transferable))
        plan.notTransferable = library.tracks
            .filter { wanted.contains($0.id) && !transferable.contains($0.id) && !onWatch.contains($0.id) }
            .map(\.id)

        plan.removeTrackIDs = onWatch.subtracting(target).sorted()
        let freed = plan.removeTrackIDs.reduce(Int64(0)) { $0 + (inventory.tracks[$1]?.bytes ?? 0) }
        var available = inventory.capacity.freeBytes + freed - reserveBytes
        // Files already in flight will take their space when they land.
        for t in library.tracks where inFlight.contains(TransferItem.trackKey(t.id)) && target.contains(t.id) && !onWatch.contains(t.id) {
            available -= t.estimatedBytes
        }

        for t in library.tracks where target.contains(t.id) && !onWatch.contains(t.id) {
            if inFlight.contains(TransferItem.trackKey(t.id)) { continue }
            if t.estimatedBytes <= available {
                available -= t.estimatedBytes
                plan.addTracks.append(detail(t.metadata))
            } else {
                plan.skippedForSpace.append(t.id)
                target.remove(t.id)
            }
        }
        plan.targetTrackIDs = target

        for id in onWatch.intersection(target).sorted() {
            guard let t = phone[id], let inv = inventory.tracks[id] else { continue }
            let m = detail(t.metadata)
            if SyncDigest.track(m) != inv.digest { plan.updateTracks.append(m) }
        }

        let added = Set(plan.addTracks.map(\.id))
        for t in library.tracks where t.hasArtwork && target.contains(t.id) {
            let missingOnWatch = added.contains(t.id) || (inventory.tracks[t.id].map { !$0.hasArtwork } ?? false)
            if missingOnWatch && !inFlight.contains(TransferItem.artworkKey(t.id)) {
                plan.sendArtwork.append(t.id)
            }
        }

        // Playlists: all of them for the entire library and for manual mode, the
        // chosen ones otherwise; each lists only tracks the watch will hold.
        let chosen: [PlaylistMetadata]
        if musicSettings.mode == .automatic && !musicSettings.selection.entireLibrary {
            chosen = library.playlists.filter { musicSettings.selection.playlists.contains($0.id) }
        } else {
            chosen = library.playlists
        }
        var keepPlaylists = Set<String>()
        for p in chosen {
            let ids = p.trackIDs.filter { target.contains($0) }
            guard !ids.isEmpty else { continue }
            let filtered = PlaylistMetadata(id: p.id, name: p.name, trackIDs: ids)
            keepPlaylists.insert(p.id)
            if inventory.playlists[p.id] != SyncDigest.playlist(filtered) { plan.upsertPlaylists.append(filtered) }
        }
        plan.removePlaylistIDs = Set(inventory.playlists.keys).subtracting(keepPlaylists).sorted()

        planPhotos(&plan, catalog: catalog, settings: photoSettings, inventory: inventory,
                   inFlight: inFlight, available: available)
        return plan
    }

    /// Photos share whatever space music left.
    static func planPhotos(_ plan: inout SyncPlan, catalog: PhonePhotoCatalog, settings: PhotoSyncSettings,
                           inventory: WatchInventory, inFlight: Set<String>, available: Int64) {
        var available = available
        var wanted: [String] = []
        var seen = Set<String>()
        let known = Dictionary(catalog.photos.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if settings.enabled {
            for a in catalog.albums where settings.albumIDs.contains(a.id) {
                for id in a.photoIDs where known[id] != nil && seen.insert(id).inserted { wanted.append(id) }
            }
            for id in settings.pickedPhotoIDs where known[id] != nil && seen.insert(id).inserted { wanted.append(id) }
        }
        let onWatch = inventory.photos
        var target = Set(wanted).intersection(onWatch)
        plan.removePhotoIDs = onWatch.subtracting(Set(wanted)).sorted()
        available += Int64(plan.removePhotoIDs.count) * PhotoDownscale.estimatedBytes
        for id in wanted where !onWatch.contains(id) {
            guard let meta = known[id] else { continue }
            if inFlight.contains(TransferItem.photoKey(id)) {
                target.insert(id)
                available -= meta.estimatedBytes
                continue
            }
            if meta.estimatedBytes <= available {
                available -= meta.estimatedBytes
                plan.addPhotos.append(meta)
                target.insert(id)
            } else {
                plan.skippedPhotosForSpace.append(id)
            }
        }
        plan.targetPhotoIDs = target

        var keep = Set<String>()
        if settings.enabled {
            for a in catalog.albums where settings.albumIDs.contains(a.id) {
                let ids = a.photoIDs.filter { target.contains($0) }
                guard !ids.isEmpty else { continue }
                let filtered = PhotoAlbumMetadata(id: a.id, name: a.name, photoIDs: ids)
                keep.insert(a.id)
                if inventory.photoAlbums[a.id] != SyncDigest.album(filtered) { plan.upsertPhotoAlbums.append(filtered) }
            }
        }
        plan.removePhotoAlbumIDs = Set(inventory.photoAlbums.keys).subtracting(keep).sorted()
    }
}

public extension WatchInventory {
    /// The inventory after the watch has applied `plan` and received every file it
    /// queued. Used by the iPhone to show the result ahead of the watch's report,
    /// and by the tests as the specification the real watch side must match.
    func applying(_ plan: SyncPlan, library: PhoneLibrary, catalog: PhonePhotoCatalog = PhonePhotoCatalog()) -> WatchInventory {
        var inv = self
        let phone = library.byID
        for id in plan.removeTrackIDs {
            if let t = inv.tracks.removeValue(forKey: id) { inv.capacity.freeBytes += t.bytes; inv.capacity.musicBytes -= t.bytes }
        }
        for m in plan.addTracks {
            let bytes = phone[m.id]?.estimatedBytes ?? 0
            inv.tracks[m.id] = InventoryTrack(digest: SyncDigest.track(m), hasArtwork: false, bytes: bytes)
            inv.capacity.freeBytes -= bytes
            inv.capacity.musicBytes += bytes
        }
        for m in plan.updateTracks { inv.tracks[m.id]?.digest = SyncDigest.track(m) }
        for id in plan.sendArtwork { inv.tracks[id]?.hasArtwork = true }
        for id in plan.removePlaylistIDs { inv.playlists[id] = nil }
        for p in plan.upsertPlaylists { inv.playlists[p.id] = SyncDigest.playlist(p) }

        inv.photos.subtract(plan.removePhotoIDs)
        inv.capacity.freeBytes += Int64(plan.removePhotoIDs.count) * PhotoDownscale.estimatedBytes
        for p in plan.addPhotos {
            inv.photos.insert(p.id)
            inv.capacity.freeBytes -= p.estimatedBytes
            inv.capacity.photoBytes += p.estimatedBytes
        }
        for id in plan.removePhotoAlbumIDs { inv.photoAlbums[id] = nil }
        for a in plan.upsertPhotoAlbums { inv.photoAlbums[a.id] = SyncDigest.album(a) }
        return inv
    }
}

/// Voice memos whose transfer was cut off (the app was stopped, the watch
/// restarted) are left `.sending` with nothing in flight. At launch they go back
/// to pending and are sent again; the iPhone saves a memo once and confirms every
/// copy, so a repeat is harmless and no memo is lost or deleted early.
public enum MemoTransferReconciler {
    public static func memosToResend(sending: [String], outstandingKeys: Set<String>) -> [String] {
        sending.filter { !outstandingKeys.contains(TransferItem.memoKey($0)) }
    }
}
