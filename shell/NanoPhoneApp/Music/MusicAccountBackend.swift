import Foundation
import NanoOnWatchCore

/// Whether an account source can be used right now.
enum MusicBackendAccess: Equatable {
    /// Not asked yet (device) or not signed in (in-app).
    case needsAuthorization
    case authorizing
    case ready
    case denied
    /// The in-app account has no Worker URL in this build.
    case notConfigured
    case failed(String)
}

/// The Apple Music account situations the nano Music screens answer (ticket H).
/// Each one gets a nano 7 style screen or a one-line hint (see
/// `docs/NANO7-PHONE-SKIN.md`, "工單 H").
enum MusicAccountState: Equatable, Sendable {
    case normal
    /// Sync Library is on and some library songs exist only in the cloud.
    case cloudOnly
    /// No usable network: lists still show; cloud songs cannot play.
    case offline
    /// Apple Music subscription is not active: catalog / cloud playback failed.
    case subscriptionExpired
    /// Music access is denied or restricted: point to iOS Settings.
    case noAccess
}

/// A short one-line notice at the bottom of the nano Music screen (the same
/// look as the imported-songs hint).
struct MusicNotice: Equatable, Identifiable, Sendable {
    enum Kind: Sendable { case info, warning, error }
    let id: UUID
    let text: String
    var kind: Kind = .info

    init(text: String, kind: Kind = .info) {
        self.id = UUID()
        self.text = text
        self.kind = kind
    }
}

/// One Apple Music account source. The music tab only talks to this protocol, so
/// the device account (native MusicKit) and the in-app account (MusicKit JS +
/// Apple Music API) are interchangeable. Each one lists the edits it can really
/// do in `capabilities`; the screens show only those buttons.
@MainActor
protocol MusicAccountBackend: AnyObject {
    var kind: MusicAccountKind { get }
    var capabilities: MusicCapabilities { get }
    var access: MusicBackendAccess { get }
    var nowPlaying: NowPlayingInfo? { get }
    /// Bumped after an edit so open lists reload.
    var revision: Int { get }
    /// The account state the screens answer (ticket H).
    var accountState: MusicAccountState { get }

    func authorize() async
    func signOut()

    func library(_ kind: MusicEntryKind) async throws -> [MusicEntry]
    /// A playlist's or album's songs, an artist's albums.
    func children(of entry: MusicEntry) async throws -> [MusicEntry]
    func search(_ term: String) async throws -> MusicSearchResults
    /// A library playlist the user made (the only kind edits apply to).
    func isEditable(_ playlist: MusicEntry) -> Bool

    func play(_ songs: [MusicEntry], startAt index: Int) async throws
    /// "Shuffle All" / shake: start at once with a lazy random order instead of
    /// building a queue of every song (ticket H).
    func playShuffled(_ songs: [MusicEntry]) async throws
    func togglePlayPause()
    /// Explicit play and pause (remote commands, interruptions, route changes).
    func resume()
    func pause()
    func skipForward()
    func skipBackward()
    func seek(to seconds: TimeInterval)
    /// Now Playing's repeat and shuffle buttons (nano 7 second row).
    func setPlaybackModes(repeat mode: PlayerRepeatMode, shuffle: Bool)
    /// Shake to Shuffle: shuffle on, then a random other song.
    func shakeToRandom()
    /// App playback volume 0...1 (watch remote). Sources the app cannot turn
    /// down (the system MusicKit player) keep the default no-op.
    func setVolume(_ value: Double)

    func createPlaylist(name: String, songs: [MusicEntry]) async throws
    /// The nano's Add › Done: creates the playlist and returns its ID when the source
    /// knows it (MusicKit returns the new `Playlist`), so later edits can tell the
    /// playlists this app made from the rest.
    func createPlaylistReturningID(name: String, songs: [MusicEntry]) async throws -> String?
    /// Replaces a playlist's songs (removed rows, new order). Only playlists this app
    /// created can be changed through MusicKit (`MusicLibrary.edit`); false when the
    /// source cannot, and the nano then keeps the change locally.
    func replaceItems(of playlist: MusicEntry, with songs: [MusicEntry]) async throws -> Bool
    func add(_ songs: [MusicEntry], to playlist: MusicEntry) async throws
    func addToLibrary(_ entries: [MusicEntry]) async throws

    /// Plays one Apple Music catalog song by its catalog id (a ShazamKit tagged
    /// radio song).
    func playCatalogSong(_ id: String) async throws
    /// Adds one Apple Music catalog song to the library by its catalog id.
    func addCatalogSongToLibrary(_ id: String) async throws

    /// Genius, catalog part: Apple Music songs that go with `seed` (the seed artist's
    /// top songs and similar artists' top songs). Empty when the account cannot ask.
    func geniusCatalog(for seed: MusicEntry) async -> [MusicEntry]

    /// One-line notices from the backend (offline cloud song skipped, queue kept
    /// going). No-op for sources without notices.
    func setNoticeHandler(_ handler: ((MusicNotice) -> Void)?)
    /// File name stem of this source's index cache, so the Debug synthetic library
    /// and the real device library never share a cached index.
    var libraryCacheName: String { get }

    // MARK: Following the system Music player (ClioPod iPhone, 補充 1)

