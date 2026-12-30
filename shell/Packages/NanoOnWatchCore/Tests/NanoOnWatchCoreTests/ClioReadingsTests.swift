import Testing
@testable import NanoOnWatchCore

@Suite("ClioReadings offline readings (1.1 + 1.3)")
struct ClioReadingsTests {
    private struct StubJyutping: ClioJyutpingProviding {
        func jyutping(for text: String) -> String? {
            text == "你好" ? "nei5 hou2" : nil
        }
    }

    @Test("Off mode or Latin-only text returns nil")
    func skipsWhenNotNeeded() {
        #expect(ClioReadings.reading(for: "Hello world", mode: .pinyin) == nil)
        #expect(ClioReadings.reading(for: "你好", mode: .off) == nil)
        #expect(ClioReadings.reading(for: "你好", mode: .jyutping) == nil)
    }

    @Test("Produces Pinyin and Zhuyin for Traditional Chinese lyrics")
    func convertsChinese() {
        let pinyin = ClioReadings.reading(for: "長長的下午", mode: .pinyin)
        #expect(pinyin != nil)
        #expect(pinyin!.contains("wǔ"))

        #expect(ClioReadings.pinyinToZhuyin("nǐ hǎo shì jiè") == "ㄋㄧˇ ㄏㄠˇ ㄕˋ ㄐㄧㄝˋ")
        #expect(ClioReadings.pinyinToZhuyin("yuè guāng") == "ㄩㄝˋ ㄍㄨㄤ")
        #expect(ClioReadings.pinyinToZhuyin("zhī shi") == "ㄓ ˙ㄕ")
        #expect(ClioReadings.pinyinToZhuyin("qù xū jūn") == "ㄑㄩˋ ㄒㄩ ㄐㄩㄣ")
    }

    @Test("Pairs vertical ruby segments cleanly")
    func rubySegments() {
        let segs = ClioReadings.rubySegments(for: "下午", mode: .zhuyin)
        #expect(segs.count == 2)
        #expect(segs[0].base == "下")
        #expect(segs[0].reading != nil)
    }

    @Test("Handles Furigana, Korean romanization, and pluggable Jyutping")
    func extraLanguages() {
        let jp = ClioReadings.reading(for: "午後", mode: .furigana)
        #expect(jp != nil && !jp!.isEmpty)

        let kr = ClioReadings.reading(for: "안녕", mode: .romanizedKorean)
        #expect(kr != nil && !kr!.isEmpty)

        let hk = ClioReadings.reading(for: "你好", mode: .jyutping, jyutpingProvider: StubJyutping())
        #expect(hk == "nei5 hou2")
    }
}
