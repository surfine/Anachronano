import Foundation
import Testing
@testable import NanoOnWatchCore

// The texts here were written for the tests; none is from a song.
@Suite("Lyrics in Latin letters, credits and translation")
struct LyricsScriptTests {
    @Test(arguments: [
        ("jin tian de tian qi hen hao wo men yi qi qu gong yuan zou zou kan kan hua cao shu mu he xiao niao", LyricsRomanization.chinese),
        ("Jīntiān de tiānqì hěn hǎo wǒmen yìqǐ qù gōngyuán zǒu zǒu kàn kàn huācǎo shùmù hé xiǎo niǎo", .chinese),
        ("gam1 jat6 tin1 hei3 hou2 hou2 ngo5 dei6 jat1 cai4 heoi3 gung1 jyun2 haang4 haang4", .chinese),
        ("kyou wa tenki ga ii kara kimi to kouen ni iku sono ato kono michi wo aruite boku no koto wo hanasu", .japanese),
        ("oneul nalssiga joeunikka uri gachi gongwone gaja naega neoreul gidarilge geu gireul geotgo sipeo eoneu nal", .korean),
    ]) func findsRomanizedText(text: String, kind: LyricsRomanization) {
        #expect(LyricsRomanization.detect(text) == kind)
    }

    @Test(arguments: [
        "The weather is fine today so we can go to the park and look at the trees, you and me, on the long way home",
        "He can sing, she can too, we can go in a van to a beach you like, me and you",
        "Oggi il tempo è bello e andiamo insieme al parco per guardare gli alberi, amore mio, solo io e te",
        "Hoy hace buen tiempo y vamos juntos al parque para mirar los árboles, mi amor, tú y yo de la mano",
        "今天的天气很好我们一起去公园走走看看花草树木和小鸟今天的天气很好我们一起去公园走走看看 la la la la",
        "La la la la la la la na na na na na na na la la la la la",
    ]) func leavesOtherTextAlone(text: String) {
        #expect(LyricsRomanization.detect(text) == nil)
    }

    @Test func theSongsOwnScriptWins() throws {
        let pinyin = "jin tian de tian qi hen hao wo men yi qi qu gong yuan zou zou kan kan hua cao shu mu"
        let records: [[String: Any]] = [
            ["artistName": "Someone", "duration": 200.0, "syncedLyrics": "[00:01.00]" + pinyin],
            ["artistName": "某人", "duration": 202.0, "plainLyrics": "今天的天气很好\n我们一起去公园"],
        ]
        let data = try JSONSerialization.data(withJSONObject: records)
        #expect(LRCLIB.pick(data, duration: 200, artist: "Someone")?.lines.first?.text == "今天的天气很好")
    }

    @Test func creditsAreNotSung() {
        let l = TimedLyrics.parse("[00:00.00]Song - Singer\n[00:01.00]Lyricist: A B\n[00:02.00]Arranger：C D\n[00:03.00]词/曲：某人\n[00:04]Lyrics & Music by: E\n[00:12.00]First line\n[00:15.00]She said: go\n[03:00.00]Producer: F")
        #expect(l.lines.map(\.text) == ["First line", "She said: go"])
        #expect(TimedLyrics.parse("作词：甲").lines.count == 1)
    }

    @Test func aRepeatedLineIsTranslatedOnceAndEveryPromptHasTheSong() {
        let lines = ["One line here", "Another line", "Right", "", "Second verse", "Right!", "One line here"]
        let plan = LyricsTranslationPlan(lines: lines, title: "Title", artist: "Singer")
        #expect(plan.stanzas == [[0, 1, 2, 4]] || plan.stanzas == [[0, 1, 2], [4]])
        let prompt = plan.prompt(for: plan.stanzas[0], language: "Simplified Chinese", done: [:])
        #expect(prompt.contains("Title — Singer") && prompt.contains("Second verse") && prompt.contains("3. Right"))
        let out = plan.accept([(1, "1. 第一行"), (2, "第二行"), (3, "对"), (9, "多余")], for: plan.stanzas[0], into: .init(identifier: "zh-Hans"))
        #expect(out == [0: "第一行", 1: "第二行", 2: "对"])
        #expect(plan.spread(out)[5] == "对" && plan.spread(out)[6] == "第一行")
    }

    @Test func aReplyThatCannotBeRightIsRefused() {
        let plan = LyricsTranslationPlan(lines: ["A line of a song here"], title: "", artist: "")
        for bad in ["", "A line of a song here", String(repeating: "很长", count: 80)] {
            #expect(plan.accept([(1, bad)], for: [0], into: .init(identifier: "zh-Hans")).isEmpty)
        }
    }

    @Test func aShortCryIsNotALegalTerm() {
        #expect(LyricsCries.translate("Right!", from: .init(identifier: "en"), to: .init(identifier: "zh-Hans")) == "对")
        #expect(LyricsCries.translate("Right", from: .init(identifier: "en"), to: .init(identifier: "zh-Hant")) == "對")
        #expect(LyricsCries.translate("Right", from: .init(identifier: "en"), to: .init(identifier: "ja")) == nil)
        #expect(LyricsCries.translate("Right here with you", from: .init(identifier: "en"), to: .init(identifier: "zh-Hans")) == nil)
    }
}
