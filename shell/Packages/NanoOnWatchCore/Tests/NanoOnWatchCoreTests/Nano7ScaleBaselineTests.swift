import Foundation
import Testing
@testable import NanoOnWatchCore

/// Ticket H: the synthetic 50,000-song library and the "before" measurements.
/// The baseline JSON is saved under `run/ticket-h/baseline-before.json` (and copied
/// into docs/TICKET-H-BASELINE.json) so the after numbers can be compared.
@MainActor
@Suite("Scale: synthetic library and before baseline", .serialized)
struct Nano7ScaleBaselineTests {
    @Test("Synthetic library has the required counts and text mix")
    func syntheticShape() {
        let lib = Nano7SyntheticLibrary.generate()
        let songs = lib.songs.filter { $0.kind == .song }
        #expect(songs.count == 50_000)
        #expect(lib.albums.count == 8_000)
        #expect(lib.artists.count == 5_000)
        #expect(lib.genreNames.count == 400)
        #expect(lib.composerNames.count == 3_000)
        #expect(lib.playlists.count == 500)
        #expect(Set(songs.compactMap(\.genre)).count <= 400)
        #expect(Set(songs.compactMap(\.composer)).count <= 3_000)
        #expect(Set(songs.map(\.album)).count == 8_000)
        // Compilations, missing tags, cloud-only songs, CJK, emoji, long names.
        #expect(songs.contains { $0.isCompilation == true })
        #expect(songs.contains { $0.artist.isEmpty })
        #expect(songs.contains { $0.genre == nil && $0.composer == nil && $0.trackNumber == nil })
        #expect(songs.contains { $0.isDownloaded == false } && songs.contains { $0.isDownloaded == true })
        #expect(songs.contains { $0.title.contains("夜曲") || $0.title.contains("さくら") || $0.title.contains("서울") })
        #expect(songs.contains { $0.title.contains("🎧") || $0.title.contains("🌙") })
        #expect(songs.contains { $0.title.count > 100 })
        #expect(songs.contains { $0.artist.hasPrefix("The ") } && songs.contains { $0.title.hasPrefix("The ") })
        print("synthetic library: \(lib.summary)")
    }

    @Test("Same seed gives the same library")
    func deterministic() {
        let a = Nano7SyntheticLibrary.generate(.init(songCount: 200, albumCount: 40, artistCount: 10,
                                                     genreCount: 8, composerCount: 12, playlistCount: 5))
        let b = Nano7SyntheticLibrary.generate(.init(songCount: 200, albumCount: 40, artistCount: 10,
                                                     genreCount: 8, composerCount: 12, playlistCount: 5))
        #expect(a.songs == b.songs)
        #expect(a.playlistSongs == b.playlistSongs)
    }