    /// The system track now playing, as an entry with its real track ID (used for
    /// MusicKit catalog lyrics/metadata lookups). No-op for non-system sources.
    func systemTrackEntry() -> MusicEntry?
    /// The system queue's current position ("3 of 14"). Nil when unavailable.
    func systemTrackPosition() -> (index: Int, count: Int)?
    /// The songs after the current one in the system player's queue, as far as
    /// MusicKit shows them. Empty when unavailable.
    func systemUpNext(limit: Int) -> [MusicEntry]
    /// Whether up next can be edited by hand (ClioPod F9b).
    var upNextEditing: UpNextEditing { get }
    /// Moves among the songs after the current one (offsets into `systemUpNext`).
    func moveUpNext(from: IndexSet, to: Int)
    /// Removes songs after the current one (offsets into `systemUpNext`).
    func removeUpNext(at offsets: IndexSet)
    /// Plays a song after the current one now (an offset into `systemUpNext`).
    func playUpNext(at offset: Int)
    /// Play Next (`next`) or Play Last.
    func enqueue(_ songs: [MusicEntry], next: Bool) async throws
    /// Replaces a queue ClioPod cannot show with one it can (`.foreignQueue`,
    /// `.systemShuffle`). The song playing goes on.
    func takeOverQueue() async throws
    /// Whether the next `play` starts shuffled.
    func expectShuffle(_ on: Bool)
    /// The backend knows the system's queue, or knows that it does not: no list
    /// remembered by the app may stand in for it.
    var tracksSystemQueue: Bool { get }
    /// The system player's current repeat and shuffle modes.
    func currentPlaybackModes() -> (repeat: PlayerRepeatMode, shuffle: Bool)?
    /// Re-reads the system player's current item, queue, time and state (launch and
    /// return to foreground).
    func refreshSystemState()
    /// The backend calls this whenever the system player's current item or playing
    /// state changes (from ClioPod or another app).
    func setNowPlayingObserver(_ handler: ((NowPlayingInfo?) -> Void)?)
}

extension MusicAccountBackend {
    var accountState: MusicAccountState { .normal }
    var libraryCacheName: String { "library-index-\(kind.rawValue)" }
    func setNoticeHandler(_ handler: ((MusicNotice) -> Void)?) {}
    func geniusCatalog(for seed: MusicEntry) async -> [MusicEntry] { [] }
    func setVolume(_ value: Double) {}
    func systemTrackEntry() -> MusicEntry? { nil }
    func systemTrackPosition() -> (index: Int, count: Int)? { nil }
    func systemUpNext(limit: Int) -> [MusicEntry] { [] }
    var upNextEditing: UpNextEditing { .hidden }
    func moveUpNext(from: IndexSet, to: Int) {}
    func removeUpNext(at offsets: IndexSet) {}
    func playUpNext(at offset: Int) {}
    func enqueue(_ songs: [MusicEntry], next: Bool) async throws {
        throw MusicBackendError(message: PlayerAccountStrings.songsMissing)
    }
    func takeOverQueue() async throws {}
    func expectShuffle(_ on: Bool) {}
    var tracksSystemQueue: Bool { false }
    func currentPlaybackModes() -> (repeat: PlayerRepeatMode, shuffle: Bool)? { nil }
    func refreshSystemState() {}
    func setNowPlayingObserver(_ handler: ((NowPlayingInfo?) -> Void)?) {}

    func createPlaylistReturningID(name: String, songs: [MusicEntry]) async throws -> String? {
        try await createPlaylist(name: name, songs: songs)
        return nil
    }

    func replaceItems(of playlist: MusicEntry, with songs: [MusicEntry]) async throws -> Bool { false }

    func playCatalogSong(_ id: String) async throws {
        throw MusicBackendError(message: "這個帳號不能播放 Apple Music 目錄的歌曲。")
    }

    func addCatalogSongToLibrary(_ id: String) async throws {
        throw MusicBackendError(message: "這個帳號不能加入 Apple Music 資料庫。")
    }

    func playShuffled(_ songs: [MusicEntry]) async throws {
        guard !songs.isEmpty else { return }
        try await play(songs, startAt: Int.random(in: songs.indices))
    }

    func shakeToRandom() {
        setPlaybackModes(repeat: .off, shuffle: true)
        skipForward()
    }
}

struct MusicBackendError: LocalizedError, Equatable {
    enum Code: Equatable, Sendable {
        case generic
        /// The network is down (or failed) — only cloud / catalog playback hit this.
        case offline
        /// Every song asked for exists only in the cloud while offline.
        case cloudOnlyOffline
        /// The Apple Music subscription is not active for catalog / cloud playback.
        case subscriptionExpired
    }
    var code: Code = .generic
    var message: String

    init(message: String, code: Code = .generic) {
        self.code = code
        self.message = message
    }

    var errorDescription: String? { message }
}

/// Whether Now Playing's up next can be reordered and trimmed by hand.
enum UpNextEditing: Equatable {
    case available
    /// Nothing is loaded, or it has no queue: nothing to offer.
    case hidden
    /// The queue was made outside ClioPod: the system does not say what is in it.
    case foreignQueue
    /// ClioPod's songs, shuffled by the system in an order it does not say.
    case systemShuffle
}
