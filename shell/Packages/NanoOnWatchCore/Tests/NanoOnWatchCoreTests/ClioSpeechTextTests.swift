import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Clio speech text")
struct ClioSpeechTextTests {

    // MARK: Chinese sentence splitting

    @Test("CJK splitting keeps numeral + classifier and function words whole")
    func cjkStickyBoundaries() {
        let sentence = "很多人以为鱼肉当中有一" +
            "种重要的营养成分叫做Omega三脂肪酸它对改善皮肤状态都" +
            "成为了商家推销保健品的噱头所以大家要理性看待"
        let cues = ClioTranscriptFormatter.splitIntoSentences([
            PodcastCue(start: 0, end: 20, text: sentence),
        ])
        let normalized = ClioTranscriptFormatter.normalizeTerms(sentence)
        #expect(normalized.contains("Omega3"))
        #expect(cues.count > 1)
        #expect(cues.map(\.text).joined() == normalized)
        let rules = ClioSpeechTextRules.self
        for (prev, next) in zip(cues, cues.dropFirst()) {
            let last = prev.text.last!
            let first = next.text.first!
            // Never cut between a numeral and its classifier.
            #expect(!(rules.numerals.contains(last) && rules.classifiers.contains(first)))
            // Never leave a dangling function word at the end of a chunk.
            #expect(!rules.danglingEndings.contains(last))
            // Never start a chunk with a particle / 之一 / 等等.
            #expect(!rules.danglingStarts.contains(first))
            #expect(!next.text.hasPrefix("之一"))
            #expect(!next.text.hasPrefix("等等"))
        }
        // The two reported phrases must not be broken across chunks.
        #expect(!cues.contains { $0.text.hasSuffix("鱼肉当中有一") })
        #expect(!cues.contains { $0.text.hasSuffix("改善皮肤状态都") })
    }

    @Test("CJK splitting protects every boundary invariant on a longer paragraph")
    func cjkStickyBoundariesLongParagraph() {
        let sentence = "我们每个人都应该知道鱼肉当中有一" +
            "种重要的营养成分它对改善皮肤状态都" +
            "成为了商家推销的理由同时也让很多消费者" +
            "在挑选产品的时候感到非常困惑和犹豫不决"
        let cues = ClioTranscriptFormatter.splitIntoSentences([
            PodcastCue(start: 0, end: 30, text: sentence),
        ])
        #expect(cues.count > 1)
        #expect(cues.map(\.text).joined() == sentence)
        let rules = ClioSpeechTextRules.self
        for (prev, next) in zip(cues, cues.dropFirst()) {
            let last = prev.text.last!
            let first = next.text.first!
            #expect(!(rules.numerals.contains(last) && rules.classifiers.contains(first)))
            #expect(!rules.danglingEndings.contains(last))
            #expect(!rules.danglingStarts.contains(first))
        }
    }

    @Test("Omega三 normalizes to Omega3 but Chinese phrases stay untouched")
    func normalizesLatinTermNumerals() {
        #expect(ClioTranscriptFormatter.normalizeTerms("鱼肉中含有Omega三脂肪酸") == "鱼肉中含有Omega3脂肪酸")
        #expect(ClioTranscriptFormatter.normalizeTerms("Omega三") == "Omega3")
        #expect(ClioTranscriptFormatter.normalizeTerms("Omega三是一种营养成分") == "Omega3是一种营养成分")
        // Followed by a classifier or another numeral: part of a Chinese phrase, leave alone.
        #expect(ClioTranscriptFormatter.normalizeTerms("维生素B三种") == "维生素B三种")
        #expect(ClioTranscriptFormatter.normalizeTerms("COVID十九") == "COVID十九")
        #expect(ClioTranscriptFormatter.normalizeTerms("A.I.N.Y.") == "A.I.N.Y.")
        #expect(ClioTranscriptFormatter.normalizeTerms("Vitamin C十") == "Vitamin C10")
    }

    @Test("Term normalization runs inside splitIntoSentences")
    func splitNormalizesTerms() {
        let cues = ClioTranscriptFormatter.splitIntoSentences([
            PodcastCue(start: 0, end: 5, text: "今天聊聊Omega三"),
        ])
        #expect(cues.map(\.text) == ["今天聊聊Omega3"])
    }

    // MARK: Language detection

