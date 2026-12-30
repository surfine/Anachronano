import Foundation

/// Copy only the requested field within the same suite. Keep the legacy value
/// for rollback. The marker prevents a cleared value from returning at launch.
public enum PlayerPreferences {
    public static func key(_ field: String, generation: Int, in defaults: UserDefaults? = .standard) -> String {
        #if CLIO_STORE
        let current = "clio." + field
        let marker = "clio.migrated." + field
        guard let defaults, !defaults.bool(forKey: marker) else { return current }
        if defaults.object(forKey: current) != nil {
            defaults.set(true, forKey: marker)
            return current
        }
        let suffix = String(generation) + "." + field
        let legacy = defaults.dictionaryRepresentation().keys.filter {
            $0.count == 4 + suffix.count && $0.hasSuffix(suffix) &&
            $0.prefix(4).utf8.allSatisfy { (97...122).contains($0) }
        }
        if legacy.count == 1, let original = defaults.object(forKey: legacy[0]) {
            defaults.set(original, forKey: current)
            defaults.set(true, forKey: marker)
        }
        return current
        #else
        return "nano" + String(generation) + "." + field
        #endif
    }
}
