import Foundation
import NanoOnWatchCore
import os

/// The one door for everything that arrives from outside the nano screen
/// (docs/NANO7-PHONE-SKIN.md「AirDrop 與分享：一個入口」): AirDrop and Files' "Open in
/// iPod" (document URLs), the share extension's queue in the App Group, podcast links
/// (feed / pcast / itpc schemes, Apple Podcasts and RSS URLs) and the app's own
/// `n7screen://` links from the widgets. Core `IncomingRouting` decides what each
/// item is; each nano app's existing store imports it (songs, videos, photos,
/// podcasts); then the nano opens the screen that shows it. Failures are logged and
/// otherwise silent: the nano had no screen for them.
@MainActor
final class PlayerIncoming {
    static let shared = PlayerIncoming()
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "incoming")

    private var draining = false

    /// ClioPod: takes a passed item (`.cliopass`) before the file importers see it.

    /// True when it was taken.

    var passReceiver: ((URL) -> Bool)?
    /// No cookies, no cache: a lookup or feed request carries only its URL.
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieAcceptPolicy = .never
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.httpAdditionalHeaders = ["User-Agent": ITunesPodcastSearch.userAgent]
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    /// `onOpenURL`. Returns the screen to show, or nil when nothing was imported.
    @discardableResult
    func handle(_ url: URL) async -> PlayerDeepLink? {
        if let link = PlayerDeepLink(url: url) { return link }
        if url.isFileURL { return await importFiles([url]) }
        if let link = PodcastLink.parse(url) { return await subscribe([link]) }
        Self.log.error("unhandled URL scheme \(url.scheme ?? "-", privacy: .public)")
        return nil
    }

    /// The share extension's queue (App Group `Incoming/queue.json`), when the app comes to the front.
    @discardableResult
    func drainShareQueue() async -> PlayerDeepLink? {
        guard !draining, let folder = Self.queueFolder else { return nil }
        draining = true
        defer { draining = false }
        let queue = Self.takeQueue(folder: folder)
        guard !queue.isEmpty else { return nil }
        var files: [URL] = []
        var links: [PodcastLink] = []
        for e in queue.entries {
            switch e {
            case let .file(path): files.append(folder.appending(path: path))
            case let .link(url): if let l = PodcastLink.parse(url) { links.append(l) }
            }
        }
        var destination: PlayerDeepLink?
        if !files.isEmpty { destination = await importFiles(files) }
        if !links.isEmpty, let d = await subscribe(links) { destination = d }
        // The copies in the App Group are no longer needed (each store kept its own).
        for f in files { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) }
        return destination
    }

    // MARK: Files

    /// Imports a delivery and returns the screen to show. Folders (several AirDropped
    /// items, a Live Photo package) are opened and planned together.
    func importFiles(_ urls: [URL]) async -> PlayerDeepLink? {
        var scoped: [URL] = []
        defer { for u in scoped { u.stopAccessingSecurityScopedResource() } }
        var files: [URL] = []
        for url in urls {
            if url.startAccessingSecurityScopedResource() { scoped.append(url) }
            files += Self.expand(url)
        }
        if let passReceiver {
            files.removeAll { $0.pathExtension.lowercased() == "cliopass" && passReceiver($0) }
        }
        var books: [URL] = []
        for file in files where await AudiobookShelf.isBook(file) { books.append(file) }
        files.removeAll(where: books.contains)
        let book = await AudiobookShelf.add(books)
        let plan = IncomingRouting.plan(files)
        if !plan.livePhotoMotion.isEmpty {
            Self.log.info("left out \(plan.livePhotoMotion.count) Live Photo motion file(s)")
        }
        for item in plan.items where item.kind == .unsupported {
            Self.log.error("unsupported file type .\(item.url.pathExtension, privacy: .public)")
        }
        let songs = plan.urls(.song) + plan.urls(.playlist)
        let videos = plan.urls(.video)
        let photos = plan.urls(.photo)
        let opmls = plan.urls(.podcastList)
        for url in songs {
            await ImportedSongStore.shared.receiveIncoming(url: url)
        }
        if !videos.isEmpty { await ImportedVideoStore.shared.importFiles(videos) }
        if !photos.isEmpty {
            await ReceivedPhotoStore.shared.importFiles(photos)
            PlayerPhotoLibrary.shared.mergeReceived()
        }
        for opml in opmls {
            await PlayerPodcastModel.shared.importOPML(opml)
        }
        Self.removeInboxCopies(urls)
        return book.map(PlayerDeepLink.podcast(feedID:)) ?? plan.leadingKind.flatMap(PlayerDeepLink.after(importing:))
    }

    private static func expand(_ url: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return [url] }
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                               options: [.skipsHiddenFiles])
        return (e?.allObjects as? [URL] ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.path < $1.path }
    }

    /// AirDrop and "Open in" copies land in Documents/Inbox; each store has its own copy now.
    private static func removeInboxCopies(_ urls: [URL]) {
        let inbox = URL.documentsDirectory.appending(path: "Inbox").standardizedFileURL.path
        for u in urls where u.standardizedFileURL.path.hasPrefix(inbox + "/") {
            try? FileManager.default.removeItem(at: u)
        }
    }

    // MARK: Podcast links

    /// Subscribes to each link (already subscribed = nothing to do) and returns the
    /// screen to show: the podcast's episodes for one link, else Podcasts.
    func subscribe(_ links: [PodcastLink]) async -> PlayerDeepLink? {
        var ids: [String] = []
        for link in links {
            if let id = await subscribe(link) { ids.append(id) }
        }
        guard !ids.isEmpty else { return nil }
        if ids.count == 1, PlayerPodcastModel.shared.library.subscription(ids[0]) != nil { return .podcast(feedID: ids[0]) }
        return .podcasts
    }

    private func subscribe(_ link: PodcastLink) async -> String? {
        let model = PlayerPodcastModel.shared
        do {
            switch link {
            case let .apple(showID, _):
                let (data, response) = try await session.data(for: ITunesPodcastSearch.lookup(id: showID))
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let result = try ITunesPodcastSearch.parse(data).first else {
                    Self.log.error("no feed for Apple Podcasts id \(showID, privacy: .public)")
                    return nil
                }
                if !model.isSubscribed(result) { await model.subscribe(result) }
                return result.feedURL.absoluteString
            case let .feed(url):
                if model.library.contains(feedURL: url) { return url.absoluteString }
                var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                req.httpShouldHandleCookies = false
                let (data, response) = try await session.data(for: req)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let feed = try PodcastFeedParser.parse(data)
                let feedURL = feed.newFeedURL ?? url
                let result = PodcastSearchResult.sharedFeed(feedURL, title: feed.title, author: feed.author, artworkURL: feed.imageURL)
                if !model.isSubscribed(result) { await model.subscribe(result) }
                return feedURL.absoluteString
            }
        } catch {
            Self.log.error("podcast link failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: Share extension queue (App Group)

    static var queueFolder: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: PlayerWidgetShared.appGroupID)?
            .appending(path: IncomingQueue.folderName, directoryHint: .isDirectory)
    }

    /// Reads and empties the queue under file coordination (the extension may be writing).
    private static func takeQueue(folder: URL) -> IncomingQueue {
        let file = folder.appending(path: IncomingQueue.fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return IncomingQueue() }
        var queue = IncomingQueue()
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &error) { url in
            queue = IncomingQueue.decoded(try? Data(contentsOf: url))
            try? FileManager.default.removeItem(at: url)
        }
        if let error { log.error("queue read failed: \(error.localizedDescription, privacy: .public)") }
        return queue
    }
}