    @Test("Mixed Traditional Chinese and Latin lyrics stay Chinese (A.I.N.Y. case)")
    func mixedChineseLatinIsChineseNotIndonesian() {
        let lyric = """
        OH 給你我的心 為什麼你卻給了我孤寂
        A.I.N.Y. 愛你 愛你 愛你 愛你 愛你
        就算愛你到底 也不後悔
        鄧紫棋 A.I.N.Y.
        """
        let detected = ClioLanguageDetector.detect(lyric)
        #expect(detected == "zh-Hant")
        #expect(detected != "id")
        #expect(detected != "ms")
    }

    @Test("Simplified Chinese is detected as zh-Hans")
    func simplifiedChinese() {
        let text = "我们一起来到这片美丽的草原，看着天空中的白云和远方的山"
        #expect(ClioLanguageDetector.detect(text) == "zh-Hans")
    }

    @Test("Japanese kana dominates over kanji")
    func japanese() {
        let text = "君のことが好きです。今日も会いたいと思っているよ。"
        #expect(ClioLanguageDetector.detect(text) == "ja")
    }

    @Test("Korean hangul is detected as ko")
    func korean() {
        let text = "사랑해요 오늘도 너를 생각하면서 하루를 보내요"
        #expect(ClioLanguageDetector.detect(text) == "ko")
    }

    @Test("English lyrics fall back to en")
    func english() {
        let text = "Come together, right now, over me"
        #expect(ClioLanguageDetector.detect(text) == "en")
    }

    // MARK: Context-aware translation chunking

    @Test("Batches split on blank-line stanzas and keep original indices")
    func batchesByStanza() {
        let lines = ["first line", "second line", "", "third line", "fourth line"]
        let batches = ClioTranslationChunker.batches(for: lines)
        #expect(batches.count == 2)
        #expect(batches[0].indices == [0, 1])
        #expect(batches[0].sourceText == "first line\nsecond line")
        #expect(batches[1].indices == [3, 4])
        #expect(batches[1].sourceText == "third line\nfourth line")
    }

    @Test("Batches cap at eight lines when there are no blank lines")
    func batchesCapLineCount() {
        let lines = (0..<10).map { "line \($0)" }
        let batches = ClioTranslationChunker.batches(for: lines)
        #expect(batches.count == 2)
        #expect(batches[0].indices == Array(0..<8))
        #expect(batches[1].indices == [8, 9])
    }

    @Test("Translated lines map back to their original indices when counts match")
    func splitMapsMatchingLines() {
        let lines = ["Come together", "Right now", "Over me"]
        let batch = ClioTranslationChunker.batches(for: lines)[0]
        let translated = "一起来吧\n就是现在\n来到我身边"
        let mapped = ClioTranslationChunker.split(translated, for: batch)
        #expect(mapped == [0: "一起来吧", 1: "就是现在", 2: "来到我身边"])
    }

    @Test("Line-count mismatch returns nil so the caller falls back per line")
    func splitMismatchReturnsNil() {
        let lines = ["Come together", "Right now", "Over me"]
        let batch = ClioTranslationChunker.batches(for: lines)[0]
        #expect(ClioTranslationChunker.split("一起来吧 就是现在\n来到我身边", for: batch) == nil)
        #expect(ClioTranslationChunker.split("只有一行", for: batch) == nil)
    }

    @Test("Short lines carry the previous line as context in fallback requests")
    func fallbackRequestsAddContextForShortLines() {
        let lines = ["Come together", "Right", "Over me"]
        let batch = ClioTranslationChunker.batches(for: lines)[0]
        let requests = ClioTranslationChunker.fallbackRequests(for: batch, allLines: lines)
        #expect(requests.count == 3)
        #expect(requests[0].contextLines == 0)
        #expect(requests[0].sourceText == "Come together")
        // "Right" is a single word: previous line is attached as context.
        #expect(requests[1].index == 1)
        #expect(requests[1].contextLines == 1)
        #expect(requests[1].sourceText == "Come together\nRight")
        // "Over me" is also two words: it carries the previous line too.
        #expect(requests[2].contextLines == 1)
        #expect(requests[2].sourceText == "Right\nOver me")
    }

    @Test("Fallback extraction takes the translated target line from context responses")
    func fallbackExtraction() {
        #expect(ClioTranslationChunker.extractLine("Come together\n对\n", contextLines: 1) == "对")
        #expect(ClioTranslationChunker.extractLine("对", contextLines: 1) == "对")
        #expect(ClioTranslationChunker.extractLine("对\n", contextLines: 0) == "对")
        #expect(ClioTranslationChunker.extractLine("   ", contextLines: 0) == nil)
    }
}
