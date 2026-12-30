import Foundation
import NanoOnWatchCore
import Observation

/// The listener's stars for songs, the same in every face and on every device.
/// Apple Music takes no ratings from apps, so they live here: in the defaults, in
/// iCloud under hashed names (`StarRatings`), and with each song sent to the watch.
/// Ratings given long ago in iTunes, or written in a file's tags, show until the
/// song is rated here.
@MainActor
@Observable
final class StarStore {
    static let shared = StarStore()
    private static let key = "music.stars"

    private(set) var ratings = StarRatings()
    /// Ratings the library and the imported files came with.
    private(set) var old: [String: Int] = [:]
    /// Tells the watch's Now Playing.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let cloud = NSUbiquitousKeyValueStore.default
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    /// Whether the stars go to iCloud; set by `start`.
    @ObservationIgnored private var usesCloud: () -> Bool = { false }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode(StarRatings.self, from: data) { ratings = saved }
    }

    func start(usesCloud: @escaping () -> Bool) {
        self.usesCloud = usesCloud
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: cloud, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.meetCloud() }
            }
        cloud.synchronize()
        meetCloud()
    }

    /// Takes over what other devices rated since, and gives them what is new here.
    /// Turned off, the stars are only here: what iCloud held goes.
    func meetCloud() {
        guard observer != nil else { return }
        guard usesCloud() else {
            cloud.removeObject(forKey: Self.key)
            return
        }
        let theirs = cloud.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(StarRatings.self, from: $0) } ?? StarRatings()
        if ratings.merge(theirs) {
            keep()
            onChange?()
        }
        if ratings != theirs { cloud.set(try? JSONEncoder().encode(ratings), forKey: Self.key) }
    }

    // MARK: One song

    /// 0 is unrated.
    func stars(title: String, artist: String) -> Int { stars(StarRatings.key(title: title, artist: artist)) }
    func stars(_ song: MusicEntry) -> Int { stars(StarRatings.key(song)) }
    private func stars(_ key: String) -> Int { ratings.stars(key) ?? old[key] ?? 0 }

    func set(_ stars: Int, title: String, artist: String) {
        guard !title.isEmpty else { return }
        ratings.set(stars, for: StarRatings.key(title: title, artist: artist), at: .now)
        keep()
        if usesCloud() { cloud.set(try? JSONEncoder().encode(ratings), forKey: Self.key) }
        onChange?()
    }

    func set(_ stars: Int, for song: MusicEntry) { set(stars, title: song.title, artist: song.artist) }

    private func keep() { UserDefaults.standard.set(try? JSONEncoder().encode(ratings), forKey: Self.key) }

    // MARK: The library

    /// Ratings found while the library was read (`PhoneMusicSource`).
    func learn(_ found: [String: Int]) { if found != old { old = found } }

    /// The rated songs, five stars first. Worked out away from the main thread:
    /// a large library has tens of thousands of names to fold.
    func rated(_ songs: [MusicEntry]) async -> [(stars: Int, songs: [MusicEntry])] {
        let ratings = ratings, old = old
        guard !ratings.isEmpty || !old.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            var seen = Set<String>(), found: [Int: [MusicEntry]] = [:]
            for song in songs where song.kind == .song {
                let key = StarRatings.key(song)
                let stars = ratings.stars(key) ?? old[key] ?? 0
                if stars > 0, seen.insert(key).inserted { found[stars, default: []].append(song) }
            }
            return found.sorted { $0.key > $1.key }.map { (stars: $0.key, songs: $0.value) }
        }.value
    }
}
