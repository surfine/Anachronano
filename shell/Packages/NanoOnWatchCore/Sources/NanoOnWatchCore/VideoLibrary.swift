import Foundation

// The nano 7 Videos app over videos imported from Files (docs/NANO7-PHONE-SKIN.md
// 「影片、Podcast、照片：基礎層」). The firmware sorts videos by the iTunes media kind
// (`MainMenus_Video_Screen`: Films, TV Programmes, Music Videos, user guide 2015 p.26);
// an imported file carries that kind in its MP4 `stik` atom, which AVFoundation does
// not expose, so `MP4Metadata` reads the atoms itself.

/// The Videos menu's categories, in the firmware's row order (Rentals and Video
/// Playlists have no source here).
public enum VideoKind: String, Codable, CaseIterable, Sendable {
    case movie, tvShow, musicVideo

    /// SilverDB key of the Videos menu row (0x0dad0c72 Films, 0x0c71 TV Programmes, 0x0c73 Music Videos).
    public var titleKey: UInt32 {
        switch self {
        case .movie: 0x0dad_0c72
        case .tvShow: 0x0dad_0c71
        case .musicVideo: 0x0dad_0c73
        }
    }

    public var englishTitle: String {
        switch self {
        case .movie: "Films"
        case .tvShow: "TV Programmes"
        case .musicVideo: "Music Videos"
        }
    }
}

/// iTunes metadata read from an MP4/M4V/MOV file's `moov.udta.meta.ilst`.
public struct MP4Metadata: Equatable, Sendable {
    /// `stik`: 0 or 9 movie, 6 music video, 10 TV show; others are audio kinds.
    public var mediaKind: Int?
    public var title: String?
    public var artist: String?
    public var album: String?
    public var showName: String?
    public var season: Int?
    public var episode: Int?
    public var episodeID: String?
    public var releaseDate: String?

    public init(mediaKind: Int? = nil, title: String? = nil, artist: String? = nil, album: String? = nil,
                showName: String? = nil, season: Int? = nil, episode: Int? = nil, episodeID: String? = nil,
                releaseDate: String? = nil) {
        self.mediaKind = mediaKind
        self.title = title
        self.artist = artist
        self.album = album
        self.showName = showName
        self.season = season
        self.episode = episode
        self.episodeID = episodeID
        self.releaseDate = releaseDate
    }

    public static let empty = MP4Metadata()
}

/// Walks ISO BMFF boxes without loading the file: `read(offset, count)` returns up to
/// `count` bytes at `offset` (fewer at the end). `moov` may sit after a huge `mdat`,
/// so only box headers are read until `moov` is found.
public enum MP4MetadataReader {
    /// Largest `moov` read into memory; a bigger one (hours of video) is skipped.
    public static let moovLimit = 64 << 20

    public static func read(fileSize: UInt64, _ read: (UInt64, Int) throws -> [UInt8]) rethrows -> MP4Metadata {
        var offset: UInt64 = 0
        while offset + 8 <= fileSize {
            let h = try read(offset, 16)
            guard let box = header(h, at: 0, available: fileSize - offset) else { return .empty }
            if box.type == "moov" {
                guard box.size <= UInt64(moovLimit) else { return .empty }
                let bytes = try read(offset, Int(box.size))
                guard bytes.count == Int(box.size) else { return .empty }
                return parseMoov(bytes, from: box.headerSize, to: bytes.count)
            }
            offset += box.size
        }
        return .empty
    }

    /// Whole file in memory (tests, small files).
    public static func read(bytes: [UInt8]) -> MP4Metadata {
        read(fileSize: UInt64(bytes.count)) { off, n in
            let s = Int(off)
            return Array(bytes[s..<min(bytes.count, s + n)])
        }
    }

    struct Box { var type: String; var size: UInt64; var headerSize: Int }

