import SwiftUI
import UIKit

/// Cover art fetched only when a screen shows it, kept in memory and on disk
/// (ticket H, "封面按需抓取並快取"). The nano lists stay text-only as on the
/// original; Now Playing and the Genius Mixes tiles use this through
/// Nano7ArtworkImage.
@MainActor
final class Nano7ArtworkCache {
    static let shared = Nano7ArtworkCache()
    private let memory = NSCache<NSString, UIImage>()
    private let directory: URL
    private var inFlight: [URL: Task<UIImage?, Never>] = [:]

    private init() {
        let base = (try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)) ?? URL.cachesDirectory
        directory = base.appending(path: "Nano7Artwork", directoryHint: .isDirectory)
        memory.countLimit = 64
    }

    func cachedImage(for url: URL) -> UIImage? {
        memory.object(forKey: url.absoluteString as NSString)
    }

    func image(for url: URL) async -> UIImage? {
        if let hit = cachedImage(for: url) { return hit }
        if let running = inFlight[url] { return await running.value }
        let folder = directory
        let name = Self.fileName(url)
        let task = Task<UIImage?, Never> {
            let file = folder.appending(path: name)
            if let data = try? Data(contentsOf: file), let image = UIImage(data: data) {
                return image
            }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                      let image = UIImage(data: data) else { return nil }
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
                return image
            } catch {
                return nil
            }
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image { memory.setObject(image, forKey: url.absoluteString as NSString) }
        return image
    }

    /// A stable file name (FNV-1a over the URL), independent of the process hash seed.
    nonisolated static func fileName(_ url: URL) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in url.absoluteString.utf8 {
            h = (h ^ UInt64(b)) &* 0x100_0000_01b3
        }
        return String(h, radix: 16) + ".img"
    }
}

/// An image loaded by Nano7ArtworkCache; the placeholder shows until the data
/// arrives (or when the URL is missing / the request fails).
struct Nano7ArtworkImage<Placeholder: View>: View {
    let url: URL?
    @ViewBuilder let placeholder: () -> Placeholder
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url else { image = nil; return }
            if let hit = Nano7ArtworkCache.shared.cachedImage(for: url) {
                image = hit
                return
            }
            image = nil
            let loaded = await Nano7ArtworkCache.shared.image(for: url)
            if !Task.isCancelled { image = loaded }
        }
    }
}
