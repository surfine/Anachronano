import AVFoundation
import CryptoKit
import Foundation
import MediaPlayer
import MusicKit
import NanoOnWatchCore
import Observation
import os
import QuartzCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// Videos (docs/NANO7-PHONE-SKIN.md「影片、Podcast、照片：基礎層」): videos imported from
// Files, sorted by their iTunes media kind like the original's Videos menu, plus the
// device account's Apple Music music videos. This file is the foundation; the
// firmware-faithful screens come in the UI ticket and plug in at `Nano7VideoRoute`.

// MARK: - Imported videos

/// Copies in Application Support/ImportedVideos, listed in `index.json`; resume points
/// in `resume.json`; Settings › Video › Start Playing in UserDefaults.
@MainActor
@Observable
final class ImportedVideoStore {
    static let shared = ImportedVideoStore()
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "imported-videos")
    static let startPlayingKey = PlayerPreferences.key("video.startPlaying", generation: 7)

    let folder: URL
    private(set) var videos: [ImportedVideo] = []
    private(set) var resume = ResumePoints()
    private(set) var lastResult: String?
    var startPlaying: VideoStartPlaying {
        didSet { UserDefaults.standard.set(startPlaying.rawValue, forKey: Self.startPlayingKey) }
    }

    /// UI TICKET: the Videos menu and its lists read this (`categories`, `movies`, `shows`, `musicVideoArtists`).
    var index: VideoLibraryIndex { VideoLibraryIndex(videos) }

    init(folder: URL = URL.applicationSupportDirectory.appending(path: "ImportedVideos", directoryHint: .isDirectory)) {
        self.folder = folder
        // Inferred default: the firmware string table has no default; iPods resumed films.
        startPlaying = UserDefaults.standard.string(forKey: Self.startPlayingKey).flatMap(VideoStartPlaying.init) ?? .whereLeftOff
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dec = JSONDecoder()
        if let d = try? Data(contentsOf: folder.appending(path: "index.json")), let v = try? dec.decode([ImportedVideo].self, from: d) {
            videos = v.filter { FileManager.default.fileExists(atPath: folder.appending(path: $0.fileName).path) }
        }
        if let d = try? Data(contentsOf: folder.appending(path: "resume.json")), let r = try? dec.decode(ResumePoints.self, from: d) {
            resume = r
        }
    }

    func fileURL(_ v: ImportedVideo) -> URL { folder.appending(path: v.fileName) }

    /// mp4, m4v and mov from the Files app. Kind from the file's `stik`/`tvsh` tags.
    func importFiles(_ urls: [URL]) async {
        var added = 0, duplicates = 0, refused = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let ext = url.pathExtension.lowercased()
            guard ["mp4", "m4v", "mov"].contains(ext) else { refused += 1; continue }
            let temp = folder.appending(path: UUID().uuidString + "." + ext)
            do {
                // FileManager clones on APFS: no second copy of the bytes on the same volume.
                try FileManager.default.copyItem(at: url, to: temp)
                let hash = try ImportedSongLibraryFile.sha256(temp)
                let name = hash + "." + ext
                if videos.contains(where: { $0.id == "video:" + hash }) {
                    duplicates += 1
                    try? FileManager.default.removeItem(at: temp)
                    continue
                }
                let dest = folder.appending(path: name)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: temp, to: dest)
                let meta = try Self.readTags(dest)
                let asset = AVURLAsset(url: dest)
                guard (try? await asset.loadTracks(withMediaType: .video))?.isEmpty == false else {
                    refused += 1
                    try? FileManager.default.removeItem(at: dest)
                    continue
                }
                let d = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
                guard let v = ImportedVideo.make(sha256: hash, fileName: name, original: url.lastPathComponent, metadata: meta,
                                                 duration: d.isFinite ? d : 0, added: Date()) else {
                    refused += 1
                    try? FileManager.default.removeItem(at: dest)
                    continue
                }
                videos.append(v)
                added += 1
            } catch {
                refused += 1
                try? FileManager.default.removeItem(at: temp)
                Self.log.error("import failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        save()
        var parts = ["已匯入 \(added) 部影片"]
        if duplicates > 0 { parts.append("\(duplicates) 部已在資料庫") }
        if refused > 0 { parts.append("\(refused) 個檔案無法匯入（不是 mp4、m4v、mov 影片）") }
        lastResult = parts.joined(separator: "，") + "。"
    }

    /// The file's iTunes atoms, read box by box (`moov` may be at the end of a large file).
    nonisolated static func readTags(_ url: URL) throws -> MP4Metadata {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        let size = try h.seekToEnd()
        return try MP4MetadataReader.read(fileSize: size) { off, n in
            try h.seek(toOffset: off)
            return [UInt8](try h.read(upToCount: n) ?? Data())
        }
    }

    func delete(_ v: ImportedVideo) {
        videos.removeAll { $0.id == v.id }
        resume.forget(id: v.id)
        try? FileManager.default.removeItem(at: fileURL(v))
        save()
    }

    func recordPosition(id: String, position: TimeInterval, duration: TimeInterval) {
        resume.record(id: id, position: position, duration: duration)
        save()
    }

    private func save() {
        let enc = JSONEncoder()
        try? enc.encode(videos).write(to: folder.appending(path: "index.json"), options: .atomic)
        try? enc.encode(resume).write(to: folder.appending(path: "resume.json"), options: .atomic)
    }
}

