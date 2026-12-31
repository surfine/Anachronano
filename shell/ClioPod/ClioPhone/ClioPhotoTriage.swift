import NanoOnWatchCore
import Observation
import Photos
import SwiftUI

/// A mark is reversible. Only the review page can commit a deletion.
/// Favorite and album changes go to the library at once.
/// Received photos (AirDrop, Files) live in the app: they can be deleted but
/// not favorited or put in albums.
@MainActor
@Observable
final class ClioPhotoTriage {
    static let shared = ClioPhotoTriage()

    enum Step: Equatable {
        case mark(String)
        case favorite(String, was: Bool)
        case album(String, albumID: String, was: Bool)

        var photoID: String {
            switch self {
            case let .mark(id), let .favorite(id, _), let .album(id, _, _): id
            }
        }
    }

    /// Marked for deletion, in the order they were marked.
    private(set) var marked: [String]
    private(set) var undoSteps: [Step] = []
    /// Albums the user sorted into, most recent first.
    private(set) var recentAlbumIDs: [String]
    /// The page of marked photos is open, in the light of the page before it.
    var showsMarked = false
    var pageLight = (palette: ClioLightName.dawn.palette, sourceID: ClioLightName.dawn.rawValue)

    /// Written but not yet read back from the library.
    private var favoriteOverride: [String: Bool] = [:]
    private var albumOverride: [String: Bool] = [:]

    @ObservationIgnored private var markedSet: Set<String>
    @ObservationIgnored private var favoriteCache: (key: Int, ids: Set<String>) = (0, [])
    @ObservationIgnored private var albumCache: [String: (key: Int, ids: Set<String>)] = [:]
    @ObservationIgnored private let defaults = UserDefaults.standard
    private static let markedKey = "clioPhotoMarked"
    private static let recentKey = "clioPhotoRecentAlbums"

    init() {
        let saved = defaults.stringArray(forKey: Self.markedKey) ?? []
        marked = saved
        markedSet = Set(saved)
        recentAlbumIDs = defaults.stringArray(forKey: Self.recentKey) ?? []
    }

    // MARK: Reading

    func isMarked(_ id: String) -> Bool { markedSet.contains(id) }

    /// The photos still to sort: the list without the marked ones.
    func unmarked(_ refs: [PhotoAssetRef]) -> [PhotoAssetRef] {
        _ = marked
        return markedSet.isEmpty ? refs : refs.filter { !markedSet.contains($0.id) }
    }

    func canOrganize(_ id: String) -> Bool { !ReceivedPhotoLibrary.isReceived(id) }

    func isFavorite(_ id: String, in library: PlayerPhotoLibrary) -> Bool {
        if let o = favoriteOverride[id] { return o }
        guard let album = library.albums.first(where: { $0.kind == .favourites }) else { return false }
        let key = Self.key(album.assetIDs)
        if favoriteCache.key != key { favoriteCache = (key, Set(album.assetIDs)) }
        return favoriteCache.ids.contains(id)
    }

    func contains(_ id: String, album: PhotoAlbumRef) -> Bool {
        if let o = albumOverride[album.id + "|" + id] { return o }
        let key = Self.key(album.assetIDs)
        if albumCache[album.id]?.key != key { albumCache[album.id] = (key, Set(album.assetIDs)) }
        return albumCache[album.id]?.ids.contains(id) ?? false
    }

    /// Albums a photo can be sorted into: the user's own, recent first.
    func sortAlbums(in library: PlayerPhotoLibrary) -> [PhotoAlbumRef] {
        let own = library.albums.filter { $0.kind == .user && $0.id != ReceivedPhotoLibrary.albumID }
        let rank = Dictionary(recentAlbumIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return own.enumerated().sorted { a, b in
            switch (rank[a.element.id], rank[b.element.id]) {
            case let (x?, y?): x < y
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): a.offset < b.offset
            }
        }.map(\.element)
    }

    private static func key(_ ids: [String]) -> Int {
        var h = Hasher()
        h.combine(ids.count)
        h.combine(ids.first)
        h.combine(ids.last)
        return h.finalize()
    }

    // MARK: Changes

    func mark(_ id: String) {
        guard !markedSet.contains(id) else { return }
        marked.append(id)
        markedSet.insert(id)
        undoSteps.append(.mark(id))
        saveMarked()
    }

    func unmark(_ id: String) {
        guard markedSet.contains(id) else { return }
        marked.removeAll { $0 == id }
        markedSet.remove(id)
        undoSteps.removeAll { $0 == .mark(id) }
        saveMarked()
    }

    func unmarkAll() {
        marked = []
        markedSet = []
        undoSteps.removeAll { if case .mark = $0 { true } else { false } }
        saveMarked()
    }

