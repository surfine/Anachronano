import Foundation
import Testing
@testable import NanoOnWatchCore

/// Ticket H: after-change performance budgets on the 50,000-song synthetic library.
/// Thresholds are part of the test: a regression that blocks the main thread past
/// 100 ms, a search keystroke past 100 ms, or a second launch slower than the
/// budget fails the suite.
/// These measurements share the main actor with the "before" baseline, so they
/// live in the same serialized suite (an extension of it) and never overlap with
/// the baseline's main-thread work in a full `swift test` run.
extension Nano7ScaleBaselineTests {
    @MainActor
    @Test("After-change measurements and budgets")
    func afterBudgets() async throws {
        let mainThreadStallLimitMs: Double = 100
        let searchKeystrokeLimitMs: Double = 100
        let lib = Nano7SyntheticLibrary.generate()
        let songs = lib.songs
        var samples: [Nano7ScaleSample] = []

        // Menu: static rows, never waits for the library.
        let (menuRows, menuSample) = await Nano7ScaleMetrics.measure("選單出現（改後）", note: "Music 選單列不等待曲庫；只有 9 列標題") {
            Nano7MusicCategory.menu(hasNowPlaying: false).map(\.englishTitle).count
        }
        #expect(menuRows == 9)
        #expect(menuSample.durationMs < 100)
        samples.append(menuSample)

        // First launch: full index built off the main thread.
        let (index, buildSample) = await Nano7ScaleMetrics.measureBackground("第一次啟動索引建立（改後）", note: "Nano7LibraryIndex.build 在背景執行緒建立完整索引（Songs/Genres/Composers/Compilations/搜尋/A–Z 分段）") {
            Nano7LibraryIndex.build(songs: songs)
        }
        #expect(buildSample.stallOverIdleMs < mainThreadStallLimitMs)
        #expect(index.songs.count == 50_000)
        samples.append(buildSample)

        // Cache file: save then load (second launch uses the file directly).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nano7-scale-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Nano7LibraryIndexFileStore(directory: dir)
        let (_, saveSample) = await Nano7ScaleMetrics.measureBackground("索引快取寫入（改後）", note: "二進位 plist 存檔") {
            _ = try? store.save(index)
        }
        #expect(saveSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(saveSample)
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: store.url.path)[.size] as? Int) ?? 0
        let (cached, loadSample) = await Nano7ScaleMetrics.measureBackground("第二次啟動讀取快取（改後）", note: "直接解碼快取索引（檔案 \(fileSize / 1024) KB）") {
            store.load(matching: index.signature)
        }
        #expect(loadSample.stallOverIdleMs < mainThreadStallLimitMs)
        #expect(cached?.songs.count == 50_000)
        #expect(cached?.signature == index.signature)
        #expect(loadSample.durationMs < 5_000)
        samples.append(loadSample)
        #expect(cached?.genres == index.genres)
        #expect(cached?.searchTitles == index.searchTitles)

        // List open: lists are already built; the main thread only reads them.
        let (genreRows, genresSample) = await Nano7ScaleMetrics.measure("Genres 列表開啟（改後）", note: "直接讀快取索引的 400 列（不重新分組）") {
            index.genres.count
        }
        #expect(genreRows <= 401)
        #expect(genresSample.durationMs < mainThreadStallLimitMs)
        #expect(genresSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(genresSample)

        let (composerRows, composersSample) = await Nano7ScaleMetrics.measure("Composers 列表開啟（改後）", note: "直接讀快取索引的作曲家列") {
            index.composers.count
        }
        #expect(composerRows > 0)
        #expect(composersSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(composersSample)

        let (compilationRows, compilationsSample) = await Nano7ScaleMetrics.measure("Compilations 列表開啟（改後）", note: "直接讀快取索引的合輯列") {
            index.compilations.count
        }
        #expect(compilationRows > 0)
        #expect(compilationsSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(compilationsSample)

        // A–Z index bar: 27 letter jumps from precomputed sections.
        let (jumped, jumpSample) = await Nano7ScaleMetrics.measure("A–Z 索引拖曳 27 次（改後）", note: "預先算好的分段，O(1) 跳列") {
            var sum = 0
            for letter in Nano7SectionIndex.letters {
                sum += Nano7NanoList.row(for: letter, sections: index.songSections, rowCount: index.songs.count) ?? 0
            }
            return sum
        }
        #expect(jumped > 0)
        #expect(jumpSample.durationMs < searchKeystrokeLimitMs)
        #expect(jumpSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(jumpSample)

        // Incremental update when the library changes.
        var changed = songs
        changed.removeFirst(20)
        for i in 0..<20 {
            let at = 100 + i * 31
            changed[at].title += " (New)"
            changed[at].genre = i % 2 == 0 ? "Fresh Genre" : changed[at].genre
            changed[at].composer = i % 3 == 0 ? "Fresh Composer" : changed[at].composer
            changed[at].isDownloaded = !(changed[at].isDownloaded ?? true)
        }
        for i in 0..<20 {
            changed.append(MusicEntry(id: "fresh-\(i)", kind: .song, title: "Fresh Song \(i)",
                                      artist: "Fresh Artist \(i % 4)", album: "Fresh Album \(i % 3)",
                                      trackNumber: 1, isLibrary: true, genre: "Fresh Genre", composer: "Fresh Composer",
                                      isDownloaded: true))
        }
        let changedSongs = changed
        let (incrementalIndex, incrementalSample) = await Nano7ScaleMetrics.measureBackground("曲庫變更增量更新（改後）", note: "移除 20、編輯 20、新增 20；只重算有變的歌曲") {
            Nano7LibraryIndex.incremental(from: index, songs: changedSongs)
        }
        #expect(incrementalSample.stallOverIdleMs < mainThreadStallLimitMs)
        #expect(incrementalIndex.songs.count == changed.count)
        #expect(incrementalIndex.genres.contains { $0.title == "Fresh Genre" })
        #expect(incrementalIndex.geniusUnavailableCheck == false)
        samples.append(incrementalSample)

        // Genius: background context + playlist, cached by seed and library signature.
        let signature = index.signature
        let cache = Nano7MusicComputeCache()
        let seed = index.songs[123]
        let (firstGenius, geniusSample) = await Nano7ScaleMetrics.measureBackground("Genius 播放列表首次（改後）", note: "在背景建立摺疊鍵 context 並算 25 首；主執行緒不參與") {
            let context = await cache.geniusContext(signature: signature) { Nano7GeniusContext(library: index.songs) }
            return await cache.geniusOutcome(seed: seed, variation: 0, signature: signature) {
                Nano7Genius.playlist(seed: seed, context: context)
            }
        }
        #expect(firstGenius.computed)
        if case .playlist = firstGenius.outcome {} else { Issue.record("Genius should find a playlist on 50k songs") }
        #expect(geniusSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(geniusSample)
        let (cachedGenius, cachedGeniusSample) = await Nano7ScaleMetrics.measureAsync("Genius 回同一首種子（改後）", note: "快取命中，不重算") {
            await cache.geniusOutcome(seed: seed, variation: 0, signature: signature) {
                Issue.record("Genius cache miss for the same seed")
                return .unavailable
            }
        }
        #expect(!cachedGenius.computed && cachedGenius.outcome == firstGenius.outcome)
        #expect(cachedGeniusSample.durationMs < searchKeystrokeLimitMs)
        #expect(cachedGeniusSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(cachedGeniusSample)

        // Genius Mixes: background, cached by signature.
        let (mixes, mixesSample) = await Nano7ScaleMetrics.measureBackground("Genius Mixes 首次（改後）", note: "在背景用索引歌曲分組並快取") {
            await cache.mixes(signature: signature) { Nano7GeniusMix.mixes(index: index) }
        }
        #expect(mixes.computed && !mixes.mixes.isEmpty)
        #expect(mixesSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(mixesSample)
        let (cachedMixes, cachedMixesSample) = await Nano7ScaleMetrics.measureAsync("Genius Mixes 第二次（改後）", note: "快取命中") {
            await cache.mixes(signature: signature) {
                Issue.record("mixes cache miss")
                return []
            }
        }
        #expect(!cachedMixes.computed)
        #expect(cachedMixesSample.durationMs < searchKeystrokeLimitMs)
        #expect(cachedMixesSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(cachedMixesSample)

        // Search: every keystroke on the main thread under 100 ms.
        let terms = ["s", "so", "song", "song 0499", "夜", "🎧", "the", "artist 0042", "album 0100", "zzzzzz"]
        var worstSearch = 0.0
        for term in terms {
            let (hits, sample) = await Nano7ScaleMetrics.measure("搜尋「\(term)」（改後）", note: "預先摺疊的搜尋鍵，主執行緒掃描") {
                index.search(term, limit: 50)
            }
            #expect(!hits.isEmpty || term == "zzzzzz")
            #expect(sample.durationMs < searchKeystrokeLimitMs, "search \(term): \(sample.durationMs) ms")
            #expect(sample.stallOverIdleMs < mainThreadStallLimitMs)
            worstSearch = max(worstSearch, sample.durationMs)
            samples.append(sample)
        }

        // Shuffle All: first random song immediately from the lazy sequence.
        let (shuffleIndices, shuffleSample) = await Nano7ScaleMetrics.measure("隨機播放全部起播（改後）", note: "Nano7ShuffleCursor 延遲隨機序列，只算前 25 首") {
            var cursor = Nano7ShuffleCursor(count: index.songs.count, seed: 0x1234)
            return (0..<25).compactMap { _ in cursor.nextIndex() }
        }
        #expect(shuffleIndices.count == 25 && Set(shuffleIndices).count == 25)
        #expect(shuffleSample.durationMs < searchKeystrokeLimitMs)
        #expect(shuffleSample.stallOverIdleMs < mainThreadStallLimitMs)
        samples.append(shuffleSample)

        let report = Nano7ScaleReport(title: "工單 H：50,000 首合成曲庫（改後）", date: "2026-12-19", samples: samples)
        let outDir = Nano7ScaleMetrics.defaultBenchDirectory()
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        try report.encoded().write(to: outDir.appendingPathComponent("metrics-after.json"))
        print("\nAFTER METRICS (worst search \(String(format: "%.1f", worstSearch)) ms, cache file \(fileSize / 1024) KB)\n" + report.markdown)
    }
}

private extension Nano7LibraryIndex {
    /// Keeps the incremental assertions readable: the index never claims Genius is
    /// unavailable by itself; included so a broken patch (missing songs) fails here.
    var geniusUnavailableCheck: Bool {
        songs.count != searchTitles.count || genres.isEmpty
    }
}
