import Testing
@testable import NanoOnWatchCore

@Suite("Clio 1.3 Family Picks parser")
struct ClioV13ModelsTests {
    @Test("Parses Chinese and English prompts into structured queries")
    func parsesPrompts() async {
        let parser = ClioRuleBasedFamilyParser()

        let zh = await parser.parse(prompt: "90年代 國語 溫暖")
        #expect(zh.era == "90s")
        #expect(zh.language == "zh-Hant")
        #expect(zh.mood == "warm")
        #expect(zh.maxResults == 5)
        #expect(zh.requiresSyncedLyrics)

        let hk = await parser.parse(prompt: "80s cantonese calm")
        #expect(hk.era == "80s")
        #expect(hk.language == "zh-HK")
        #expect(hk.mood == "calm")

        let jp = await parser.parse(prompt: "日文 輕快")
        #expect(jp.era == nil)
        #expect(jp.language == "ja")
        #expect(jp.mood == "upbeat")
    }

    @Test("Enforces safe result count bounds")
    func clampsLimit() {
        let low = ClioFamilySongQuery(maxResults: 0)
        let high = ClioFamilySongQuery(maxResults: 99)
        #expect(low.maxResults == 1)
        #expect(high.maxResults == 10)
    }
}
