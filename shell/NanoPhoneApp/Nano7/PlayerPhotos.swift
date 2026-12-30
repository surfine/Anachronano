import NanoOnWatchCore
import Observation
import Photos
import PhotosUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// Photos (docs/NANO7-PHONE-SKIN.md「影片、Podcast、照片：基礎層」): the iPhone photo
// library through PhotoKit, read where it is (nothing is copied). Access is asked the
// first time Photos opens; limited access shows only the photos the user picked.
// The firmware-faithful screens plug in at `Nano7PhotoRoute`.

@MainActor
@Observable
final class PlayerPhotoLibrary: NSObject, PHPhotoLibraryChangeObserver {
    static let shared = PlayerPhotoLibrary()

    private(set) var access: PhotoAccess = .notDetermined
    /// All Photos, oldest first.
    private(set) var allPhotos: [PhotoAssetRef] = []
    private(set) var albums: [PhotoAlbumRef] = []
    private(set) var loaded = false
    @ObservationIgnored private var registered = false
    @ObservationIgnored private let images = PHCachingImageManager()
    @ObservationIgnored private let cache = NSCache<NSString, ClioImage>()
    @ObservationIgnored private var assets: [String: PHAsset] = [:]
    /// The PhotoKit part of `allPhotos` / `albums`; received photos are merged in (`mergeReceived`).
    @ObservationIgnored private var kitPhotos: [PhotoAssetRef] = []
    @ObservationIgnored private var kitAlbums: [PhotoAlbumRef] = []

    override init() {
        super.init()
        access = Self.currentAccess()
        #if DEBUG
        if UserDefaults.standard.string(forKey: "nano7PhotosDemo") == "limited" { access = .limited }
        #endif
    }

    /// UI TICKET: the Photos menu (All Photos, then albums; empty = "No Photos").
    var menu: [PhotoMenuRow] { PhotoMenu.rows(allPhotos: allPhotos, albums: albums) }

    func photos(in row: PhotoMenuRow) -> [PhotoAssetRef] {
        switch row {
        case .allPhotos: return allPhotos
        case let .album(a):
            let byID = Dictionary(allPhotos.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
            return a.assetIDs.compactMap { byID[$0] }
        }
    }

    static func currentAccess() -> PhotoAccess {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: .full
        case .limited: .limited
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        default: .denied
        }
    }

    /// Asks once (the first time Photos opens), then loads.
    func open() async {
        if Self.currentAccess() == .notDetermined {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        access = Self.currentAccess()
        if access.canRead, !registered {
            PHPhotoLibrary.shared().register(self)
            registered = true
        }
        #if DEBUG
        // `-nano7SeedPhotoAlbums YES`: puts the simulator's photos into two albums
        // ("Trip", "Family") for the ticket's screenshots. Debug only, and only when
        // the albums do not exist yet.
        if UserDefaults.standard.bool(forKey: "nano7SeedPhotoAlbums") {
            await seedTestAlbums()
        }
        #endif
        await load()
    }

    #if DEBUG
    private func seedTestAlbums() async {
        guard access.canRead, !albums.contains(where: { $0.title == "Trip" || $0.title == "Family" }) else { return }
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let fetched = PHAsset.fetchAssets(with: opts)
        var all: [PHAsset] = []
        fetched.enumerateObjects { a, _, _ in all.append(a) }
        guard all.count >= 4 else { return }
        let half = all.count / 2
        let groups: [[PHAsset]] = [Array(all.prefix(half)), Array(all.dropFirst(half))]
        do {
            try await Self.performSeed(groups)
        } catch {
            // Seeding is a simulator convenience; a failure leaves the library as it is.
        }
    }

    /// PhotoKit runs the change block on its own queue, so the block must not inherit
    /// this class's main-actor isolation (Swift 6 default actor isolation).
    private nonisolated static func performSeed(_ groups: [[PHAsset]]) async throws {
        let titles = ["Trip", "Family"]
        try await PHPhotoLibrary.shared().performChanges {
            for (title, items) in zip(titles, groups) {
                let request = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                request.addAssets(items as NSArray)
            }
        }
    }
    #endif

    /// Limited access: the system picker to add photos (an iPhone-only action, outside the nano screen).
    func presentLimitedPicker() {
        #if os(iOS)
        guard access == .limited,
              let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first
        else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: root)
        #endif
    }