    /// Size 1 = 64-bit size follows; size 0 = to the end. Nil for a broken header.
    static func header(_ b: [UInt8], at i: Int, available: UInt64) -> Box? {
        guard b.count >= i + 8 else { return nil }
        var size = UInt64(be32(b, i))
        // Box types are four bytes, not UTF-8: iTunes uses 0xA9 ("©nam").
        let type = String(String.UnicodeScalarView(b[(i + 4)..<(i + 8)].map { Unicode.Scalar($0) }))
        var hs = 8
        if size == 1 {
            guard b.count >= i + 16 else { return nil }
            size = (UInt64(be32(b, i + 8)) << 32) | UInt64(be32(b, i + 12))
            hs = 16
        } else if size == 0 {
            size = available
        }
        guard size >= UInt64(hs), size <= available else { return nil }
        return Box(type: type, size: size, headerSize: hs)
    }

    static func be32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    /// Children of `[from, to)`.
    static func children(_ b: [UInt8], from: Int, to: Int) -> [(type: String, start: Int, end: Int)] {
        var out: [(String, Int, Int)] = []
        var i = from
        while i + 8 <= to {
            guard let box = header(b, at: i, available: UInt64(to - i)) else { break }
            out.append((box.type, i + box.headerSize, i + Int(box.size)))
            i += Int(box.size)
        }
        return out
    }

    static func parseMoov(_ b: [UInt8], from: Int, to: Int) -> MP4Metadata {
        guard let udta = children(b, from: from, to: to).first(where: { $0.type == "udta" }),
              let meta = children(b, from: udta.start, to: udta.end).first(where: { $0.type == "meta" }) else { return .empty }
        // `meta` is a full box (4 bytes version/flags) in MP4; QuickTime files omit them.
        var metaStart = meta.start
        if meta.end - meta.start >= 8, String(decoding: b[(meta.start + 4)..<(meta.start + 8)], as: UTF8.self) != "hdlr",
           be32(b, meta.start) == 0 {
            metaStart += 4
        }
        guard let ilst = children(b, from: metaStart, to: meta.end).first(where: { $0.type == "ilst" }) else { return .empty }
        var m = MP4Metadata()
        for item in children(b, from: ilst.start, to: ilst.end) {
            guard let data = children(b, from: item.start, to: item.end).first(where: { $0.type == "data" }),
                  data.end - data.start >= 8 else { continue }
            let typeCode = Int(be32(b, data.start) & 0x00FF_FFFF)
            let payload = Array(b[(data.start + 8)..<data.end])
            let text = typeCode == 1 ? String(decoding: payload, as: UTF8.self) : nil
            switch item.type {
            case "stik": m.mediaKind = integer(payload)
            case "\u{A9}nam": m.title = text
            case "\u{A9}ART": m.artist = text
            case "\u{A9}alb": m.album = text
            case "\u{A9}day": m.releaseDate = text
            case "tvsh": m.showName = text
            case "tven": m.episodeID = text
            case "tvsn": m.season = integer(payload)
            case "tves": m.episode = integer(payload)
            default: break
            }
        }
        return m
    }

    /// Big-endian integer of 1, 2, 4 or 8 bytes.
    static func integer(_ p: [UInt8]) -> Int? {
        guard [1, 2, 4, 8].contains(p.count) else { return nil }
        return p.reduce(0) { $0 << 8 | Int($1) }
    }
}

public enum VideoClassifier {
    /// The Videos category for a file, nil when it is not a video kind (a `stik`
    /// of music, audiobook, podcast, iTunes U…: the firmware lists those elsewhere).
    /// Without `stik`: a TV show name makes it a TV episode, else a film — the
    /// kind iTunes gave an imported video with no tags.
    public static func kind(of m: MP4Metadata) -> VideoKind? {
        switch m.mediaKind {
        case 0?, 9?: return .movie
        case 6?: return .musicVideo
        case 10?: return .tvShow
        case nil: return m.showName?.isEmpty == false ? .tvShow : .movie
        default: return nil
        }
    }
}

/// A video copied into the app from Files.
public struct ImportedVideo: Codable, Identifiable, Hashable, Sendable {
    /// `video:` + the file's SHA-256 (same file imported twice is one video).
    public var id: String
    public var fileName: String
    public var kind: VideoKind
    public var title: String
    public var artist: String
    public var showName: String
    public var season: Int?
    public var episode: Int?
    public var duration: TimeInterval
    public var added: Date

