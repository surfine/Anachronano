import Foundation

public enum PlayerAppID: String, CaseIterable, Identifiable, Codable, Sendable {
    case music
    case podcasts
    case photos
    case radio
    case fitness
    case clock
    case voiceMemos
    case settings
    case playlists
    case artists
    case albums
    case songs
    case genres
    case composers
    case audiobooks
    case itunesU
    case geniusMixes
    case nowPlaying

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .music: "Music"
        case .podcasts: "Podcasts"
        case .photos: "Photos"
        case .radio: "Radio"
        case .fitness: "Fitness"
        case .clock: "Clock"
        case .voiceMemos: "Voice Memos"
        case .settings: "Settings"
        case .playlists: "Playlists"
        case .artists: "Artists"
        case .albums: "Albums"
        case .songs: "Songs"
        case .genres: "Genres"
        case .composers: "Composers"
        case .audiobooks: "Audiobooks"
        case .itunesU: "iTunes U"
        case .geniusMixes: "Genius Mixes"
        case .nowPlaying: "Now Playing"
        }
    }

    public var titleZhTW: String {
        switch self {
        case .music: "音樂"
        case .podcasts: "Podcast"
        case .photos: "照片"
        case .radio: "廣播"
        case .fitness: "運動"
        case .clock: "時鐘"
        case .voiceMemos: "語音備忘錄"
        case .settings: "設定"
        case .playlists: "播放列表"
        case .artists: "演出者"
        case .albums: "專輯"
        case .songs: "歌曲"
        case .genres: "類型"
        case .composers: "作曲者"
        case .audiobooks: "有聲書"
        case .itunesU: "iTunes U"
        case .geniusMixes: "Genius 組曲"
        case .nowPlaying: "播放中"
        }
    }

    /// The Home screen's bitmaps, shadow included: 154x164 with a 126 icon for one icon on
    /// the screen, 105x105 with a 77 icon for four (n6_1395–1411 are the 50x50 ones of Settings).
    public func homeAsset(small: Bool) -> String {
        let id = switch self {
        case .albums: small ? 384 : 420
        case .artists: small ? 385 : 421
        case .audiobooks: small ? 386 : 422
        case .composers: small ? 387 : 423
        case .geniusMixes: small ? 388 : 424
        case .nowPlaying: small ? 390 : 425
        case .playlists: small ? 391 : 426
        case .podcasts: small ? 392 : 427
        case .photos: small ? 393 : 428
        case .settings: small ? 394 : 429
        case .songs: small ? 395 : 430
        case .fitness: small ? 396 : 431
        case .voiceMemos: small ? 397 : 432
        case .radio: small ? 398 : 433
        case .clock: small ? 399 : 434
        case .itunesU: small ? 400 : 435
        case .genres: small ? 401 : 436
        case .music: small ? 389 : 437
        }
        return "n6_0\(id)"
    }

    public static let defaultOrder: [PlayerAppID] = [
        .nowPlaying, .music, .radio, .fitness,
        .clock, .photos, .audiobooks, .podcasts,
        .itunesU, .voiceMemos, .settings,
    ]

    public static let optionalIcons: [PlayerAppID] = [
        .geniusMixes, .playlists, .artists, .albums,
        .songs, .genres, .composers,
    ]
}

/// Manages the 2x2 (Small Icons) or 1x1 (Large Icons) SpringBoard grid pagination and icon reordering just like Pixo OS 1.2.
public struct HomeSpringBoardModel: Codable, Sendable, Equatable {
    public var icons: [PlayerAppID]
    public var currentPage: Int = 0
    public var isEditing: Bool = false
    /// Off as in firmware 1.2: one large icon a screen until Settings asks for four.
    public var useSmallIcons: Bool = false

    public var iconsPerPage: Int { useSmallIcons ? 4 : 1 }

    public init(icons: [PlayerAppID] = PlayerAppID.defaultOrder, useSmallIcons: Bool = false) {
        self.icons = icons
        self.useSmallIcons = useSmallIcons
    }

    public var pageCount: Int {
        max(1, (icons.count + iconsPerPage - 1) / iconsPerPage)
    }

    public func icons(onPage page: Int) -> [PlayerAppID] {
        guard page >= 0 && page < pageCount else { return [] }
        let start = page * iconsPerPage
        let end = min(start + iconsPerPage, icons.count)
        return Array(icons[start..<end])
    }

    public mutating func setIconEnabled(_ icon: PlayerAppID, enabled: Bool) {
        if enabled {
            if !icons.contains(icon) { icons.append(icon) }
        } else {
            icons.removeAll { $0 == icon }
            if currentPage >= pageCount { currentPage = max(0, pageCount - 1) }
        }
    }

    public mutating func moveIcon(_ icon: PlayerAppID, by delta: Int) {
        guard let idx = icons.firstIndex(of: icon) else { return }
        let target = max(0, min(icons.count - 1, idx + delta))
        guard target != idx else { return }
        icons.remove(at: idx)
        icons.insert(icon, at: target)
    }
}

#if !CLIO_STORE
public typealias NanoAppID = PlayerAppID
#endif
