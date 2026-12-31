#if CLIO_CARPLAY && os(iOS)
import CarPlay
import MediaPlayer
import NanoOnWatchCore
import UIKit

/// Covers for the car's lists. Every row gets the seeded stand-in at once, so
/// nothing jumps, and the real cover when it is ready.
@MainActor
enum ClioCarPlayCovers {
    static func standIn(seed: String, side: CGFloat) -> UIImage {
        let palette = ClioArtwork.palette(seed: seed)
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let colors = [palette.top, palette.mid, palette.bottom].map {
                UIColor(red: $0.red, green: $0.green, blue: $0.blue, alpha: 1).cgColor
            }
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: nil) {
                ctx.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: side, y: side), options: [])
            }
        }
    }

    static func seed(for content: ClioQuickplayItem.Content) -> String {
        switch content {
        case .music(let entry): ClioArtwork.seed(title: entry.title, artist: entry.artist)
        case .station(let station): station.id
        case .podcast(let feed, _, _, _): feed
        }
    }

    static func image(for content: ClioQuickplayItem.Content, side: CGFloat) async -> UIImage? {
        switch content {
        case .music(let entry): await image(for: entry, side: side)
        case .station(let station): await remote(station.logoURL, side: side)
        case .podcast(_, _, _, let artwork): await remote(artwork, side: side)
        }
    }

    static func image(for entry: MusicEntry, side: CGFloat) async -> UIImage? {
        if let url = entry.artworkURL(side: Int(side * 2)), let image = await remote(url, side: side) { return image }
        // Library covers have a musicKit:// address only the system can draw;
        // MediaPlayer hands out the picture itself.
        guard MPMediaLibrary.authorizationStatus() == .authorized else { return nil }
        let title = entry.kind == .song ? entry.album : entry.title
        guard !title.isEmpty, entry.kind == .song || entry.kind == .album else { return nil }
        let query = MPMediaQuery.albums()
        query.addFilterPredicate(MPMediaPropertyPredicate(value: title, forProperty: MPMediaItemPropertyAlbumTitle))
        return query.collections?.first?.representativeItem?.artwork?.image(at: CGSize(width: side, height: side))
    }

    static func remote(_ url: URL?, side: CGFloat) async -> UIImage? {
        guard let url, url.scheme == "https" || url.scheme == "http" else { return nil }
        guard let image = await ClioRemoteImages.shared.image(for: url)?.image else { return nil }
        // The car resizes what is too large; a square crop keeps rows even.
        let size = CGSize(width: side, height: side)
        let scale = max(side / image.size.width, side / image.size.height)
        guard scale.isFinite else { return nil }
        return UIGraphicsImageRenderer(size: size).image { _ in
            let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (side - drawn.width) / 2, y: (side - drawn.height) / 2, width: drawn.width, height: drawn.height))
        }
    }
}
#endif
