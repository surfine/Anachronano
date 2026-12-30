import NanoOnWatchCore
import Observation
import Photos
import UIKit

/// The iPhone's photos through PhotoKit: user albums plus Favourites, and photos
/// picked one by one. Faces/people albums are not available to apps, so the
/// nano's Faces list stays empty (NANO6-WATCH-REAL-DATA.md).
@MainActor
@Observable
final class PhonePhotoSource {
    enum Access: Equatable {
        case notDetermined
        case denied
        case limited
        case authorized
    }

    private(set) var access: Access = .notDetermined
    /// Albums with their image IDs, and every photo those albums hold.
    private(set) var albumCatalog = PhonePhotoCatalog()
    let demo: Bool

    init(demo: Bool) {
        self.demo = demo
        access = demo ? .authorized : Self.currentAccess()
    }

    static func currentAccess() -> Access {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: .authorized
        case .limited: .limited
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    func requestAccess() async {
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        access = Self.currentAccess()
        await load()
    }

    func load() async {
        #if DEBUG
        if demo {
            albumCatalog = DemoData.photoCatalog()
            return
        }
        #endif
        access = Self.currentAccess()
        guard access == .authorized || access == .limited else { return }
        var albums: [PhotoAlbumMetadata] = []
        var photos: [String: PhotoMetadata] = [:]
        let images = PHFetchOptions()
        images.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        images.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        var collections: [PHAssetCollection] = []
        PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumFavorites, options: nil)
            .enumerateObjects { c, _, _ in collections.append(c) }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
            .enumerateObjects { c, _, _ in collections.append(c) }
        for c in collections {
            var ids: [String] = []
            PHAsset.fetchAssets(in: c, options: images).enumerateObjects { a, _, _ in
                ids.append(a.localIdentifier)
                photos[a.localIdentifier] = PhotoMetadata(id: a.localIdentifier, date: a.creationDate ?? .distantPast)
            }
            guard !ids.isEmpty else { continue }
            albums.append(PhotoAlbumMetadata(id: c.localIdentifier, name: c.localizedTitle ?? "", photoIDs: ids))
        }
        albumCatalog = PhonePhotoCatalog(photos: photos.values.sorted { $0.date < $1.date }, albums: albums)
    }

    /// The catalog a sync works from: the albums plus the photos picked one by one.
    func catalog(for settings: PhotoSyncSettings) -> PhonePhotoCatalog {
        var cat = albumCatalog
        let known = Set(cat.photos.map(\.id))
        let missing = settings.pickedPhotoIDs.filter { !known.contains($0) }
        guard !missing.isEmpty, !demo else { return cat }
        PHAsset.fetchAssets(withLocalIdentifiers: missing, options: nil).enumerateObjects { a, _, _ in
            cat.photos.append(PhotoMetadata(id: a.localIdentifier, date: a.creationDate ?? .distantPast))
        }
        return cat
    }

    enum RenderError: Error { case missing, noImage }

    /// The optimised copy the nano gets: long side at most 640 px, JPEG 0.8.
    func render(id: String, to url: URL) async throws -> URL {
        #if DEBUG
        if demo { return try DemoData.writePhoto(id: id, to: url) }
        #endif
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw RenderError.missing
        }
        let size = PhotoDownscale.targetPixelSize(width: asset.pixelWidth, height: asset.pixelHeight)
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true
        let image: UIImage = try await withCheckedThrowingContinuation { c in
            PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: size.width, height: size.height),
                contentMode: .aspectFit, options: options
            ) { @Sendable image, _ in
                if let image { c.resume(returning: image) } else { c.resume(throwing: RenderError.noImage) }
            }
        }
        guard let data = image.jpegData(compressionQuality: 0.8) else { throw RenderError.noImage }
        try data.write(to: url)
        return url
    }

    func thumbnail(id: String, side: CGFloat) async -> UIImage? {
        #if DEBUG
        if demo { return DemoData.photoImage(id: id) }
        #endif
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat // one callback
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { c in
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side * 3, height: side * 3),
                                                  contentMode: .aspectFill, options: options) { @Sendable image, _ in
                c.resume(returning: image)
            }
        }
    }
}
