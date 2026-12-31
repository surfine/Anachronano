import Foundation
import NanoOnWatchCore

/// Debug-only launch arguments used for screenshots and previews. In Release
/// builds every property returns its default and the arguments are ignored.
nonisolated enum ClioDebug {
    static var isDemo: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioDemo")
        #else
        false
        #endif
    }

    /// The cover `-clioDemoArt` names: an absolute path, or a file name in
    /// the app's Documents folder (on a device, copied there with devicectl).
    static func demoArt(at path: String) -> ClioImage? {
        if path.hasPrefix("/") { return ClioImage(contentsOfFile: path) }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return ClioImage(contentsOfFile: documents.appending(path: path).path)
    }

    #if DEBUG
    /// What a recognizer heard, as JSON, for the simulator, which has none
    /// (`-clioHeardWords /path/heard.json`). The song's own times are dropped then.
    static let heardWords: [LyricsAligner.Word]? = UserDefaults.standard.string(forKey: "clioHeardWords")
        .flatMap { try? Data(contentsOf: URL(filePath: $0)) }.flatMap { try? JSONDecoder().decode([LyricsAligner.Word].self, from: $0) }
    #endif

    /// The light moves even with Reduce Motion on, to measure its cost on a
    /// phone that has the setting on (`-clioIgnoreReduceMotion YES`).
    /// Measurement arm for the ambient light (`-clioAmbientLevel 1`): one
    /// notch weaker, the drift at 15 fps and no dots in front of the cover.
    /// 0, the default, is the light as it ships.
    static var ambientLevel: Int {
        #if DEBUG
        UserDefaults.standard.integer(forKey: "clioAmbientLevel")
        #else
        0
        #endif
    }

    /// Keeps the screen from locking during a long energy recording
    /// (`-clioKeepAwake YES`).
    static var keepsAwake: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioKeepAwake")
        #else
        false
        #endif
    }

    static var ignoresReduceMotion: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioIgnoreReduceMotion")
        #else
        false
        #endif
    }

    /// With `-clioNowPlaying`, the song plays but the home screen stays in
    /// front (`-clioStayHome YES`), to measure the light behind the words.
    static var staysHome: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioStayHome")
        #else
        false
        #endif
    }

    /// As if it were Christmas (`-clioChristmas YES`): a demo has no season.
    static var christmas: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioChristmas")
        #else
        false
        #endif
    }

    static var route: String? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "clioRoute")
        #else
        nil
        #endif
    }

    /// A Chinese news transcript for whatever episode plays (`-clioTranscriptDemo YES`).
    static var transcriptDemo: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioTranscriptDemo")
        #else
        false
        #endif
    }

    /// The stream every demo station plays (`-clioRadioURL http://127.0.0.1:…`).
    static var radioURL: String? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "clioRadioURL")
        #else
        nil
        #endif
    }

    /// Opens music search with this query, field not focused (`-clioSearch op92`).
    static var searchQuery: String? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "clioSearch")
        #else
        nil
        #endif
    }

    /// Opens music search this many seconds after the music page appears
    /// (`-clioSearchAfter 0.3`), also while the page is still arriving. The
    /// search page then says how often it was drawn (`clio.searchDraws`).
    static var searchAfter: Double? {
        #if DEBUG
        UserDefaults.standard.object(forKey: "clioSearchAfter") == nil ? nil : UserDefaults.standard.double(forKey: "clioSearchAfter")
        #else
        nil
        #endif
    }

    static var nowPlaying: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioNowPlaying")
        #else
        false
        #endif
    }

    /// Adds this many made-up songs to the demo library, to check long lists
    /// (`-clioDemoSongs 5000`).
    static var demoSongs: Int {
        #if DEBUG
        UserDefaults.standard.integer(forKey: "clioDemoSongs")
        #else
        0
        #endif
    }

    /// Index of the demo song Now Playing starts on (`-clioDemoTrack 18`).
    static var demoTrack: Int {
        #if DEBUG
        UserDefaults.standard.integer(forKey: "clioDemoTrack")
        #else
        0
        #endif
    }

    /// Where the demo song starts, in seconds (`-clioDemoElapsed 0`); 106 when not set.
    static var demoElapsed: TimeInterval {
        #if DEBUG
        UserDefaults.standard.object(forKey: "clioDemoElapsed") == nil ? 106 : UserDefaults.standard.double(forKey: "clioDemoElapsed")
        #else
        106
        #endif
    }

    /// `-clioSkipTitleTip YES` (with `-clioResetTips`): start Now Playing's
    /// tips at the lyrics one, for its screenshot.
    static var skipsTitleTip: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioSkipTitleTip")
        #else
        false
        #endif
    }

    /// `-clioResetTips YES`: clear TipKit's record and show every tip.
    static var resetTips: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioResetTips")
        #else
        false
        #endif
    }

    static var lyrics: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioLyrics")
        #else
        false
        #endif
    }

    static var secondTab: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioSecondTab")
        #else
        false
        #endif
    }

    static var clockDemo: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioClockDemo")
        #else
        false
        #endif
    }

    static var photosDemo: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioPhotosDemo")
        #else
        false
        #endif
    }

    static var settingValue: String? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "clioSetting")
        #else
        nil
        #endif
    }

    /// Screenshot helper: open the library straight on a category (1 = albums).
    static var libraryCategory: Int? {
        #if DEBUG
        guard let s = UserDefaults.standard.string(forKey: "clioLibraryCategory") else { return nil }
        if let n = Int(s) { return n }
        switch s {
        case "songs": return 0
        case "albums": return 1
        case "artists": return 2
        case "playlists": return 3
        case "genres": return 4
        case "composers": return 5
        default: return nil
        }
        #else
        nil
        #endif
    }

    /// Screenshot helper: start the demo playback paused.
    static var paused: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioPaused")
        #else
        false
        #endif
    }

    /// Screenshot helper: open the Booklet straight on a page (0 = Contents, 1+ = Lyrics, last = Colophon).
    static var bookletPage: Int? {
        #if DEBUG
        guard let s = UserDefaults.standard.string(forKey: "clioBookletPage") else { return nil }
        return Int(s)
        #else
        nil
        #endif
    }

    /// Adds a test trigger on the presented cover (`-clioToastDemo YES`),
    /// for the UI test that warns a toast really lands above Now Playing.
    static var toastDemo: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioToastDemo")
        #else
        false
        #endif
    }

    /// Adds a button on the presented cover that does what ⇧⌘N does
    /// (`-clioShortcutDemo YES`): the iPhone simulator passes no keyboard
    /// shortcuts to the app.
    static var shortcutDemo: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "clioShortcutDemo")
        #else
        false
        #endif
    }

    /// 補充 1 simulator stand-in for the system Music player: "system", "own"
    /// or "switchBack". Compiled out of Release builds completely.
    static var systemDemo: String? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "clioSystemDemo")
        #else
        nil
        #endif
    }
}