    public init(id: String, fileName: String, kind: VideoKind, title: String, artist: String = "",
                showName: String = "", season: Int? = nil, episode: Int? = nil, duration: TimeInterval, added: Date) {
        self.id = id
        self.fileName = fileName
        self.kind = kind
        self.title = title
        self.artist = artist
        self.showName = showName
        self.season = season
        self.episode = episode
        self.duration = duration
        self.added = added
    }

    /// From the file's tags; the title falls back to the file name without extension.
    public static func make(sha256: String, fileName: String, original: String, metadata m: MP4Metadata,
                            duration: TimeInterval, added: Date) -> ImportedVideo? {
        guard let kind = VideoClassifier.kind(of: m) else { return nil }
        let fallback = (original as NSString).deletingPathExtension
        return ImportedVideo(id: "video:" + sha256, fileName: fileName, kind: kind,
                             title: m.title.flatMap { $0.isEmpty ? nil : $0 } ?? fallback,
                             artist: m.artist ?? "", showName: m.showName ?? "", season: m.season,
                             episode: m.episode, duration: duration, added: added)
    }
}

/// Where a video starts again: Settings › Video › Start Playing (0x0dad1102),
/// From Beginning (0x1107) or Where Left Off (0x1108), user guide p.27.
public enum VideoStartPlaying: String, Codable, Sendable {
    case fromBeginning, whereLeftOff
}

/// Saved positions. Thresholds are inferred (the firmware's are not documented):
/// under 10 s in nothing is kept; within the last 5 % (at least the last 10 s) the
/// video counts as watched and starts over.
public struct ResumePoints: Codable, Equatable, Sendable {
    public static let minimumPosition: TimeInterval = 10
    public static let finishedShare = 0.05
    public static let finishedMinimum: TimeInterval = 10

    public private(set) var positions: [String: TimeInterval] = [:]
    public private(set) var watched: Set<String> = []

    public init() {}

    public static func isFinished(position: TimeInterval, duration: TimeInterval) -> Bool {
        guard duration > 0, duration.isFinite else { return false }
        return position >= duration - max(finishedMinimum, duration * finishedShare)
    }

    /// Called on pause, on leaving the player and periodically.
    public mutating func record(id: String, position: TimeInterval, duration: TimeInterval) {
        guard position.isFinite else { return }
        if Self.isFinished(position: position, duration: duration) {
            positions[id] = nil
            watched.insert(id)
        } else if position < Self.minimumPosition {
            positions[id] = nil
        } else {
            positions[id] = position
        }
    }

    public mutating func forget(id: String) {
        positions[id] = nil
        watched.remove(id)
    }

    public func startPosition(id: String, setting: VideoStartPlaying) -> TimeInterval {
        setting == .whereLeftOff ? positions[id] ?? 0 : 0
    }
}

/// The video player's ⏮ (p.26): a tap restarts the video; within its first 5 s it
/// goes to the previous video of the list instead.
public enum VideoPreviousButton {
    public static let window: TimeInterval = 5
    /// Two ⏮ taps closer than this are the guide's "tap ⏮ twice" (previous chapter,
    /// p.28). The window is inferred: the firmware has no number for it.
    public static let doubleTapWindow: TimeInterval = 0.6

    public enum Action: Equatable, Sendable { case restart, previous }

    public static func action(elapsed: TimeInterval, hasPrevious: Bool) -> Action {
        elapsed < window && hasPrevious ? .previous : .restart
    }
}

/// The video player's clock, as the guide's figure prints it (p.27: "4:12", "-17:10"):
/// SilverDB 0x0dad0c96 "%s%d:%02d" and 0x0dad0c95 "%s%d:%02d:%02d". Unlike the music
/// screens' `PlayerTrackTime`, minutes carry no leading zero.
public enum VideoTime {
    public static func elapsed(_ t: TimeInterval) -> String { format(t) }

    /// Remaining time with the guide's minus sign; "-0:00" at the end.
    public static func remaining(elapsed: TimeInterval, duration: TimeInterval) -> String {
        let left = duration.isFinite ? duration - (elapsed.isFinite ? elapsed : 0) : 0
        return "-" + format(max(0, left))
    }

