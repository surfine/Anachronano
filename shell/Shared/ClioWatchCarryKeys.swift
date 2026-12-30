import Foundation

/// WatchConnectivity keys for what ClioPod on iPhone hands the watch app.
nonisolated enum ClioWatchCarryKeys {
    /// `[RadioStation]` JSON: the listener's stations on iPhone, pinned ones first.
    static let stations = "clio.pinnedStations"
    /// `[ClioWatchQuickplayCarry]` JSON: pinned QuickPlay items and Moments from iPhone.
    static let quickplay = "clio.quickplay"
    /// `[ClioWatchPodcastCarry]` JSON: every podcast subscription on the iPhone.
    static let podcasts = "clio.podcasts"
    /// A carried episode's words, in parts (`WatchRemoteTranscript.packed()`).
    static let transcriptPrefix = "clio.transcript."
    /// `ClioWatchMusicSearchCarry` JSON: Apple Music search results from the iPhone.
    static let musicSearch = "clio.musicSearch"
    /// `ClioWatchPhotoCarry` JSON: mirrored albums and photo list from the iPhone.
    static let photos = "clio.photoAlbums"
    /// One `ClioWatchPhotoThumbCarry` JSON per mirrored thumbnail, under this prefix.
    static let photoThumbPrefix = "clio.photoThumb."
    /// `ClioWatchPhotoThumbCarry` JSON: a larger preview requested by the watch.
    static let photoPreview = "clio.photoPreview"
    /// `ClioWatchVideoCarry` JSON: the iPhone's imported videos (with cover thumbnails).
    static let videos = "clio.videos"
    /// File-transfer metadata key carrying the video's id.
    static let videoFileID = "clio.videoFile"
}

/// Lightweight QuickPlay / Moment entry mirrored from iPhone to Apple Watch.
nonisolated struct ClioWatchQuickplayCarry: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case music
        case station
        case podcast
        case moment
    }

    var id: String
    var kind: Kind
    var title: String
    var subtitle: String
    /// Set for `.station` so the watch can stream it standalone when away from iPhone.
    var streamURL: String?
}


// MARK: - Podcasts (iPhone subscriptions mirrored to the watch)

/// One podcast subscription on the iPhone, small enough for WatchConnectivity.
nonisolated struct ClioWatchPodcastCarry: Codable, Equatable, Identifiable, Sendable {
    struct Episode: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var summary: String
        var published: Date?
        var duration: TimeInterval?
        var enclosureURL: String
        var enclosureType: String
        var imageURL: String?
        var transcriptURLs: [String]?
        /// `unplayed`, `played` or `inProgress`.
        var state: String
        var position: TimeInterval?
    }

    var feedURL: String
    var title: String
    var author: String
    var artworkURL: String?
    /// Newest first, capped by the sender.
    var episodes: [Episode]
    var id: String { feedURL }
}

// MARK: - Apple Music remote search

/// Results of an Apple Music search run on the iPhone for the watch.
nonisolated struct ClioWatchMusicSearchCarry: Codable, Equatable, Sendable {
    struct Song: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var artist: String
        var album: String
        var duration: TimeInterval
        var genre: String?
        var composer: String?
    }

    var query: String
    var songs: [Song]
    var message: String?
}

// MARK: - Photos mirrored from the iPhone

/// The iPhone's photo album list and the photos the watch can show.
nonisolated struct ClioWatchPhotoCarry: Codable, Equatable, Sendable {
    struct Album: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var isFavorites: Bool
        var photoIDs: [String]
    }

    struct Photo: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var date: Date?
        var favorite: Bool
        var mirrored: Bool
    }

    /// All Photos first, then the albums by name.
    var albums: [Album]
    /// Oldest first.
    var photos: [Photo]
}

/// One JPEG sent from the iPhone: a grid thumbnail (`full == false`) or the larger
/// preview the watch asked for (`full == true`).
nonisolated struct ClioWatchPhotoThumbCarry: Codable, Equatable, Sendable {
    var id: String
    var jpeg: Data
    var full: Bool
}

// MARK: - Videos mirrored from the iPhone

/// The iPhone's imported video list with small cover thumbnails.
nonisolated struct ClioWatchVideoCarry: Codable, Equatable, Sendable {
    struct Video: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var duration: TimeInterval
        var thumbnailJPEG: Data?
    }

    var videos: [Video]
}