    /// Measures the paths the app used before ticket H. Every one of these ran on the
    /// main thread when the user opened Music or a list.
    @Test("Before baseline on 50,000 songs")
    func beforeBaseline() async throws {
        let lib = Nano7SyntheticLibrary.generate()
        let songs = lib.songs
        var samples: [Nano7ScaleSample] = []

        let (sorted, s1) = await Nano7ScaleMetrics.measure("Songs 列表載入（改前）", note: "Nano7LibraryMerge.songs 在主執行緒排序 50k（原 Nano7EntryList.load）") {
            Nano7LibraryMerge.songs(account: songs, imported: ImportedSongLibrary())
        }
        #expect(sorted.count == songs.count)
        samples.append(s1)
        let titles = sorted.map(\.title)

        let (genres, s2) = await Nano7ScaleMetrics.measure("Genres 列表（改前）", note: "Nano7MusicBrowse.genres 每次開啟重算分組與排序") {
            Nano7MusicBrowse.genres(songs, unknown: "Unknown Genre")
        }
        #expect(!genres.isEmpty)
        samples.append(s2)

        let (composers, s3) = await Nano7ScaleMetrics.measure("Composers 列表（改前）", note: "Nano7MusicBrowse.composers 在主執行緒分組與排序") {
            Nano7MusicBrowse.composers(songs, unknown: "Unknown Composer")
        }
        #expect(!composers.isEmpty)
        samples.append(s3)

        let (compilations, s4) = await Nano7ScaleMetrics.measure("Compilations 列表（改前）", note: "Nano7MusicBrowse.compilations 在主執行緒分組與排序") {
            Nano7MusicBrowse.compilations(songs, variousArtists: "Various Artists")
        }
        #expect(!compilations.isEmpty)
        samples.append(s4)

        let (genius, s5) = await Nano7ScaleMetrics.measure("Genius 播放列表（改前）", note: "Nano7Genius.playlist 掃全部 50k 首算相似度（主執行緒）") {
            Nano7Genius.playlist(seed: songs[0], library: songs, catalogAvailable: true)
        }
        if case .playlist = genius {} else { Issue.record("Genius seed should make a playlist") }
        samples.append(s5)

        let (mixes, s6) = await Nano7ScaleMetrics.measure("Genius Mixes（改前）", note: "Nano7GeniusMix.mixes 掃全部 50k 首分組（主執行緒）") {
            Nano7GeniusMix.mixes(songs)
        }
        #expect(!mixes.isEmpty)
        samples.append(s6)

        let (_, s7) = await Nano7ScaleMetrics.measure("A–Z 索引拖曳 27 次（改前）", note: "每次換字母都呼叫 Nano7SectionIndex.row(for:titles:)，對 50k 標題重算 key") {
            var row = 0
            for letter in Nano7SectionIndex.letters {
                row += Nano7SectionIndex.row(for: letter, titles: titles) ?? 0
            }
            return row
        }
        samples.append(s7)

        let (_, s8) = await Nano7ScaleMetrics.measure("Songs 列表 body 篩選（改前）", note: "Nano7EntryList body 每次重畫都 entries.filter(kind == .song)") {
            sorted.filter { $0.kind == .song }.count
        }
        samples.append(s8)

        let (_, s9) = await Nano7ScaleMetrics.measure("隨機播放全部（改前）", note: "Nano7Playback.playShuffled 先建 50k 佇列再洗牌（Nano7PlayQueue）") {
            var q = Nano7PlayQueue(items: songs.map(\.id), startAt: 0)
            q.setShuffle(true)
            return q.currentItemIndex ?? 0
        }
        samples.append(s9)

        let term = "song 0499"
        let (hits, s10) = await Nano7ScaleMetrics.measure("搜尋每次按鍵（改前）", note: "改前沒有本機曲庫搜尋；以 50k 線性 localizedCaseInsensitiveContains 代表（原生分頁 350ms debounce 後呼叫目錄搜尋）") {
            songs.filter { $0.title.localizedCaseInsensitiveContains(term) }
        }
        #expect(!hits.isEmpty)
        samples.append(s10)

        // First launch before: songs sort + every grouping, all main thread.
        let (_, s0) = await Nano7ScaleMetrics.measure("第一次啟動完整載入（改前）", note: "主執行緒排序＋Genres/Composers/Compilations 全部分組（改前 Music 開啟時）") {
            let s = Nano7LibraryMerge.songs(account: songs, imported: ImportedSongLibrary())
            _ = Nano7MusicBrowse.genres(s, unknown: "Unknown Genre")
            _ = Nano7MusicBrowse.composers(s, unknown: "Unknown Composer")
            _ = Nano7MusicBrowse.compilations(s, variousArtists: "Various Artists")
            return s.count
        }
        samples.insert(s0, at: 0)

        let report = Nano7ScaleReport(title: "工單 H：50,000 首合成曲庫（改前基準）", date: "2026-12-19", samples: samples)
        let dir = Nano7ScaleMetrics.defaultBenchDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try report.encoded().write(to: dir.appendingPathComponent("baseline-before.json"))
        print("\nBEFORE BASELINE\n" + report.markdown)
    }
}
