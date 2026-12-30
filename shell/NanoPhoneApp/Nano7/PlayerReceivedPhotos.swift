import CryptoKit
import Foundation
import ImageIO
import NanoOnWatchCore
import Observation
import os
#if canImport(UIKit)
import UIKit
#endif

/// Photos received through AirDrop, the share sheet or Files: copies in
/// Application Support/ReceivedPhotos, listed in `index.json` (Core
/// `ReceivedPhotoLibrary`). Photos lists them in All Photos and in one album named
/// like iOS Photos' own album for imported pictures. The user's photo library is
/// never written to, so no extra permission is asked.
@MainActor
@Observable
final class ReceivedPhotoStore {
    static let shared = ReceivedPhotoStore()
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "received-photos")

    let folder: URL
    private(set) var library = ReceivedPhotoLibrary()
    @ObservationIgnored private let cache = NSCache<NSString, ClioImage>()

    init(folder: URL = URL.applicationSupportDirectory.appending(path: ReceivedPhotoLibrary.folderName, directoryHint: .isDirectory)) {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: folder.appending(path: "index.json")),
           let lib = try? JSONDecoder().decode(ReceivedPhotoLibrary.self, from: d) {
            library = lib
            library.keep { FileManager.default.fileExists(atPath: folder.appending(path: $0.fileName).path) }
        }
    }

    /// iOS Photos' name for the album of imported pictures, in the iPhone's language.
    var albumTitle: String { AppText.receivedAlbumTitle() }

    var album: PhotoAlbumRef? { library.album(title: albumTitle) }

    /// Copies each image in (APFS clone on the same volume), deduped by content hash.
    /// Returns how many were new.
    @discardableResult
    func importFiles(_ urls: [URL]) async -> Int {
        var added = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let ext = url.pathExtension.lowercased()
            let temp = folder.appending(path: UUID().uuidString + "." + ext)
            do {
                try FileManager.default.copyItem(at: url, to: temp)
                let hash = try ImportedSongLibraryFile.sha256(temp)
                if library.contains(sha256: hash) {
                    try? FileManager.default.removeItem(at: temp)
                    continue
                }
                guard let info = Self.imageInfo(temp) else {
                    try? FileManager.default.removeItem(at: temp)
                    Self.log.error("not an image: \(url.lastPathComponent, privacy: .public)")
                    continue
                }
                let name = hash + "." + ext
                let dest = folder.appending(path: name)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: temp, to: dest)
                library.add(ReceivedPhoto(sha256: hash, fileName: name, pixelWidth: info.width, pixelHeight: info.height,
                                          created: info.taken, added: Date()))
                added += 1
            } catch {
                try? FileManager.default.removeItem(at: temp)
                Self.log.error("import failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        save()
        return added
    }

    func delete(id: String) {
        guard let p = library.photo(id: id) else { return }
        try? FileManager.default.removeItem(at: folder.appending(path: p.fileName))
        library.remove(id: id)
        save()
    }

    private func save() {
        do {
            try JSONEncoder().encode(library).write(to: folder.appending(path: "index.json"), options: .atomic)
        } catch {
            Self.log.error("save failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Pixel size (orientation applied) and EXIF capture date.
    nonisolated static func imageInfo(_ url: URL) -> (width: Int, height: Int, taken: Date?)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var w = p[kCGImagePropertyPixelWidth] as? Int, var h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        if let o = p[kCGImagePropertyOrientation] as? Int, o >= 5 { swap(&w, &h) }
        var taken: Date?
        if let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy:MM:dd HH:mm:ss"
            taken = f.date(from: s)
        }
        return (w, h, taken)
    }

    /// A downsampled image at least `width`×`height` (ImageIO thumbnail, orientation applied).
    func image(id: String, width: Int, height: Int) async -> ClioImage? {
        guard let p = library.photo(id: id) else { return nil }
        let key = "\(id)|\(width)x\(height)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let url = folder.appending(path: p.fileName)
        // Enough pixels on the long side for the request to fill (aspect fill) its box.
        let longSide = max(p.pixelWidth, p.pixelHeight), shortSide = max(1, min(p.pixelWidth, p.pixelHeight))
        let need = max(width, height) * longSide / shortSide
        let maxPixel = min(longSide, max(64, need))
        let image = await Task.detached(priority: .userInitiated) { () -> ClioImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                  ] as CFDictionary) else { return nil }
            return ClioImage.clio(cgImage: cg)
        }.value
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}
