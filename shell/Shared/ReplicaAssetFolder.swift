import Foundation

/// Which folder in the app bundle holds the Replica artwork.
///
/// Every copy except the App Store one uses the bitmaps, fonts and sounds built from
/// the user's own firmware (`NanoAssets`, `NanoAssets7`). The App Store copy ships
/// its own drawings instead (`OwnAssets6`, `OwnAssets7`) so it contains no Apple
/// artwork; without them it falls back to the same drawings.
enum ReplicaAssetFolder {
    nonisolated static func name(nano6: Bool) -> String {
        #if APP_STORE_BUILD
        return nano6 ? "OwnAssets6" : "OwnAssets7"
        #else
        let extracted = nano6 ? "NanoAssets" : "NanoAssets7"
        if Bundle.main.url(forResource: extracted, withExtension: nil) != nil { return extracted }
        return nano6 ? "OwnAssets6" : "OwnAssets7"
        #endif
    }

    nonisolated static func url(nano6: Bool) -> URL? {
        Bundle.main.url(forResource: name(nano6: nano6), withExtension: nil)
    }
}
