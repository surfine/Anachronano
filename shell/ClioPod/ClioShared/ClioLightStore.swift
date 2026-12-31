import Foundation
import NanoOnWatchCore

/// App Group storage for the light snapshot written by the app (six stops plus
/// the source ID) and read by widgets, Live Activities and watch widgets.
nonisolated enum ClioLightStore {
    static let key = "cliopod.light.snapshot.v1"

    private static var defaults: UserDefaults? {
        UserDefaults(suiteName: AppIdentity.appGroupID)
    }

    static func save(_ snapshot: ClioLightSnapshot) {
        guard let data = try? snapshot.encoded() else { return }
        defaults?.set(data, forKey: key)
    }

    static func save(palette: ClioLightPalette, sourceID: String) {
        save(ClioLightSnapshot(palette: palette, sourceID: sourceID))
    }

    static func savePreset(_ preset: ClioLightName) {
        save(ClioLightSnapshot(preset: preset))
    }

    static func load() -> ClioLightSnapshot? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return ClioLightSnapshot.decoded(from: data)
    }

    /// Missing or invalid data returns the default light (music: dawn,
    /// clock: time of day; night in dark mode).
    static func resolved(defaultPreset: ClioLightName, dark: Bool) -> ClioLightSnapshot {
        ClioLightSnapshot.resolve(data: defaults?.data(forKey: key),
                                  defaultPreset: defaultPreset, dark: dark)
    }
}
