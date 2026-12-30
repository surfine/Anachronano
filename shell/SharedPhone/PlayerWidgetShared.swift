import Foundation
import NanoOnWatchCore

// The App Group both the iPhone app and the widget extension read and write.
// One snapshot JSON and (only for imported songs) one embedded cover image.
nonisolated enum PlayerWidgetShared {
    static let appGroupID = AppIdentity.appGroupID
    static let widgetKind = AppIdentity.widgetKind
    static let playbackControlKind = AppIdentity.playbackControlKind
    static let openControlKind = AppIdentity.openControlKind
    private static let snapshotKey = PlayerPreferences.key("widget.snapshot.v1", generation: 7, in: UserDefaults(suiteName: appGroupID))
    private static let artworkKey = PlayerPreferences.key("widget.artwork.v1", generation: 7, in: UserDefaults(suiteName: appGroupID))
    /// The body colour chosen in Settings (`Nano7BodyColor.id`): the widget's
    /// no-artwork tile and background take it, as a nod to the nano in the hand.
    private static let bodyColorKey = PlayerPreferences.key("widget.bodyColor.v1", generation: 7, in: UserDefaults(suiteName: appGroupID))

    private static var defaults: UserDefaults? { UserDefaults(suiteName: appGroupID) }

    static func loadSnapshot() -> PlayerNowPlayingSnapshot {
        guard let data = defaults?.data(forKey: snapshotKey),
              let snapshot = PlayerNowPlayingSnapshot.decoded(from: data) else { return .empty }
        return snapshot
    }

    static func save(_ snapshot: PlayerNowPlayingSnapshot) {
        guard let data = try? snapshot.encoded() else { return }
        defaults?.set(data, forKey: snapshotKey)
    }

    /// The songs after the one playing, so a widget goes on by itself (ClioPod).
    private static let comingKey = "clio.widget.coming.v1"

    static func loadComing() -> ClioComing? {
        defaults?.data(forKey: comingKey).flatMap { try? JSONDecoder().decode(ClioComing.self, from: $0) }
    }

    static func save(_ coming: ClioComing?) {
        guard let coming, let data = try? JSONEncoder().encode(coming) else {
            defaults?.removeObject(forKey: comingKey)
            return
        }
        defaults?.set(data, forKey: comingKey)
    }

    /// When a widget was drawn in the last day, for how soon to look again.
    static func noteCheck(_ widget: String, now: Date) -> [Date] {
        let key = "clio.widget.checks.\(widget)"
        let day = (defaults?.array(forKey: key) as? [Date] ?? []).filter { now.timeIntervalSince($0) < 86_400 }
        defaults?.set(Array((day + [now]).suffix(100)), forKey: key)
        return day
    }

    static func loadArtwork() -> Data? { defaults?.data(forKey: artworkKey) }

    static func saveArtwork(_ data: Data?) {
        if let data {
            defaults?.set(data, forKey: artworkKey)
        } else {
            defaults?.removeObject(forKey: artworkKey)
        }
    }

    static func loadBodyColorID() -> String? { defaults?.string(forKey: bodyColorKey) }

    static func saveBodyColorID(_ id: String) { defaults?.set(id, forKey: bodyColorKey) }
}
