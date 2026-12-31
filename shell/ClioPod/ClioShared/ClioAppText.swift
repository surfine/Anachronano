#if !NANO_WIDGET_EXTENSION
import Foundation
import NanoOnWatchCore

/// Configures the shared logic's text providers with ClioPod's String Catalog
/// wording. The original app keeps its firmware wording; ClioPod never shows it.
@MainActor
enum ClioAppText {
    static let appLanguageKey = "clio.appLanguage"

    static var selectedLanguage: String {
        UserDefaults.standard.string(forKey: appLanguageKey) ?? ""
    }

    static func applyLanguage(_ code: String) {
        let defaults = UserDefaults.standard
        if code.isEmpty {
            defaults.removeObject(forKey: appLanguageKey)
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set(code, forKey: appLanguageKey)
            defaults.set([code], forKey: "AppleLanguages")
        }
    }

    private static func effectiveLanguage() -> String {
        let chosen = selectedLanguage
        if !chosen.isEmpty { return chosen }
        return Locale.preferredLanguages.first ?? "en"
    }

    static func configure() {
        AppText.isTraditionalChinese = {
            let first = effectiveLanguage()
            return first.hasPrefix("zh-Hant") || first.hasPrefix("zh-TW")
                || first.hasPrefix("zh-HK") || first.hasPrefix("zh-MO")
        }
        AppText.unknownGenre = { String(localized: "Unknown Genre") }
        AppText.unknownComposer = { String(localized: "Unknown Composer") }
        AppText.variousArtists = { String(localized: "Various Artists") }
        AppText.receivedAlbumTitle = { String(localized: "Imports") }
        AppText.videoChapterTitle = { String(format: String(localized: "Chapter %lld"), $0) }
        AppText.podcastSearchTooFrequent = { String(format: String(localized: "Too many searches. Try again in %lld s."), $0) }
        AppText.podcastOPMLImported = { String(format: String(localized: "Added %lld podcasts (%lld in the file)."), $0, $1) }
        AppText.podcastOPMLInvalid = { String(localized: "This file is not an OPML subscription list.") }
        AppText.importRejectionText = { rejections in
            guard let first = rejections.first else { return "" }
            func reason(_ r: InboxRejectionReason) -> String {
                switch r {
                case .unsupportedFormat: String(localized: "Unsupported format")
                case .unplayable: String(localized: "Cannot play this audio")
                case .unreadable: String(localized: "Cannot read the file")
                }
            }
            if rejections.count == 1 {
                return String(format: String(localized: "Can't import “%@”: %@"), first.fileName, reason(first.reason))
            }
            return String(format: String(localized: "%lld files can't be imported: %@"), rejections.count, reason(first.reason))
        }
        AppText.importSummaryText = { report, rejected in
            var parts: [String] = []
            if report.importedCount > 0 { parts.append(String(localized: "Imported \(report.importedCount) songs")) }
            if report.duplicateCount > 0 { parts.append(String(localized: "\(report.duplicateCount) songs already in the library")) }
            if report.playlistCount > 0 { parts.append(String(localized: "Imported \(report.playlistCount) playlists")) }
            if report.unmatchedPlaylistEntryCount > 0 {
                parts.append(String(localized: "\(report.unmatchedPlaylistEntryCount) playlist entries had no file"))
            }
            if rejected > 0 { parts.append(String(localized: "\(rejected) files couldn't be imported")) }
            return parts.isEmpty ? "" : parts.joined(separator: ", ") + "."
        }
        AppText.musicNoAccessMessage = {
            String(localized: "Turn on Media & Apple Music for ClioPod in Settings.")
        }
        AppText.healthPermissionMessage = {
            String(localized: "Allow ClioPod to record workouts in Settings › Health.")
        }
    }
}
#endif
