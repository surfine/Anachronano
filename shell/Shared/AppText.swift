import Foundation
import NanoOnWatchCore

/// Text and language providers used by logic shared with the original app.
/// The original app configures these from Nano7Assets at launch; ClioPod configures
/// them from String Catalogs. Defaults keep the original app's wording.
@MainActor
enum AppText {
    /// The name under the icon, so shared text always names the app it runs in.
    static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "App"
    static var isTraditionalChinese: () -> Bool = {
        let first = Locale.preferredLanguages.first ?? "en"
        return first.hasPrefix("zh-Hant") || first.hasPrefix("zh-TW") || first.hasPrefix("zh-HK")
    }
    static var unknownGenre: () -> String = { "Unknown Genre" }
    static var unknownComposer: () -> String = { "Unknown Composer" }
    static var variousArtists: () -> String = { "Various Artists" }
    static var receivedAlbumTitle: () -> String = { isTraditionalChinese() ? "匯入項目" : "Imports" }
    static var videoChapterTitle: (Int) -> String = { String(format: "Chapter %d", $0) }
    static var podcastSearchTooFrequent: (Int) -> String = { "搜尋太頻繁，請 \($0) 秒後再試。" }
    static var podcastOPMLImported: (Int, Int) -> String = { "已加入 \($0) 個 Podcast（檔案裡共 \($1) 個）。" }
    static var podcastOPMLInvalid: () -> String = { "這個檔案不是 OPML 訂閱清單。" }
    static var importRejectionText: ([InboxRejection]) -> String = { rejections in
        guard let first = rejections.first else { return "" }
        let zh = AppText.isTraditionalChinese()
        func reason(_ r: InboxRejectionReason) -> String {
            switch r {
            case .unsupportedFormat: zh ? "不支援的格式" : "Unsupported format"
            case .unplayable: zh ? "無法播放的音訊" : "Cannot play this audio"
            case .unreadable: zh ? "無法讀取" : "Cannot read the file"
            }
        }
        if rejections.count == 1 {
            let why = reason(first.reason)
            return zh ? "無法匯入「\(first.fileName)」：\(why)" : "Can't import “\(first.fileName)”: \(why)"
        }
        let why = reason(first.reason)
        return zh ? "\(rejections.count) 個檔案無法匯入：\(why)" : "\(rejections.count) files can't be imported: \(why)"
    }
    static var importSummaryText: (InboxImportReport, Int) -> String = { report, rejected in
        var parts: [String] = []
        if report.importedCount > 0 { parts.append("已匯入 \(report.importedCount) 首") }
        if report.duplicateCount > 0 { parts.append("\(report.duplicateCount) 首已在資料庫") }
        if report.playlistCount > 0 { parts.append("已匯入 \(report.playlistCount) 個播放列表") }
        if report.unmatchedPlaylistEntryCount > 0 { parts.append("\(report.unmatchedPlaylistEntryCount) 個播放列表項目找不到檔案") }
        if rejected > 0 { parts.append("\(rejected) 個檔案無法匯入") }
        return parts.isEmpty ? "" : parts.joined(separator: "，") + "。"
    }
    static var radioCountryName: (String, String) -> String = { code, fallback in
        let locale = Locale(identifier: AppText.isTraditionalChinese() ? "zh_Hant_TW" : "en_US")
        return locale.localizedString(forRegionCode: code) ?? fallback
    }
    static var radioStateName: (String, String) -> String = { state, countryCode in
        guard AppText.isTraditionalChinese(),
              let zh = RadioArea.chineseNames(state: state, countryCode: countryCode).first else { return state }
        let hant = zh.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? zh
        return hant.replacingOccurrences(of: "臺", with: "台")
    }
    static var musicNoAccessMessage: () -> String = {
        isTraditionalChinese() ? "請在「設定」>「\(appName)」>「媒體與 Apple Music」開啟。" : "Turn on in Settings > \(appName) > Media & Apple Music."
    }
    static var healthPermissionMessage: () -> String = {
        isTraditionalChinese() ? "請在「設定」›「健康」中允許 \(appName) 記錄體能訓練。"
                               : "Allow \(appName) to record workouts in Settings › Health."
    }
}
