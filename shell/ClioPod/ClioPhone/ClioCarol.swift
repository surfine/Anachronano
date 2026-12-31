import NanoOnWatchCore
import SwiftUI

/// The Christmas song that comes with ClioPod: "Jingle Bells" (James Pierpont,
/// 1857, in the public domain), arranged for the app, with its words in time.
///
/// It is a present, so it never joins the listener's own library: from December
/// to Epiphany it waits first in QuickPlay until it is opened or put away, and
/// after that it is one of the songs played last. Settings › About has it all year.
@MainActor @Observable
final class ClioCarol {
    static let shared = ClioCarol()

    static let id = ImportedSongLibrary.idPrefix + "cliopod-jingle-bells"

    static let file = resource("m4a")

    private static func resource(_ type: String) -> URL? {
        Bundle.main.url(forResource: "jingle-bells", withExtension: type, subdirectory: "Carol")
    }

    /// Its tags, as the player and the lyrics page read them for a song file.
    static let song = ImportedSong(
        id: id, storedName: "jingle-bells.m4a", originalName: "jingle-bells.m4a",
        title: "Jingle Bells", artist: "ClioPod", album: "Merry Christmas", duration: 73.4,
        byteCount: 0, contentHash: "", addedAt: .distantPast, genre: "Holiday",
        composer: "James Pierpont", year: 2026,
        lyrics: words)

    private static let words: String? = {
        let lrc = resource("lrc").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        #if DEBUG
        if ClioDebug.heardWords != nil { return lrc.map { TimedLyrics.parse($0).text } }
        #endif
        return lrc
    }()

    static let entry = ImportedSongLibrary.entry(for: song)

    static let cover = resource("jpg").flatMap { UIImage(contentsOfFile: $0.path) }

    /// The Christmas (counted by the year it began) whose present was opened.
    private var opened = UserDefaults.standard.integer(forKey: "clioCarol.opened")

    /// 1 December to 6 January, wherever the listener is.
    nonisolated static func christmas(at date: Date, in zone: TimeZone = .current) -> Int? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = day.year, let month = day.month, let day = day.day else { return nil }
        return month == 12 ? year : month == 1 && day <= 6 ? year - 1 : nil
    }

    /// The present is waiting.
    var isWaiting: Bool {
        guard Self.file != nil, !ClioDebug.isDemo || ClioDebug.christmas,
              let year = Self.christmas(at: ClioDebug.christmas ? Self.eve : .now) else { return false }
        return opened < year
    }

    func open() {
        guard let year = Self.christmas(at: ClioDebug.christmas ? Self.eve : .now), opened < year else { return }
        opened = year
        if !ClioDebug.isDemo { UserDefaults.standard.set(year, forKey: "clioCarol.opened") }
    }

    /// Stands in for today in a demo (`-clioChristmas YES`).
    private static let eve = Date(timeIntervalSince1970: 1_798_113_600)
}

/// The present in QuickPlay: the song's cover, first in the row.
struct ClioCarolTile: View {
    let runtime: ClioRuntime
    let side: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let content = ClioQuickplayItem.Content.music(ClioCarol.entry)
        Button {
            guard !ClioQuickplay.shared.pulling else { return }
            open { runtime.playQuickplay(ClioQuickplayItem(content: content)) }
        } label: {
            ClioQuickplayCover(runtime: runtime, item: ClioQuickplayItem(content: content))
                .frame(width: side, height: side)
                .contentShape(.rect)
        }
        .buttonStyle(ClioPressFade())
        .contextMenu {
            Button(String(localized: "Remove"), systemImage: "minus.circle") { open {} }
        }
        .accessibilityLabel(Text(verbatim: [String(localized: "Merry Christmas"), ClioCarol.song.title]
            .joined(separator: ", ")))
        .accessibilityIdentifier("clio.carol")
    }

    private func open(_ then: () -> Void) {
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) {
            ClioCarol.shared.open()
            then()
        }
    }
}
