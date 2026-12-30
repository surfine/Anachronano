import Testing
@testable import NanoOnWatchCore

/// Names the recognizer writes by ear, from episodes it got wrong (2026-12-24).
@Suite struct ClioNamesTests {
    /// Each Chinese character and Latin word as one piece; `~` marks an unsure one.
    private func fixed(_ text: String, notes: [String] = []) -> String {
        var tokens: [ClioSpeechToken] = []
        for part in text.split(separator: " ") {
            let unsure = part.hasPrefix("~")
            let word = unsure ? part.dropFirst() : part
            let pieces = ClioSpeechTextRules.containsCJK(String(word)) ? word.map(String.init) : [String(word)]
            for piece in pieces {
                let at = Double(tokens.count) * 0.1
                tokens.append(ClioSpeechToken(text: (ClioSpeechTextRules.containsCJK(piece) ? "" : " ") + piece, start: at, end: at + 0.1, confidence: unsure ? 0.7 : 0.99))
            }
        }
        var lines = ClioTranscriptAssembler(notes: notes)
        lines.append(tokens)
        return lines.cues.map(\.text).joined(separator: " ")
    }

    @Test func modelsAndTheirMakers() {
        let text = fixed("另外在 12 月 21 号 ~Anthope 也把 ~Soni 和 ~Opis 两款模型 升级到了 5.6 版本")
        #expect(text.contains("Anthropic") && text.contains("Sonnet") && text.contains("Opus"), "\(text)")
        let other = fixed("~Anthrockic 也把 ~Sonat 和 ~Opluss 两款模型升级")
        #expect(other.contains("Anthropic") && other.contains("Sonnet") && other.contains("Opus"), "\(other)")
    }

    @Test func rockets() {
        let text = fixed("~Spacex 成功回收 新建 筑推器")
        #expect(text.contains("SpaceX") && text.contains("星舰助推器"), "\(text)")
        #expect(fixed("SpaceX 的新建火箭 从美国升空").contains("星舰火箭"))
        // Without rockets it is what it says.
        #expect(fixed("他在桌面上新建一个文件夹").contains("新建一个"))
        #expect(fixed("城市里的新建筑很多").contains("新建筑"))
    }

    @Test func theNewsSiteIsNotAWeight() {
        let site = fixed("36 克的分析认为"), flour = fixed("加入 36 克的面粉")
        #expect(site.contains("36氪"), "\(site)")
        #expect(flour.contains("36克"), "\(flour)")
        #expect(fixed("同师傅锚定的是中年男性他们买 ~同 器看中的是工艺").hasPrefix("铜师傅锚定的是中年男性他们买铜器"))
        #expect(fixed("根据财心的报道").contains("财新的报道"))
        #expect(fixed("他发了一笔财心里很高兴").contains("财心里"))
    }

    @Test func namesFromTheNotes() {
        let notes = ["Marco Arment and Joanna Stern join the show to talk about visionOS."]
        let text = fixed("Joanna Stern and Marco ~Armand were at ~Vision ~OS", notes: notes)
        #expect(text.contains("Marco Arment") && text.contains("visionOS"), "\(text)")
        #expect(fixed("同师傅锚定的是中年男性", notes: ["铜师傅的生意"]).contains("铜师傅"))
    }

    @Test func nothingAroundANameIsLost() {
        let text = fixed("This week my guest is Jason Snell of ~6 ~colors. We talk about Claude ~Opus, and then ~Mag ~Safe with Marco ~Armand. Then",
                         notes: ["With Six Colors\nThe Talk Show", "Marco Arment"])
        #expect(text == "This week my guest is Jason Snell of Six Colors. We talk about Claude Opus, and then MagSafe with Marco Arment. Then", "\(text)")
    }

    @Test func otherWordsStay() {
        for line in ["The magnum opus of a sonic artist", "She played a sonata at the opera", "We need a strategy for the launch",
                     "Sony makes cameras", "Come together right now"] {
            #expect(fixed(line) == line, "\(fixed(line))")
        }
        #expect(fixed("我用 Sony 的相机拍照").contains("Sony"))
    }
}