    func load() async {
        guard access.canRead else {
            kitPhotos = []
            kitAlbums = []
            mergeReceived()
            loaded = true
            return
        }
        #if DEBUG
        defer { applyDemoOverride() }
        #endif
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        var found: [String: PHAsset] = [:]
        var refs: [PhotoAssetRef] = []
        PHAsset.fetchAssets(with: opts).enumerateObjects { a, _, _ in
            found[a.localIdentifier] = a
            refs.append(PhotoAssetRef(id: a.localIdentifier, created: a.creationDate, pixelWidth: a.pixelWidth,
                                      pixelHeight: a.pixelHeight))
        }
        var list: [PhotoAlbumRef] = []
        func add(_ c: PHAssetCollection, kind: PhotoAlbumRef.Kind) {
            var ids: [String] = []
            PHAsset.fetchAssets(in: c, options: opts).enumerateObjects { a, _, _ in ids.append(a.localIdentifier) }
            list.append(PhotoAlbumRef(id: c.localIdentifier, title: c.localizedTitle ?? "", kind: kind, assetIDs: ids))
        }
        PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumFavorites, options: nil)
            .enumerateObjects { c, _, _ in add(c, kind: .favourites) }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            .enumerateObjects { c, _, _ in add(c, kind: .user) }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil)
            .enumerateObjects { c, _, _ in add(c, kind: .shared) }
        assets = found
        kitPhotos = refs
        kitAlbums = list
        mergeReceived()
        loaded = true
    }

    /// Photos received through AirDrop / share / Files join All Photos and get their
    /// own album (`ReceivedPhotoStore`); they show even without photo library access.
    func mergeReceived() {
        let received = ReceivedPhotoStore.shared
        allPhotos = PhotoMenu.allPhotosOrder(kitPhotos + received.library.photos.map(\.ref))
        albums = kitAlbums + [received.album].compactMap { $0 }
    }

    #if DEBUG
    /// `-nano7PhotosDemo empty|limited`: screenshots of states that need a fresh
    /// library or a system-limited selection. Debug only; the real library stays loaded.
    private func applyDemoOverride() {
        switch UserDefaults.standard.string(forKey: "nano7PhotosDemo") {
        case "empty":
            allPhotos = []
            albums = []
        case "limited":
            access = .limited
        default:
            break
        }
    }
    #endif

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            access = Self.currentAccess()
            await load()
        }
    }

    // MARK: Images

    /// A grid cell's square image. `pixelsPerUnit` = display scale x the body's canvas scale.
    func thumbnail(_ id: String, pixelsPerUnit: Double) async -> ClioImage? {
        let s = PhotoImageSizing.thumbnail(pixelsPerUnit: pixelsPerUnit)
        return await image(id, width: s.width, height: s.height, mode: .aspectFill)
    }

    /// The whole photo fitted to the canvas (portrait, or turned for a landscape photo).
    /// `zoom` asks for the pixels a zoomed-in photo needs.
    func fullScreen(_ ref: PhotoAssetRef, pixelsPerUnit: Double, landscape: Bool, zoom: Double = 1) async -> ClioImage? {
        let s = PhotoImageSizing.fullScreen(photoWidth: ref.pixelWidth, photoHeight: ref.pixelHeight,
                                            pixelsPerUnit: pixelsPerUnit, landscape: landscape, zoom: zoom)
        return await image(ref.id, width: s.width, height: s.height, mode: .aspectFit)
    }

    /// Warms the cache for the photos around the one on screen (slideshow, swipe).
    func preheat(_ refs: [PhotoAssetRef], pixelsPerUnit: Double) {
        let list = refs.compactMap { assets[$0.id] }
        guard !list.isEmpty else { return }
        let s = PhotoImageSizing.fullScreen(photoWidth: 4032, photoHeight: 3024, pixelsPerUnit: pixelsPerUnit, landscape: false)
        images.startCachingImages(for: list, targetSize: CGSize(width: s.width, height: s.width), contentMode: .aspectFit,
                                  options: Self.options)
    }

    static var options: PHImageRequestOptions {
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = true
        return o
    }

    private func image(_ id: String, width: Int, height: Int, mode: PHImageContentMode) async -> ClioImage? {
        let key = "\(id)|\(width)x\(height)|\(mode.rawValue)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        if ReceivedPhotoLibrary.isReceived(id) {
            return await ReceivedPhotoStore.shared.image(id: id, width: width, height: height)
        }
        guard let asset = assets[id] ?? PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        cache.totalCostLimit = PhotoImageSizing.cacheBudget(pixelsPerUnit: 3)
        let result: ClioImage? = await withCheckedContinuation { c in
            images.requestImage(for: asset, targetSize: CGSize(width: width, height: height), contentMode: mode,
                                options: Self.options) { @Sendable image, _ in
                c.resume(returning: image)
            }
        }
        if let result {
            #if canImport(UIKit)
            let scale = result.scale
            #else
            let scale: CGFloat = 1
            #endif
            cache.setObject(result, forKey: key, cost: PhotoImageSizing.cost(width: Int(result.size.width * scale),
                                                                             height: Int(result.size.height * scale)))
        }
        return result
    }
}
