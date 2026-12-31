import AVFoundation
import ImageIO
import NanoOnWatchCore
import Foundation
import SwiftUI
import UIKit
#if os(watchOS)
import WatchKit
#endif

@MainActor
public final class NanoAssetLoader {
    public static let shared = NanoAssetLoader()

    private let imageCache = NSCache<NSString, UIImage>()
    private var audioPlayer: AVAudioPlayer?

    private init() {
        imageCache.countLimit = 300
    }

    public func uiImage(named name: String) -> UIImage? {
        if let cached = imageCache.object(forKey: name as NSString) {
            return cached
        }
        guard let url = Bundle.main.url(
            forResource: name,
            withExtension: "png",
            subdirectory: "\(ReplicaAssetFolder.name(nano6: true))/Images"
        ),
              let image = UIImage(contentsOfFile: url.path)
        else {
            return nil
        }
        imageCache.setObject(image, forKey: name as NSString)
        return image
    }

    public func playSound(named filename: String, loops: Int = 0) {
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        guard let url = Bundle.main.url(
            forResource: base,
            withExtension: ext,
            subdirectory: "\(ReplicaAssetFolder.name(nano6: true))/Sounds"
        ) else { return }
        do {
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.numberOfLoops = loops
            audioPlayer?.play()
        } catch {
            // Audio playback is best-effort on simulator.
        }
    }

    public func stopSound() {
        audioPlayer?.stop()
        audioPlayer = nil
    }
}

public struct NanoImage: View {
    public let name: String
    public var contentMode: ContentMode = .fit

    public init(_ name: String, contentMode: ContentMode = .fit) {
        self.name = name
        self.contentMode = contentMode
    }

    public var body: some View {
        if let ui = NanoAssetLoader.shared.uiImage(named: name) {
            Image(uiImage: ui)
                .resizable()
                .aspectRatio(contentMode: contentMode)
        } else {
            Color.clear
        }
    }
}

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: alpha
        )
    }
}

/// Photos synced from the iPhone, decoded once. Thumbnails are decoded small with
/// ImageIO so a grid of 640-pixel photos does not hold full bitmaps.
@MainActor
final class SyncedPhotoCache {
    static let shared = SyncedPhotoCache()
    /// Application Support/NanoLibrary/Photos (LibraryStore.photosFolder).
    static let folder = URL.applicationSupportDirectory.appending(path: "NanoLibrary/Photos", directoryHint: .isDirectory)

    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 120
    }

    func image(_ photo: SyncedPhoto, thumbnail: Bool) -> UIImage? {
        let key = "\(photo.fileName)|\(thumbnail ? "t" : "f")" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let url = Self.folder.appending(path: photo.fileName)
        let image: UIImage?
        if thumbnail {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 160,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                  ] as CFDictionary) else { return nil }
            image = UIImage(cgImage: cg)
        } else {
            image = UIImage(contentsOfFile: url.path)
        }
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}

#if os(watchOS)
typealias NanoDevice = WKInterfaceDevice
#else
enum NanoDevice {
    static func current() -> UIDevice { .current }
}
#endif