    static func format(_ t: TimeInterval) -> String {
        let s = Int(max(0, t.isFinite ? t : 0).rounded(.down))
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60) }
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// One chapter of a video file (the MP4 chapter track). Titles empty when the file
/// has none; the screen then falls back to the firmware's "Chapter %d" (0x0dad0c9b).
public struct VideoChapter: Equatable, Sendable {
    public var title: String
    public var start: TimeInterval

    public init(title: String, start: TimeInterval) {
        self.title = title
        self.start = start
    }
}

/// Moving between a video's chapters (guide p.28: "Skip to the next chapter: tap ⏭",
/// "Skip to the previous chapter: tap ⏮ twice", "Tap the chapter list button, then
/// choose a chapter"). Chapters are in start order.
public enum VideoChapters {
    /// The chapter playing at `t` (the last one that has started); nil without chapters.
    public static func index(at t: TimeInterval, in chapters: [VideoChapter]) -> Int? {
        guard !chapters.isEmpty else { return nil }
        let time = t.isFinite ? max(0, t) : 0
        return chapters.lastIndex { $0.start <= time } ?? 0
    }

    /// Start of the chapter after the one playing at `t`; nil at the last chapter or
    /// without chapters (then ⏭ moves on to the next video).
    public static func nextStart(after t: TimeInterval, in chapters: [VideoChapter]) -> TimeInterval? {
        guard let i = index(at: t, in: chapters), i + 1 < chapters.count else { return nil }
        return chapters[i + 1].start
    }

    /// Start of the chapter before the one playing at `t`; nil in the first chapter.
    public static func previousStart(before t: TimeInterval, in chapters: [VideoChapter]) -> TimeInterval? {
        guard let i = index(at: t, in: chapters), i > 0 else { return nil }
        return chapters[i - 1].start
    }
}

/// The lists under the Videos menu.
public struct VideoLibraryIndex: Equatable, Sendable {
    public struct Season: Equatable, Sendable {
        public var number: Int?
        public var episodes: [ImportedVideo]
    }

    public struct Show: Equatable, Sendable {
        public var name: String
        public var seasons: [Season]
        public var episodeCount: Int { seasons.reduce(0) { $0 + $1.episodes.count } }
    }

    public struct Artist: Equatable, Sendable {
        public var name: String
        public var videos: [ImportedVideo]
    }

    public let movies: [ImportedVideo]
    public let shows: [Show]
    public let musicVideoArtists: [Artist]

    public init(_ videos: [ImportedVideo]) {
        movies = videos.filter { $0.kind == .movie }.sorted { LibrarySort.precedes($0.title, $1.title) }
        let episodes = videos.filter { $0.kind == .tvShow }
        shows = Dictionary(grouping: episodes) { $0.showName.isEmpty ? $0.title : $0.showName }
            .map { name, eps in
                let seasons = Dictionary(grouping: eps, by: \.season).map { n, list in
                    Season(number: n, episodes: list.sorted(by: Self.episodeOrder))
                }
                .sorted { ($0.number ?? Int.max) < ($1.number ?? Int.max) }
                return Show(name: name, seasons: seasons)
            }
            .sorted { LibrarySort.precedes($0.name, $1.name) }
        musicVideoArtists = Dictionary(grouping: videos.filter { $0.kind == .musicVideo }, by: \.artist)
            .map { Artist(name: $0, videos: $1.sorted { LibrarySort.precedes($0.title, $1.title) }) }
            .sorted { LibrarySort.precedes($0.name, $1.name) }
    }

    /// Menu rows that have content, in firmware order (`MainMenus_Video_Screen`).
    public var categories: [VideoKind] {
        VideoKind.allCases.filter {
            switch $0 {
            case .movie: !movies.isEmpty
            case .tvShow: !shows.isEmpty
            case .musicVideo: !musicVideoArtists.isEmpty
            }
        }
    }

    public var isEmpty: Bool { categories.isEmpty }

    static func episodeOrder(_ a: ImportedVideo, _ b: ImportedVideo) -> Bool {
        switch (a.episode, b.episode) {
        case let (x?, y?) where x != y: x < y
        case (_?, nil): true
        case (nil, _?): false
        default: LibrarySort.precedes(a.title, b.title)
        }
    }
}
