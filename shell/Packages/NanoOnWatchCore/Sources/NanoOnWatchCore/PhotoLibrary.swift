import Foundation

/// A photo synced from the iPhone: a downscaled JPEG in the watch's Photos folder.
public struct SyncedPhoto: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public var date: Date
    public var fileName: String

    public init(id: String, date: Date, fileName: String) {
        self.id = id
        self.date = date
        self.fileName = fileName
    }
}

/// The nano's "Photo Database", reduced to what its Photos menu lists: All Photos,
/// Albums and Events (user guide ch. 8). Faces are not offered: PhotoKit gives
/// third-party apps no people albums (NANO6-WATCH-REAL-DATA.md).
public struct PhotoLibrary: Codable, Equatable, Sendable {
    /// Oldest first, as the nano shows them.
    public private(set) var photos: [SyncedPhoto]
    public private(set) var albums: [PhotoAlbumMetadata]

    public init(photos: [SyncedPhoto] = [], albums: [PhotoAlbumMetadata] = []) {
        self.photos = photos.sorted(by: Self.order)
        self.albums = albums
    }

    public static let empty = PhotoLibrary()

    public var isEmpty: Bool { photos.isEmpty }

    public func photo(id: String) -> SyncedPhoto? { photos.first { $0.id == id } }

    /// Idempotent on the ID; a newer file replaces the old one.
    @discardableResult
    public mutating func upsert(_ meta: PhotoMetadata, fileName: String) -> String? {
        let replaced: String?
        if let i = photos.firstIndex(where: { $0.id == meta.id }) {
            replaced = photos[i].fileName == fileName ? nil : photos[i].fileName
            photos[i] = SyncedPhoto(id: meta.id, date: meta.date, fileName: fileName)
        } else {
            replaced = nil
            photos.append(SyncedPhoto(id: meta.id, date: meta.date, fileName: fileName))
        }
        photos.sort(by: Self.order)
        return replaced
    }

    /// Returns the file to delete.
    @discardableResult
    public mutating func remove(photoID: String) -> String? {
        guard let i = photos.firstIndex(where: { $0.id == photoID }) else { return nil }
        return photos.remove(at: i).fileName
    }

    public mutating func upsert(_ album: PhotoAlbumMetadata) {
        if let i = albums.firstIndex(where: { $0.id == album.id }) {
            albums[i] = album
        } else {
            albums.append(album)
        }
    }

    public mutating func remove(albumID: String) {
        albums.removeAll { $0.id == albumID }
    }

    /// Albums in name order, each listing only photos that are on the watch.
    public var visibleAlbums: [(album: PhotoAlbumMetadata, photos: [SyncedPhoto])] {
        let byID = Dictionary(photos.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return albums
            .map { a in (a, a.photoIDs.compactMap { byID[$0] }) }
            .filter { !$0.1.isEmpty }
            .sorted { LibrarySort.precedes($0.0.name, $1.0.name) }
            .map { (album: $0.0, photos: $0.1) }
    }

    /// Events: photos grouped by the day they were taken, newest day first.
    /// (iPhoto events have no PhotoKit equivalent; a day is the closest grouping.)
    public func events(calendar: Calendar = .current) -> [(day: Date, photos: [SyncedPhoto])] {
        let groups = Dictionary(grouping: photos) { calendar.startOfDay(for: $0.date) }
        return groups.keys.sorted(by: >).map { (day: $0, photos: groups[$0]!.sorted(by: Self.order)) }
    }

    static func order(_ a: SyncedPhoto, _ b: SyncedPhoto) -> Bool {
        a.date != b.date ? a.date < b.date : a.id < b.id
    }

    public static func fileName(id: String) -> String { "\(LibraryFiles.safe(id)).jpg" }
}