// MARK: - Apple Music music videos

/// The device account's music videos (MusicKit `MusicLibraryRequest<MusicVideo>`).
///
/// Playing them in the app is not possible with public API: in the iOS 27.2 SDK
/// `MusicVideo` does not conform to `PlayableMusicItem`, so neither
/// `ApplicationMusicPlayer` nor `SystemMusicPlayer` can queue one, and MusicKit has no
/// video surface; Apple's answer on the developer forums (thread 694775) is that
/// playing music videos with MusicKit is not possible. The only public route is
/// `MPMusicPlayerController.systemMusicPlayer.openToPlay(_:)`, which switches to the
/// Music app. `play(_:)` does that; `previewURL(_:)` gives the 30-second HLS preview
/// that can play inside the nano canvas. When Apple adds playback, replace `play`.
@MainActor
@Observable
final class AppleMusicVideoSource {
    struct Item: Identifiable, Hashable {
        var id: String
        var title: String
        var artist: String
        var duration: TimeInterval?
        var previewURL: URL?
        fileprivate var playParameters: PlayParameters?
    }

    enum Access: Equatable { case unknown, unavailable, ready }

    private(set) var items: [Item] = []
    private(set) var access: Access = .unknown
    private(set) var lastError: String?

    func load() async {
        guard MusicAuthorization.currentStatus == .authorized else {
            access = .unavailable
            return
        }
        do {
            var request = MusicLibraryRequest<MusicVideo>()
            request.sort(by: \.artistName, ascending: true)
            let response = try await request.response()
            items = response.items.map {
                Item(id: $0.id.rawValue, title: $0.title, artist: $0.artistName, duration: $0.duration,
                     previewURL: $0.previewAssets?.first?.hlsURL ?? $0.previewAssets?.first?.url,
                     playParameters: $0.playParameters)
            }
            access = .ready
        } catch {
            lastError = error.localizedDescription
            access = .unavailable
        }
    }

    #if DEBUG
    /// `-nano7DemoAppleMusicVideos YES`: stand-in items for screenshots (the Simulator has
    /// no Music library); the previews play the imported test videos in the nano player.
    func debugInject(videoURLs: [URL]) {
        guard !videoURLs.isEmpty else { return }
        let second = videoURLs[min(1, videoURLs.count - 1)]
        items = [
            Item(id: "demo:1", title: "Neon Sky", artist: "Luna Park", duration: 30, previewURL: videoURLs[0], playParameters: nil),
            Item(id: "demo:2", title: "Paper Moon", artist: "Luna Park", duration: 30, previewURL: second, playParameters: nil),
            Item(id: "demo:3", title: "Sunrise", artist: "The Rivers", duration: 30, previewURL: nil, playParameters: nil),
        ]
        access = .ready
    }
    #endif

    /// Hands the video to the Music app (the only public way to play the full video).
    func play(_ item: Item) {
        #if os(iOS)
        guard let p = item.playParameters,
              let data = try? JSONEncoder().encode(p),
              let mp = try? JSONDecoder().decode(MPMusicPlayerPlayParameters.self, from: data) else {
            lastError = "這部音樂錄影帶沒有播放參數"
            return
        }
        MPMusicPlayerController.systemMusicPlayer.openToPlay(MPMusicPlayerPlayParametersQueueDescriptor(playParametersQueue: [mp]))
        #endif
    }
}

// MARK: - Player

/// One video at a time in AVPlayer, on the nano canvas. It plays landscape, as on the
/// device (user guide 2015 p.26: the player is a landscape frame), so the screen turns
/// the picture 90° inside the portrait canvas (`PlayerVideoSurface`).
@MainActor
@Observable
final class PlayerVideoPlayer {
    struct Current: Equatable {
        var id: String
        var title: String
        var subtitle: String
    }

