import AVFoundation
import CryptoKit
import Foundation
import NanoOnWatchCore
import os
import UIKit

/// What the watch takes along to play without the iPhone (12-20 H13): the
/// stations pinned to Quickplay, and the newest episode of the first few shows.
/// Podcasts stream on iPhone, so the episodes are downloaded here first and then
/// go through the same watch sync as songs. watchOS moves the files in the
/// background on its own schedule; ClioPod cannot ask for "only while charging".
@MainActor
final class ClioWatchCarry {
    static let shared = ClioWatchCarry()
    private static let log = Logger(subsystem: "me.aaronlau.ClioPod", category: "watch-carry")

    /// Shows whose newest episode goes along, and how large one may be.
    static let showLimit = 3
    static let byteLimit: Int64 = 150_000_000
    static let idPrefix = "clio-ep-"

    private let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = base.appending(path: "WatchEpisodes", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var u = url
        try? u.setResourceValues(values)
        return url
    }()

    private struct Carried: Codable {
        var id: String
        var file: String
        var show: String
        var author: String
        var title: String
        var duration: TimeInterval
        var published: Date?
    }

    private var carried: [Carried] = []
    private var refreshing = false
    private static let key = "clioWatchCarry.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([Carried].self, from: data) {
            carried = saved.filter { FileManager.default.fileExists(atPath: folder.appending(path: $0.file).path) }
        }
        PhoneMusicSource.extraTracks = { [weak self] in self?.tracks() ?? [] }
        PhoneMusicSource.extraFile = { [weak self] id in self?.file(id: id) }
    }

    // MARK: Episodes

    /// The episodes as sync tracks: podcasts, grouped by show on the watch.
    private func tracks() -> [PhoneTrack] {
        carried.map { c in
            let meta = TrackMetadata(id: c.id, title: c.title, artist: c.author, albumArtist: c.author,
                                     album: c.show, genre: "Podcast", composer: "", duration: c.duration,
                                     mediaKind: .podcast, trackNumber: 0, discNumber: 0, playCount: 0,
                                     rating: 0, lastPlayed: nil, releaseDate: c.published)
            let size = (try? folder.appending(path: c.file).resourceValues(forKeys: [.fileSizeKey]).fileSize)
                .map(Int64.init) ?? PhoneTrack.estimatedBytes(duration: c.duration)
            return PhoneTrack(metadata: meta, availability: .transferable, estimatedBytes: size, hasArtwork: false)
        }
    }

    private func file(id: String) -> URL? {
        carried.first { $0.id == id }.map { folder.appending(path: $0.file) }
    }

    /// Downloads the newest unplayed audio episode of the first shows that do not
    /// have one here yet, drops the rest, and starts a watch sync when the set
    /// changed. Runs when the app comes to the front with a watch paired.
    func refresh(podcasts: PodcastLibrary, sync: PhoneSyncModel) async {
        guard !refreshing else { return }
        // The link activates just after launch.
        for _ in 0..<12 where !sync.link.activated {
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard sync.link.isPaired, sync.link.isCounterpartInstalled, !podcasts.isEmpty else { return }
        refreshing = true
        defer { refreshing = false }

        var wanted: [(PodcastSubscription, PodcastEpisode)] = []
        for show in podcasts.sorted {
            guard let episode = show.episodes
                .filter({ !$0.isVideo && show.state(of: $0.id).isUnplayed })
                .max(by: { ($0.published ?? .distantPast) < ($1.published ?? .distantPast) }),
                  (episode.enclosureLength ?? 0) <= Self.byteLimit else { continue }
            wanted.append((show, episode))
            if wanted.count == Self.showLimit { break }
        }

        var next: [Carried] = []
        for (show, episode) in wanted {
            let id = Self.idPrefix + Self.digest(show.id + "|" + episode.id)
            if let have = carried.first(where: { $0.id == id }) {
                next.append(have)
                continue
            }
            let ext = episode.enclosureURL.pathExtension.isEmpty ? "mp3" : episode.enclosureURL.pathExtension
            let name = "\(id).\(ext)"
            do {
                let (tmp, response) = try await URLSession.shared.download(from: episode.enclosureURL)
                guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else {
                    try? FileManager.default.removeItem(at: tmp)
                    continue
                }
                let size = (try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard Int64(size) <= Self.byteLimit else {
                    try? FileManager.default.removeItem(at: tmp)
                    continue
                }
                let dest = folder.appending(path: name)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
                next.append(Carried(id: id, file: name, show: show.title, author: show.author,
                                    title: episode.title, duration: episode.duration ?? 0,
                                    published: episode.published))
            } catch {
                Self.log.error("episode download failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        let keep = Set(next.map(\.file))
        for old in carried where !keep.contains(old.file) {
            try? FileManager.default.removeItem(at: folder.appending(path: old.file))
        }
        let changed = next.map(\.id) != carried.map(\.id)
        carried = next
        if let data = try? JSONEncoder().encode(carried) { UserDefaults.standard.set(data, forKey: Self.key) }
        if changed {
            Self.log.info("carrying \(next.count, privacy: .public) episodes")
            await sync.syncNow()
        }
        Task { await sendTranscripts(podcasts: podcasts, sync: sync) }
    }

    /// The episode the watch means: by its own id, or by the one it travels under.
    func episode(id: String, in library: PodcastLibrary) -> (PodcastEpisode, PodcastSubscription)? {
        for show in library.subscriptions {
            if let e = show.episodes.first(where: { $0.id == id || (id.hasPrefix(Self.idPrefix) && Self.idPrefix + Self.digest(show.id + "|" + $0.id) == id) }) {
                return (e, show)
            }
        }
        return nil
    }

    // MARK: The episodes' words

    private static let wordsKey = "clioWatchCarry.words"
    private var wording = false

    /// The episodes that went along get all their words too, so the watch has
    /// them with no iPhone near. An hour takes a minute or two of work, so it
    /// is done while the iPhone charges.
    func sendTranscripts(podcasts: PodcastLibrary, sync: PhoneSyncModel) async {
        guard !wording, sync.link.isPaired, sync.link.isCounterpartInstalled else { return }
        wording = true
        defer { wording = false }
        var sent = UserDefaults.standard.stringArray(forKey: Self.wordsKey) ?? []
        for item in carried where !sent.contains(item.id) {
            guard let (episode, show) = episode(id: item.id, in: podcasts) else { continue }
            UIDevice.current.isBatteryMonitoringEnabled = true
            // Its words so far are its end: it goes on without a rest.
            var reached = 0.0
            let job = ClioTranscriptJob(episode: episode, show: show.title, audio: file(id: item.id), place: {
                .init(position: reached, playing: true)
            }, allowed: { [.charging, .full].contains(UIDevice.current.batteryState) && !ProcessInfo.processInfo.isLowPowerModeEnabled })
            job.start()
            defer { job.stop() }
            var still = 0
            while !job.spans.reachedEnd {
                try? await Task.sleep(for: .seconds(1))
                let now = job.spans.covered(from: 0) ?? 0
                still = now > reached ? 0 : still + 1
                reached = max(reached, now)
                // Unplugged, offline or a language it cannot hear: another time.
                if Task.isCancelled || still > 45 { return }
            }
            let words = WatchRemoteTranscript(episodeID: item.id, cues: job.cues)
            for (n, part) in words.parts(bytes: 90_000).enumerated() {
                guard let data = part.packed() else { continue }
                sync.transport.sendClio("\(ClioWatchCarryKeys.transcriptPrefix)\(item.id).\(n)", data)
            }
            sent.append(item.id)
            UserDefaults.standard.set(Array(sent.suffix(20)), forKey: Self.wordsKey)
            Self.log.info("sent the words of an episode to the watch")
        }
    }

    private static func digest(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Stations

    /// The listener's stations, pinned ones first (latest wins).
    func sendPinnedStations(_ stations: [RadioStation], sync: PhoneSyncModel) {
        guard let data = try? JSONEncoder().encode(stations) else { return }
        sync.transport.sendClio(ClioWatchCarryKeys.stations, data)
    }

    /// Mirrors QuickPlay pins, recent items and Moments to the watch.
    func sendQuickplay(items: [ClioQuickplayItem], moments: [ClioMoment], sync: PhoneSyncModel) {
        var out: [ClioWatchQuickplayCarry] = items.prefix(16).map { item in
            switch item.content {
            case .music:
                ClioWatchQuickplayCarry(id: item.id, kind: .music, title: item.title, subtitle: item.subtitle, streamURL: nil)
            case let .station(station):
                ClioWatchQuickplayCarry(id: item.id, kind: .station, title: item.title, subtitle: item.subtitle, streamURL: station.streamURL)
            case .podcast:
                ClioWatchQuickplayCarry(id: item.id, kind: .podcast, title: item.title, subtitle: item.subtitle, streamURL: nil)
            }
        }
        for m in moments.prefix(12) {
            let sub = (m.pass.lyric?.isEmpty == false ? m.pass.lyric : nil) ?? m.pass.subtitle
            out.append(ClioWatchQuickplayCarry(id: m.id, kind: .moment, title: m.pass.title, subtitle: sub, streamURL: nil))
        }
        guard let data = try? JSONEncoder().encode(out) else { return }
        sync.transport.sendClio(ClioWatchCarryKeys.quickplay, data)
    }

    // MARK: Podcasts (every subscription, with episode state)

    /// Mirrors every iPhone podcast subscription (feed, title, author, cover and
    /// per-episode played / in-progress state) so the watch lists the same shows.
    func sendPodcasts(_ library: PodcastLibrary, sync: PhoneSyncModel) {
        let shows = library.sorted.map { show -> ClioWatchPodcastCarry in
            let episodes = Array(show.episodes.reversed().prefix(25)).map { ep -> ClioWatchPodcastCarry.Episode in
                let state = show.state(of: ep.id)
                let label: String
                var position: TimeInterval?
                switch state {
                case .unplayed: label = "unplayed"
                case .played: label = "played"
                case .inProgress(let t): label = "inProgress"; position = t
                }
                return ClioWatchPodcastCarry.Episode(
                    id: ep.id, title: ep.title, summary: ep.summary, published: ep.published,
                    duration: ep.duration, enclosureURL: ep.enclosureURL.absoluteString,
                    enclosureType: ep.enclosureType, imageURL: ep.imageURL?.absoluteString,
                    transcriptURLs: ep.transcriptURLs?.map(\.absoluteString),
                    state: label, position: position)
            }
            return ClioWatchPodcastCarry(feedURL: show.feedURL.absoluteString, title: show.title,
                                         author: show.author, artworkURL: show.artworkURL?.absoluteString,
                                         episodes: episodes)
        }
        guard let data = try? JSONEncoder().encode(shows) else { return }
        sync.transport.sendClio(ClioWatchCarryKeys.podcasts, data)
        Self.log.info("sent \(shows.count, privacy: .public) podcast subscriptions to the watch")
    }

    // MARK: Apple Music remote search

    func sendMusicSearch(query: String, songs: [ClioWatchMusicSearchCarry.Song], message: String?, sync: PhoneSyncModel) {
        let payload = ClioWatchMusicSearchCarry(query: query, songs: songs, message: message)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        sync.transport.sendClio(ClioWatchCarryKeys.musicSearch, data)
    }

    // MARK: Photos (albums, compressed thumbnails, previews)

    private static let photoMirrorKey = "clioWatchPhotoMirror.v1"
    /// Photos whose thumbnail the watch already holds (id|date).
    private var photoMirrored: Set<String> = {
        Set(UserDefaults.standard.stringArray(forKey: "clioWatchPhotoMirror.v1") ?? [])
    }()
    private var photoManifestDigest: Int?
    private var photoMirrorTask: Task<Void, Never>?

    /// Mirrors the iPhone's album list and up to `limit` recent photos' compressed
    /// thumbnails to the watch, then sends any thumbnail the watch does not have.
    func sendPhotoLibrary(_ library: PlayerPhotoLibrary, triage: ClioPhotoTriage, sync: PhoneSyncModel, limit: Int = 60) async {
        let albums = library.albums.map {
            ClioWatchPhotoCarry.Album(id: $0.id, title: $0.title,
                                      isFavorites: $0.kind == .favourites, photoIDs: $0.assetIDs)
        }
        let chosen = Array(library.allPhotos.suffix(max(1, limit)))
        let photos = chosen.map { ref in
            ClioWatchPhotoCarry.Photo(id: ref.id, date: ref.created,
                                      favorite: triage.isFavorite(ref.id, in: library),
                                      mirrored: photoMirrored.contains(Self.photoKey(ref)))
        }
        let manifest = ClioWatchPhotoCarry(albums: albums, photos: photos)
        let digest = (albums.map { $0.id + ":\($0.title):\($0.photoIDs.count)" }
            + photos.map { $0.id + ":\($0.favorite):\($0.mirrored)" }).joined(separator: "|").hashValue
        if digest != photoManifestDigest, let data = try? JSONEncoder().encode(manifest) {
            photoManifestDigest = digest
            sync.transport.sendClio(ClioWatchCarryKeys.photos, data)
        }
        for ref in chosen where !photoMirrored.contains(Self.photoKey(ref)) {
            guard let image = await library.thumbnail(ref.id, pixelsPerUnit: 44),
                  let jpeg = Self.jpeg(image, maxPixel: 132, maxBytes: 8_000) else { continue }
            let payload = ClioWatchPhotoThumbCarry(id: ref.id, jpeg: jpeg, full: false)
            guard let data = try? JSONEncoder().encode(payload) else { continue }
            sync.transport.sendClio(ClioWatchCarryKeys.photoThumbPrefix + ref.id, data)
            photoMirrored.insert(Self.photoKey(ref))
            UserDefaults.standard.set(Array(photoMirrored), forKey: Self.photoMirrorKey)
        }
    }

    /// A single larger preview requested by the watch (JPEG kept under 45 KB).
    func sendPhotoPreview(id: String, library: PlayerPhotoLibrary, sync: PhoneSyncModel) async {
        guard let image = await library.thumbnail(id, pixelsPerUnit: 100),
              let jpeg = Self.jpeg(image, maxPixel: 360, maxBytes: 45_000) else { return }
        let payload = ClioWatchPhotoThumbCarry(id: id, jpeg: jpeg, full: true)
        guard let data = try? JSONEncoder().encode(payload) else { return }
        sync.transport.sendClio(ClioWatchCarryKeys.photoPreview, data)
    }

    private static func photoKey(_ ref: PhotoAssetRef) -> String {
        "\(ref.id)|\(ref.created?.timeIntervalSince1970 ?? 0)"
    }

    // MARK: Videos (manifest with cover thumbnails, file transfer)

    private var videoThumbs: [String: Data] = [:]

    /// Mirrors the imported video list (id, title, duration, cover thumbnail).
    func sendVideos(_ store: ImportedVideoStore, sync: PhoneSyncModel) async {
        var out: [ClioWatchVideoCarry.Video] = []
        for video in store.videos {
            var thumb = videoThumbs[video.id]
            if thumb == nil {
                thumb = await Self.videoThumbnail(url: store.fileURL(video))
                videoThumbs[video.id] = thumb
            }
            out.append(ClioWatchVideoCarry.Video(id: video.id, title: video.title,
                                                 duration: video.duration, thumbnailJPEG: thumb))
        }
        let manifest = ClioWatchVideoCarry(videos: out)
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        sync.transport.sendClio(ClioWatchCarryKeys.videos, data)
    }

    /// Copies one imported video to the watch for standalone AVKit playback.
    @discardableResult
    func transferVideo(id: String, store: ImportedVideoStore, sync: PhoneSyncModel) -> Bool {
        guard let video = store.videos.first(where: { $0.id == id }) else { return false }
        let url = store.fileURL(video)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        sync.transport.transferClioVideo(url: url, id: id)
        return true
    }

    private static func videoThumbnail(url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        let time = CMTime(seconds: 1, preferredTimescale: 600)
        guard let cg = try? await generator.image(at: time).image else { return nil }
        return jpeg(UIImage(cgImage: cg), maxPixel: 160, maxBytes: 8_000)
    }

    /// Downsizes to at most `maxPixel` on the long side and lowers JPEG quality
    /// until the bytes fit `maxBytes`.
    static func jpeg(_ image: UIImage, maxPixel: Int, maxBytes: Int) -> Data? {
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, Double(maxPixel) / Double(max(w, h)))
        let size = CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let resized = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        var smallest: Data?
        for quality in [0.7, 0.5, 0.35, 0.25, 0.15, 0.08] as [CGFloat] {
            guard let data = resized.jpegData(compressionQuality: quality) else { continue }
            if data.count <= maxBytes { return data }
            if smallest == nil || data.count < (smallest?.count ?? .max) { smallest = data }
        }
        return smallest
    }
}
