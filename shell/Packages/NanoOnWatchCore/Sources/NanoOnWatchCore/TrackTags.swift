import Foundation

/// Pure helpers for the song details iTunes stores: file tags of imported songs
/// (ID3 and MP4), star ratings, and lyrics as they travel to the watch.
/// AVFoundation finds the tags; these functions only turn their values into the
/// fields the nano firmware keeps (`item.has_lyrics`, `item_stats.user_rating`,
/// `track_number`, `disc_number`; nano 6 and nano 7 OS strings).
public enum TrackTags {

    // MARK: Ratings

    /// Stars (0–5) from an `MPMediaItem.rating`; other values are clamped.
    public static func stars(mediaItemRating r: Int) -> Int { max(0, min(5, r)) }

    /// Stars (0–5) from an ID3 POPM rating byte (0–255). The ranges are the ones
    /// Windows Media Player and most taggers write: 1, 64, 128, 196, 255 for
    /// one to five stars; 0 is "not rated".
    public static func stars(popmByte b: Int) -> Int {
        switch b {
        case ...0: 0
        case 1...31: 1
        case 32...95: 2
        case 96...159: 3
        case 160...223: 4
        default: 5
        }
    }

    /// The rating byte of a raw ID3 POPM frame body: e-mail (Latin-1, NUL
    /// terminated), rating byte, optional play counter. Nil if malformed.
    public static func popmRating(frame data: Data) -> Int? {
        let bytes = [UInt8](data)
        guard let nul = bytes.firstIndex(of: 0), nul + 1 < bytes.count else { return nil }
        return Int(bytes[nul + 1])
    }

    // MARK: Track and disc numbers

    /// "3/12", "3", " 03 / 12 " → (3, 12). Zero or missing parts are nil.
    public static func numberPair(_ text: String?) -> (number: Int?, count: Int?) {
        guard let text else { return (nil, nil) }
        let parts = text.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        func positive(_ s: String?) -> Int? { s.flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil } }
        return (positive(parts.first), positive(parts.count > 1 ? parts[1] : nil))
    }

    /// MP4 `trkn` / `disk` data: two reserved bytes, number (UInt16 BE), count
    /// (UInt16 BE), sometimes two more bytes.
    public static func numberPair(mp4Data data: Data) -> (number: Int?, count: Int?) {
        let b = [UInt8](data)
        guard b.count >= 4 else { return (nil, nil) }
        let n = Int(b[2]) << 8 | Int(b[3])
        let c = b.count >= 6 ? Int(b[4]) << 8 | Int(b[5]) : 0
        return (n > 0 ? n : nil, c > 0 ? c : nil)
    }

    // MARK: Lyrics

    /// The text of a raw ID3 USLT frame body: encoding byte, 3-byte language,
    /// content descriptor (NUL terminated in that encoding), then the lyrics.
    /// Encodings: 0 Latin-1, 1 UTF-16 with BOM, 2 UTF-16BE, 3 UTF-8.
    public static func usltText(frame data: Data) -> String? {
        let b = [UInt8](data)
        guard b.count > 4 else { return nil }
        let encoding = b[0]
        var i = 4
        let wide = encoding == 1 || encoding == 2
        // Skip the descriptor and its terminator.
        if wide {
            while i + 1 < b.count, !(b[i] == 0 && b[i + 1] == 0) { i += 2 }
            i += 2
        } else {
            while i < b.count, b[i] != 0 { i += 1 }
            i += 1
        }
        guard i < b.count else { return nil }
        var body = Data(b[i...])
        // Drop a trailing terminator some taggers add.
        if wide { while body.count >= 2, body.suffix(2) == Data([0, 0]) { body.removeLast(2) } }
        else { while body.last == 0 { body.removeLast() } }
        let text: String?
        switch encoding {
        case 0: text = String(data: body, encoding: .isoLatin1)
        case 1: text = String(data: body, encoding: .utf16)
        case 2: text = String(data: body, encoding: .utf16BigEndian)
        case 3: text = String(data: body, encoding: .utf8)
        default: text = nil
        }
        return normalizedLyrics(text)
    }

    /// Lyrics with Mac and Windows line endings made `\n`, outer blank space
    /// removed. Empty means no lyrics (nil).
    public static func normalizedLyrics(_ text: String?) -> String? {
        guard let text else { return nil }
        let t = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Largest lyrics sent to the watch, in UTF-8 bytes. Lyrics travel inside the
    /// `transferFile` metadata of each synced song; a typical song's lyrics are
    /// 1–4 KB.
    public static let syncLyricsCap = 8 * 1024

    /// What the watch receives for one song's lyrics: the text, or nothing plus a
    /// flag when the song has lyrics too long to send. The watch then shows the
    /// firmware's "Lyrics detected, but unable to retrieve" (nano 6 SilverDB
    /// 0x0dad0d41, layout `NowPlaying_Screen_ExtraInfoLoadFailed`).
    public static func syncLyrics(_ text: String?, cap: Int = syncLyricsCap) -> (text: String, unavailable: Bool) {
        guard let t = normalizedLyrics(text) else { return ("", false) }
        return t.utf8.count <= cap ? (t, false) : ("", true)
    }
}

/// What the nano 6 Now Playing shows after the control screens
/// (`NowPlaying_ExtraInfo_Transitions`). The user guide (p. 20, p. 22): swipe left
/// "to see more controls and lyrics (if you added lyrics in iTunes)"; the dots
/// at the bottom count the screens. With no lyrics there is no such screen.
public enum NowPlayingExtraInfo: Equatable, Sendable {
    /// `NowPlaying_Screen_ExtraInfo` with the song's lyrics.
    case lyrics(String)
    /// `NowPlaying_Screen_ExtraInfoLoadFailed`: 0x0dad0d41.
    case loadFailed

    public static func content(for track: MusicTrack?) -> NowPlayingExtraInfo? {
        guard let track else { return nil }
        if let t = TrackTags.normalizedLyrics(track.lyrics) { return .lyrics(t) }
        return track.lyricsUnavailable ? .loadFailed : nil
    }
}

/// 使用者要求的擴充：nano 6 歌詞頁移植. The nano 7 firmware has no lyrics screen; this
/// carries the nano 6 one (`NowPlaying_Screen_ExtraInfo`) into nano 7 Now Playing.
/// nano 6 rules kept: the page exists only when the song has lyrics (user guide
/// p.20; nano 6 SilverDB has no "no lyrics" string), it is reached by swiping left
/// past the controls and left by swiping right, and it slides ±240 px, linear,
/// 270 ms (`NowPlaying_ExtraInfo_Transitions`). The nano 7 entry gesture has no
/// firmware evidence: a left swipe over the artwork, mirroring nano 6.
public enum PlayerLyricsPage {
    /// Linear slide time, seconds (nano 6 `NowPlaying_ExtraInfo_Transitions`, audit N6).
    public static let slideSeconds = 0.27
    /// Least horizontal travel, in points, for the swipe to count (inferred).
    public static let minTravel = 40.0

    /// The lyrics to show, or nil when the song has none (then there is no page).
    public static func content(_ lyrics: String?) -> String? { TrackTags.normalizedLyrics(lyrics) }

    public static func isOpenSwipe(dx: Double, dy: Double) -> Bool {
        dx <= -minTravel && abs(dx) > abs(dy) * 1.5
    }

    public static func isCloseSwipe(dx: Double, dy: Double) -> Bool {
        dx >= minTravel && abs(dx) > abs(dy) * 1.5
    }
}

#if !CLIO_STORE
public typealias Nano7LyricsPage = PlayerLyricsPage
#endif