    let player = AVPlayer()
    private(set) var current: Current?
    private(set) var nowPlaying: NowPlayingInfo?
    private(set) var isFinished = false
    /// The current file's chapters (empty when it has none): only then do the chapter
    /// button (0x0dad0d02) and the chapter list appear.
    private(set) var chapters: [VideoChapter] = []
    /// The item is not ready to play yet: "Loading…" (0x0dad0d09) over the picture.
    private(set) var isLoading = false
    /// The Apple Music preview playing in the nano screen (nil for imported videos);
    /// its full version can only play in the Music app.
    private(set) var appleMusicItem: AppleMusicVideoSource.Item?
    /// The list the video was started from, for ⏮ within the first 5 s and ⏭.
    private var list: [ImportedVideo] = []
    private var index = 0
    /// The last ⏮ tap: its time and the chapter before the one it left (guide p.28:
    /// "tap ⏮ twice" goes to the previous chapter).
    @ObservationIgnored private var lastBackward: (time: CFTimeInterval, previousChapter: TimeInterval?)?
    @ObservationIgnored private var chapterTask: Task<Void, Never>?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var lastSaved: TimeInterval = 0
    let store: ImportedVideoStore

    init(store: ImportedVideoStore = .shared) {
        self.store = store
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 2), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    var hasPrevious: Bool { index > 0 }

    func play(_ videos: [ImportedVideo], at i: Int) {
        guard videos.indices.contains(i) else { return }
        list = videos
        index = i
        start(position: store.resume.startPosition(id: videos[i].id, setting: store.startPlaying))
    }

    /// The 30-second Apple Music preview (see `AppleMusicVideoSource`).
    func playPreview(_ item: AppleMusicVideoSource.Item) {
        guard let url = item.previewURL else { return }
        savePosition()
        list = []
        index = 0
        chapters = []
        lastBackward = nil
        appleMusicItem = item
        current = Current(id: "am:" + item.id, title: item.title, subtitle: item.artist)
        load(AVPlayerItem(url: url), position: 0)
    }

    private func start(position: TimeInterval) {
        guard list.indices.contains(index) else { return }
        let v = list[index]
        appleMusicItem = nil
        lastBackward = nil
        current = Current(id: v.id, title: v.title, subtitle: v.kind == .tvShow ? v.showName : v.artist)
        let url = store.fileURL(v)
        loadChapters(url: url, id: v.id)
        load(AVPlayerItem(url: url), position: position)
    }