    func toggleFavorite(_ id: String, in library: PlayerPhotoLibrary) {
        guard canOrganize(id) else { return }
        let was = isFavorite(id, in: library)
        favoriteOverride[id] = !was
        undoSteps.append(.favorite(id, was: was))
        Task { await Self.writeFavorite(id, !was) }
    }

    func toggle(_ id: String, album: PhotoAlbumRef) {
        guard canOrganize(id) else { return }
        let was = contains(id, album: album)
        albumOverride[album.id + "|" + id] = !was
        undoSteps.append(.album(id, albumID: album.id, was: was))
        bumpRecent(album.id)
        Task { await Self.writeAlbum(album.id, photo: id, add: !was) }
    }

    /// Makes a new album holding the photo. Returns false if PhotoKit refused.
    func createAlbum(_ title: String, with id: String) async -> Bool {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, canOrganize(id) else { return false }
        guard let albumID = await Self.writeNewAlbum(name, photo: id) else { return false }
        bumpRecent(albumID)
        return true
    }

    /// Reverses the last step and returns the photo it was about.
    @discardableResult
    func undo() -> String? {
        guard let step = undoSteps.popLast() else { return nil }
        switch step {
        case let .mark(id):
            marked.removeAll { $0 == id }
            markedSet.remove(id)
            saveMarked()
        case let .favorite(id, was):
            favoriteOverride[id] = was
            Task { await Self.writeFavorite(id, was) }
        case let .album(id, albumID, was):
            albumOverride[albumID + "|" + id] = was
            Task { await Self.writeAlbum(albumID, photo: id, add: was) }
        }
        return step.photoID
    }

    /// Undo covers what happened while the viewer was open.
    func endSession() { undoSteps = [] }

    /// Deletes every marked photo in one request, so iOS asks once. If the user
    /// declines, the photos stay marked. Returns true when they were deleted.
    func deleteMarked(library: PlayerPhotoLibrary) async -> Bool {
        let ids = marked
        guard !ids.isEmpty else { return true }
        let kit = ids.filter { !ReceivedPhotoLibrary.isReceived($0) }
        if !kit.isEmpty, !(await Self.writeDeletion(kit)) { return false }
        for id in ids where ReceivedPhotoLibrary.isReceived(id) {
            ReceivedPhotoStore.shared.delete(id: id)
        }
        marked.removeAll { ids.contains($0) }
        markedSet.subtract(ids)
        undoSteps.removeAll { if case .mark = $0 { true } else { false } }
        saveMarked()
        library.mergeReceived()
        return true
    }

    /// Marks that point at photos no longer in the library (deleted elsewhere).
    func prune(existing refs: [PhotoAssetRef]) {
        guard !markedSet.isEmpty else { return }
        let present = Set(refs.map(\.id))
        let gone = marked.filter { !present.contains($0) }
        guard !gone.isEmpty else { return }
        marked.removeAll { gone.contains($0) }
        markedSet.subtract(gone)
        saveMarked()
    }

    private func bumpRecent(_ albumID: String) {
        recentAlbumIDs.removeAll { $0 == albumID }
        recentAlbumIDs.insert(albumID, at: 0)
        if recentAlbumIDs.count > 20 { recentAlbumIDs.removeLast(recentAlbumIDs.count - 20) }
        defaults.set(recentAlbumIDs, forKey: Self.recentKey)
    }

    private func saveMarked() { defaults.set(marked, forKey: Self.markedKey) }

    // MARK: PhotoKit
    // PhotoKit runs change blocks on its own queue, so these must not inherit
    // main-actor isolation.

    private nonisolated static func asset(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    private nonisolated static func writeFavorite(_ id: String, _ on: Bool) async {
        guard let a = asset(id) else { return }
        try? await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest(for: a).isFavorite = on
        }
    }

    private nonisolated static func writeAlbum(_ albumID: String, photo id: String, add: Bool) async {
        guard let a = asset(id),
              let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject
        else { return }
        try? await PHPhotoLibrary.shared().performChanges {
            let r = PHAssetCollectionChangeRequest(for: c)
            if add { r?.addAssets([a] as NSArray) } else { r?.removeAssets([a] as NSArray) }
        }
    }

    private nonisolated static func writeNewAlbum(_ title: String, photo id: String) async -> String? {
        guard let a = asset(id) else { return nil }
        nonisolated(unsafe) var placeholder: String?
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let r = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                r.addAssets([a] as NSArray)
                placeholder = r.placeholderForCreatedAssetCollection.localIdentifier
            }
        } catch {
            return nil
        }
        return placeholder
    }

    private nonisolated static func writeDeletion(_ ids: [String]) async -> Bool {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        guard assets.count > 0 else { return true }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets)
            }
            return true
        } catch {
            return false
        }
    }
}
