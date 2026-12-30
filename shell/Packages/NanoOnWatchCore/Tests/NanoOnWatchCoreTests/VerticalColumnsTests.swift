import Testing
@testable import NanoOnWatchCore

@Suite struct VerticalColumnsTests {
    private func text(_ columns: [[VerticalColumns.Glyph]]) -> [String] {
        columns.map { $0.map { g in switch g { case let .upright(s): s; case let .turned(s): "<\(s)>"; case .pause: " " } }.joined() }
    }

    @Test func phrasesStartNewColumns() {
        #expect(text(VerticalColumns.columns("末班車把燈 一格一格關掉", rows: 7)) == ["末班車把燈", "一格一格關掉"])
        #expect(text(VerticalColumns.columns("晴天，是一個長長的下午。", rows: 5)) == ["晴天", "是一個", "長長的下午"])
    }

    @Test func aLongPhraseGoesOnBetweenWords() {
        let line = "我把傘留在家裡的門邊"
        #expect(text(VerticalColumns.columns(line, rows: 6)) == ["我把傘留在", "家裡的門邊"])
        #expect(text(VerticalColumns.columns(line, rows: 3)) == ["我把傘", "留在", "家裡的", "門邊"])
        #expect(text(VerticalColumns.columns("晴天是一個長長的下午", rows: 6)) == ["晴天是一個", "長長的下午"])
        #expect(text(VerticalColumns.columns("風乾了衣服也吹散了告別", rows: 6)) == ["風乾了衣服", "也吹散了告別"])
    }

    @Test(arguments: 3...12) func everyCharacterIsSetOnceAndNoneAlone(rows: Int) {
        for line in ["我把傘留在家裡的門邊", "晴天是一個長長的下午", "你說今天會是好天氣？", "君の名は希望と今知った", "把沒說完的話交給季節"] {
            let columns = VerticalColumns.columns(line, rows: rows)
            #expect(text(columns).joined() == line)
            #expect(columns.allSatisfy { $0.count <= rows && $0.count > 1 }, "\(rows) \(text(columns))")
            #expect(columns.count == (line.count + rows - 1) / rows)
        }
    }

    @Test func latinLiesOnItsSide() {
        #expect(text(VerticalColumns.columns("我說 Hello world 你好", rows: 12)) == ["我說", "<Hello world>", "你好"])
        #expect(text(VerticalColumns.columns("我愛OK繃", rows: 8)) == ["我愛<OK>繃"])
        #expect(text(VerticalColumns.columns("コーヒー", rows: 8)) == ["コ<ー>ヒ<ー>"])
        #expect(text(VerticalColumns.columns("「再見」", rows: 8)) == ["﹁再見﹂"])
    }

    @Test func longLatinIsCutBetweenWords() {
        let c = VerticalColumns.columns("listening for the slow repeat", rows: 6)
        #expect(c.allSatisfy { $0.reduce(0) { $0 + $1.rows } <= 6 })
        #expect(c.count > 1)
    }

    @Test func whichWay() {
        #expect(VerticalColumns.prefersVertical("長長的下午"))
        #expect(VerticalColumns.prefersVertical("君の名は"))
        #expect(!VerticalColumns.prefersVertical("Open Door"))
        #expect(!VerticalColumns.prefersVertical("사랑해"))
        #expect(!VerticalColumns.prefersVertical("Symphony No. 7 (交響曲)"))
        #expect(!VerticalColumns.prefersVertical(""))
    }

    // MARK: Three columns, whole words (2026-12-24)

    @Test func aTallerColumnKeepsWordsWhole() {
        // Three to a column cuts 風中 in two; the size search looks for one that does not.
        let line = "曾共風中一個她戀過"
        #expect(VerticalColumns.breaksWords(line, rows: 3))
        let tall = (4...9).first { !VerticalColumns.breaksWords(line, rows: $0) }
        #expect(tall != nil)
        #expect(!text(VerticalColumns.columns(line, rows: tall ?? 9)).contains { $0.hasPrefix("中") })
        #expect(VerticalColumns.breaksWords("心甘情願多偉大", rows: 3))
        #expect(text(VerticalColumns.columns("心甘情願多偉大", rows: 4)) == ["心甘情願", "多偉大"])
    }

    @Test func shortPhrasesShareAColumn() {
        let line = "夢想 的事 那裏 都會有"
        #expect(VerticalColumns.columns(line, rows: 6).count == 4)
        #expect(text(VerticalColumns.columns(line, rows: 6, most: 3)) == ["夢想 的事", "那裏", "都會有"])
        // Nothing fits together: left as the lyric has it.
        #expect(VerticalColumns.columns(line, rows: 3, most: 3).count == 4)
    }
}