    /// Reads the file's chapter track (the MP4 chapter metadata AVFoundation exposes).
    /// A file without one leaves `chapters` empty, which hides the chapter button.
    private func loadChapters(url: URL, id: String) {
        chapterTask?.cancel()
        chapters = []
        chapterTask = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            let languages = Array(Locale.preferredLanguages.prefix(2)) + ["en"]
            var groups = (try? await asset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: languages)) ?? []
            // The preferred-language lookup returns nothing when the chapter track's language
            // is undetermined (ffmpeg writes "und"), so fall back to whatever locale the
            // asset declares (e.g. an English-titled track without a language tag).
            if groups.isEmpty {
                let locales = (try? await asset.load(.availableChapterLocales)) ?? []
                for locale in locales {
                    let g = (try? await asset.loadChapterMetadataGroups(withTitleLocale: locale,
                                                                        containingItemsWithCommonKeys: [.commonKeyTitle, .commonKeyDescription])) ?? []
                    if !g.isEmpty { groups = g; break }
                }
            }
            guard !Task.isCancelled else { return }
            var list: [VideoChapter] = []
            for (i, g) in groups.enumerated() {
                let s = CMTimeGetSeconds(g.timeRange.start)
                guard s.isFinite else { continue }
                let title = g.items.compactMap { item -> String? in
                    guard item.commonKey == .commonKeyTitle || item.commonKey == .commonKeyDescription else { return nil }
                    return item.stringValue
                }.first { !$0.isEmpty }
                list.append(VideoChapter(title: title ?? String(format: AppText.videoChapterTitle(i + 1), i + 1),
                                         start: max(0, s)))
            }
            guard let self, self.current?.id == id else { return }
            self.chapters = list.sorted { $0.start < $1.start }
        }
    }

    private func load(_ item: AVPlayerItem, position: TimeInterval) {
        PlayerAudioSession.activateForPlayback()
        isFinished = false
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item,
                                                             queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.ended() }
        }
        player.replaceCurrentItem(with: item)
        if position > 0 { player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
        player.play()
        tick()
    }

    private func ended() {
        savePosition()
        // Inferred: the next video of the list plays, as the next song does.
        if index + 1 < list.count {
            index += 1
            start(position: 0)
        } else {
            isFinished = true
            tick()
        }
    }

    var elapsed: TimeInterval {
        let t = CMTimeGetSeconds(player.currentTime())
        return t.isFinite ? t : 0
    }

    private var duration: TimeInterval {
        let d = player.currentItem.map { CMTimeGetSeconds($0.duration) } ?? 0
        return d.isFinite ? d : 0
    }

    private func tick() {
        guard let c = current, let item = player.currentItem else { nowPlaying = nil; isLoading = false; return }
        isLoading = item.status == .unknown || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        nowPlaying = NowPlayingInfo(title: c.title, artist: c.subtitle, duration: duration, elapsed: elapsed,
                                    isPlaying: player.rate > 0)
        if elapsed - lastSaved >= 10 || elapsed < lastSaved { savePosition() }
    }

    func savePosition() {
        guard let c = current, c.id.hasPrefix("video:") else { return }
        lastSaved = elapsed
        store.recordPosition(id: c.id, position: elapsed, duration: duration)
    }

    func resume() {
        guard player.currentItem != nil else { return }
        PlayerAudioSession.activateForPlayback()
        if isFinished { player.seek(to: .zero); isFinished = false }
        player.play()
        tick()
    }

    func pause() {
        player.pause()
        savePosition()
        tick()
    }

    func seek(to t: TimeInterval) {
        let target = max(0, t)
        // Seeking away from the end clears the ended state, so ▶ resumes from the new
        // position instead of restarting at 0 (resume() only rewinds when still finished).
        if isFinished, target < duration { isFinished = false }
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        tick()
    }

    /// ⏭: the next chapter of a file that has them (guide p.28), otherwise the next
    /// video or the end.
    func skipForward() {
        if let next = VideoChapters.nextStart(after: elapsed, in: chapters) {
            lastBackward = nil
            seek(to: next)
            return
        }
        if index + 1 < list.count {
            savePosition()
            index += 1
            start(position: 0)
        } else {
            seek(to: duration)
        }
    }

    /// ⏮ (p.26–28): restart, or the previous video within the first 5 s (Core
    /// `VideoPreviousButton`); a second tap within the double-tap window goes to the
    /// previous chapter of a file with chapters.
    func skipBackward() {
        let now = CACurrentMediaTime()
        if let last = lastBackward, now - last.time <= VideoPreviousButton.doubleTapWindow,
           let target = last.previousChapter {
            lastBackward = nil
            seek(to: target)
            return
        }
        let t = elapsed
        let previousChapter = VideoChapters.previousStart(before: t, in: chapters)
        switch VideoPreviousButton.action(elapsed: t, hasPrevious: hasPrevious) {
        case .restart:
            lastBackward = (now, previousChapter)
            seek(to: 0)
        case .previous:
            lastBackward = nil
            savePosition()
            index -= 1
            start(position: 0)
        }
    }

    /// Done (0x0dad0cb8): back to the list, the position kept.
    func stop() {
        savePosition()
        chapterTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        nowPlaying = nil
        chapters = []
        isLoading = false
        appleMusicItem = nil
        lastBackward = nil
    }

    /// Apple QA1749: the AVPlayer survives as an object but its item is dead; reload paused.
    func rebuildAfterMediaReset() {
        guard current != nil, list.indices.contains(index) else { return }
        let t = elapsed
        start(position: t)
        player.pause()
        tick()
    }
}

/// The picture turned to landscape inside the portrait canvas: the canvas' 432 side is
/// the video's width. `fill` is the double-tap choice (guide p.9: fill or fit the
/// screen): fit keeps the whole picture (`.resizeAspect`), fill crops it
/// (`.resizeAspectFill`). The overlay of the player is in `Nano7VideoScreens.swift`.
#if canImport(UIKit)
struct PlayerVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    var fill = false

    final class PlayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        v.backgroundColor = .black
        v.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        v.playerLayer.player = player
        return v
    }

    func updateUIView(_ v: PlayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        let g: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
        if v.playerLayer.videoGravity != g { v.playerLayer.videoGravity = g }
    }
}
#else
/// The Mac and TV players draw nothing here: the video screens are the phone's.
struct PlayerVideoSurface: View {
    let player: AVPlayer
    var fill = false

    var body: some View { Color.black }
}
#endif
