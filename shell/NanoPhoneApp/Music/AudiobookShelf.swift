import AVFoundation
import CryptoKit
import Foundation
import NanoOnWatchCore

/// Audiobooks the listener imports. A book is kept in the podcast library as a show
/// that is not on the web (`PodcastSubscription.isBook`), so it has a podcast's
/// place, speed, chapters and words; its files are copies in this app.
@MainActor
enum AudiobookShelf {
    static let folder = URL.applicationSupportDirectory.appending(path: "Audiobooks", directoryHint: .isDirectory)

    /// `.m4b` is a book by its name; any other file by its genre tag.
    nonisolated static func isBook(_ url: URL) async -> Bool {
        if url.pathExtension.lowercased() == "m4b" { return true }
        guard ImportedSongLibrary.supportedExtensions.contains(url.pathExtension.lowercased()) else { return false }
        let genre = await ImportedSongStore.readAudioMetadata(url)?.genre?.lowercased() ?? ""
        return genre.contains("audiobook") || genre.contains("audio book") || genre.contains("有聲書") || genre.contains("有声书")
    }

    /// Copies the files in. Files with the same album and author are parts of one book.
    /// Returns the last book's id.
    @discardableResult
    static func add(_ urls: [URL], to model: PlayerPodcastModel = .shared) async -> String? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var last: String?
        for url in urls.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let tags = await ImportedSongStore.readAudioMetadata(url) else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            let title = tags.album.isEmpty ? tags.metadataTitle ?? name : tags.album
            let author = tags.albumArtist ?? tags.artist
            // The same book has the same id on every device, so its place can follow.
            let book = digest(title + "|" + author)
            let part = digest(book + "|" + (tags.metadataTitle ?? name) + "|\(tags.trackNumber ?? 0)|\(Int(tags.duration))")
            let file = folder.appending(path: "\(book)-\(part).\(url.pathExtension.lowercased())")
            if !FileManager.default.fileExists(atPath: file.path) {
                do { try FileManager.default.copyItem(at: url, to: file) } catch { continue }
            }
            let asset = AVURLAsset(url: file)
            let episode = PodcastEpisode(id: part, title: tags.metadataTitle ?? name, duration: tags.duration, enclosureURL: file,
                                         enclosureType: "audio/mp4", episodeNumber: tags.trackNumber, season: tags.discNumber,
                                         chapters: await chapters(of: asset))
            model.addBook(PodcastSubscription(feedURL: PodcastSubscription.bookURL(book), title: title, author: author,
                                              artworkURL: await cover(of: asset, book: book), episodes: [episode]))
            last = PodcastSubscription.bookURL(book).absoluteString
        }
        return last
    }

    static func delete(_ book: PodcastSubscription, from model: PlayerPodcastModel = .shared) {
        model.unsubscribe(book.id)
        for file in book.episodes.map(\.enclosureURL) + [book.artworkURL].compactMap({ $0 }) where file.isFileURL {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The app's folder has another path after an update.
    static func atHome(_ library: PodcastLibrary) -> PodcastLibrary {
        PodcastLibrary(subscriptions: library.subscriptions.map { sub in
            guard sub.isBook else { return sub }
            var sub = sub
            sub.artworkURL = sub.artworkURL.map { folder.appending(path: $0.lastPathComponent) }
            for i in sub.episodes.indices {
                sub.episodes[i].enclosureURL = folder.appending(path: sub.episodes[i].enclosureURL.lastPathComponent)
            }
            return sub
        })
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.lowercased().utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func chapters(of asset: AVURLAsset) async -> [PodcastChapter] {
        guard let groups = try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: Locale.preferredLanguages) else { return [] }
        var list: [PodcastChapter] = []
        for (i, group) in groups.enumerated() {
            let item = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first
            let title = try? await item?.load(.stringValue)
            list.append(PodcastChapter(start: group.timeRange.start.seconds, title: title ?? "\(i + 1)"))
        }
        return list.count > 1 ? list : []
    }

    private static func cover(of asset: AVURLAsset, book: String) async -> URL? {
        let file = folder.appending(path: "\(book).jpg")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        guard let meta = try? await asset.load(.commonMetadata),
              let item = AVMetadataItem.metadataItems(from: meta, filteredByIdentifier: .commonIdentifierArtwork).first,
              let data = try? await item.load(.dataValue), (try? data.write(to: file, options: .atomic)) != nil else { return nil }
        return file
    }
}
