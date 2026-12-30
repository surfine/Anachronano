import Foundation
import Testing
@testable import NanoOnWatchCore

/// What the on-device recognizer returned for three news items read aloud
/// (macOS 27.2, zh_CN): one entry per token, with its length in hundredths of
/// a second. The items are the ones in the 2026-12-22 feedback.
private enum Heard {
    static func tokens(_ s: String) -> [ClioSpeechToken] {
        var at = 0.0
        return s.split(separator: " ").map { part in
            let split = part.lastIndex(of: "/")!
            let length = Double(part[part.index(after: split)...])! / 100
            defer { at += length }
            return ClioSpeechToken(text: String(part[..<split]), start: at, end: at + length)
        }
    }
    static let volkswagen = tokens("""
        大/18 众/12 股/24 东/12 向/24 控/18 股/18 家/24 族/12 施/24 压/18 根/36 据/18 路/18 透/12 社/18 的/12 报/12 道/18 随/48 \
        着/18 大/18 众/18 汽/18 车/18 的/12 经/18 营/12 危/18 机/18 加/24 深/18 部/42 分/18 机/18 构/18 投/24 资/12 者/18 正/24 \
        在/12 加/24 大/12 对/24 保/12 时/24 节/18 和/18 皮/18 耶/18 西/18 两/18 大/18 家/18 族/18 的/18 压/12 力/12 要/36 求/12 \
        他/36 们/12 明/24 确/12 接/30 班/12 计/18 划/18 并/42 且/18 推/24 动/18 公/18 司/18 治/18 理/12 改/18 革/18 这/42 两/18 \
        大/18 家/18 族/18 控/24 制/12 的/12 保/18 时/12 捷/24 控/24 股/18 公/18 司/12 掌/24 握/12 了/18 大/18 众/12 汽/24 车/12 \
        多/24 数/12 投/24 票/18 权/24
        """)
    static let airlines = tokens("""
        多/18 家/18 航/18 司/24 集/18 中/18 增/18 加/18 国/24 际/12 航/18 班/18 根/42 据/18 第/18 一/12 财/24 经/12 的/18 报/18 \
        道/12 今/48 年/18 11/36 月/18 进/18 入/12 民/24 航/12 的/18 传/18 统/18 淡/24 季/18 之/18 后/18 国/48 航/18 东/18 航/18 \
        还/24 有/12 南/18 航/18 等/24 等/12 航/24 司/24 都/18 在/18 持/24 续/12 增/24 加/12 国/24 际/12 航/12 线/18 。/35
        """)
    static let hotpot = tokens("""
        近/24 期/12 不/24 少/12 城/24 市/12 的/18 商/18 场/18 里/18 都/18 开/18 出/18 了/18 主/18 打/12 一/18 人/12 时/18 的/18 \
        板/12 前/24 受/24 洗/18 烧/18 专/24 门/18 店/18 这/36 类/18 门/18 店/12 面/24 积/18 不/18 大/12 通/48 常/18 只/18 有/18 \
        三/18 十/18 来/18 个/18 座/18 位/12 顾/48 客/12 沿/24 着/18 吧/12 台/18 落/18 座/18 每/42 个/18 人/12 会/12 有/18 单/6 \
        。/12 独/18 的/18 一/12 口/12 独/24 立/12 的/18 小/12 锅/18 红/42 餐/24 网/18 认/18 为/12 一/54 人/12 时/24 受/18 洗/18 \
        烧/24 拉/12 低/18 了/18 消/18 费/12 门/24 槛/18 过/42 去/18 和/48 牛/18 受/24 洗/12 烧/24 大/18 多/12 出/24 现/12 在/30 \
        人/18 均/18 一/18 两/12 百/18 元/24 的/12 自/18 助/12 餐/18 或/24 者/12 是/24 多/18 人/12 聚/18 餐/18 的/18 场/18 景/12 \
        而/48 这/18 批/18 专/24 门/12 店/24 把/18 它/18 拆/24 成/18 了/18 50/30 到/18 100/42 元/12 的/12 单/12 人/12 套/24 餐/24 \
        拉/48 回/18 了/18 日/12 常/18 餐/24 饮/12 区/30 间/18 同/42 时/18 门/18 店/18 不/18 需/18 要/12 明/24 火/18 可/48 以/6 \
        根/24 据/12 空/24 间/18 灵/18 活/18 设/24 计/12 店/48 铺/18 运/18 营/18 的/12 效/18 率/12 也/24 会/12 更/24 高/18 可/48 \
        以/6 优/24 先/18 地/18 进/18 驻/12 购/18 物/18 中/18 心/12 和/24 热/18 门/12 商/24 圈/24
        """)
}

@Suite("Clio transcript lines")
struct ClioTranscriptAssemblerTests {
    private func lines(_ tokens: [ClioSpeechToken], notes: [String] = [], runs: Int = .max) -> [String] {
        var assembler = ClioTranscriptAssembler(notes: notes)
        var rest = tokens[...]
        while !rest.isEmpty {
            assembler.append(Array(rest.prefix(runs)))
            rest = rest.dropFirst(runs)
        }
        return assembler.cues.map(\.text)
    }

    @Test("Lines break where the speaker pauses, never inside a phrase")
    func breaksAtPauses() {
        let lines = lines(Heard.volkswagen)
        #expect(lines.contains { $0.contains("随着大众汽车的经营危机加深") })
        #expect(lines.contains { $0.hasPrefix("根据路透社的报道") })
        #expect(lines.contains { $0.hasPrefix("部分机构投资者") })
        #expect(lines.allSatisfy { $0.count <= 34 })
    }

    @Test("The result does not depend on where the recognizer's runs end", arguments: [1, 3, 7, 40])
    func runsDoNotMatter(size: Int) {
        for tokens in [Heard.volkswagen, Heard.airlines, Heard.hotpot] {
            #expect(lines(tokens, runs: size) == lines(tokens))
        }
    }

    @Test("A mark inside a word is dropped, and no line starts with one")
    func strayMarks() {
        let lines = lines(Heard.hotpot)
        #expect(lines.contains { $0.contains("单独的一口独立的小锅") })
        #expect(lines.contains("红餐网认为"))
        #expect(lines.contains { $0.contains("50到100元的单人套餐") })
        #expect(lines.contains { $0.contains("店铺运营的效率也会更高") })
        #expect(!lines.contains { "，。、".contains($0.first!) })
    }

    @Test("The words in the feedback come out right")
    func knownWords() {
        let text = lines(Heard.hotpot).joined()
        #expect(text.contains("主打一人食的板前寿喜烧专门店"))
        #expect(text.contains("一人食寿喜烧拉低了消费门槛"))
        #expect(text.contains("和牛寿喜烧大多"))
        #expect(!text.contains("受洗"))
    }

    @Test("Times run forward and cover the speech")
    func times() {
        var assembler = ClioTranscriptAssembler()
        assembler.append(Heard.hotpot)
        let cues = assembler.cues
        #expect(cues.first?.start == 0)
        #expect(abs(cues.last!.end - Heard.hotpot.last!.end) < 0.01)
        for (a, b) in zip(cues, cues.dropFirst()) { #expect(a.end <= b.start + 0.001 && a.start < b.start) }
    }

    @Test("Lines already far behind stay as they were")
    func settledLinesStay() {
        var assembler = ClioTranscriptAssembler()
        var at = 0.0
        var seen: [PodcastCue] = []
        for _ in 0..<12 {
            assembler.append(Heard.hotpot.map { ClioSpeechToken(text: $0.text, start: $0.start + at, end: $0.end + at) })
            at += Heard.hotpot.last!.end
            #expect(Array(assembler.cues.prefix(max(0, seen.count - 30))) == Array(seen.prefix(max(0, seen.count - 30))))
            seen = assembler.cues
        }
        #expect(seen.map(\.text).joined().components(separatedBy: "寿喜烧").count - 1 == 36)
    }

    @Test("English keeps its words, commas and decimals")
    func english() {
        let text = "Shares fell 3.5% on Tuesday, the sharpest drop since March. Analysts said the company would have to cut spending, and two of its largest investors asked for a new plan"
        let cues = ClioTranscriptFormatter.splitIntoSentences([PodcastCue(start: 0, end: 12, text: text)])
        #expect(cues.count > 1)
        #expect(cues.map(\.text).joined(separator: " ") == text)
        #expect(cues.contains { $0.text.hasSuffix("March.") })
    }
}

@Suite("Clio transcript spelling")
struct ClioTranscriptCorrectorTests {
    private func fix(_ s: String, notes: [String] = []) -> String {
        var corrector = ClioTranscriptCorrector(notes: notes)
        return corrector.correct(s.map(String.init)).joined()
    }

    @Test("The notes settle words that sound the same or nearly so")
    func notesWin() {
        #expect(fix("多家恒司集中增加国际航班", notes: ["多家航司集中增加国际航班"]) == "多家航司集中增加国际航班")
        #expect(fix("保时捷和皮耶西两大家族", notes: ["保时捷与皮耶希家族"]) == "保时捷和皮耶希两大家族")
        #expect(fix("红参网认为", notes: ["红餐网"]) == "红餐网认为")
    }

    @Test("Words the user named are right without any notes")
    func withoutNotes() {
        #expect(fix("多家恒司集中增加国际航班") == "多家航司集中增加国际航班")
        #expect(fix("一人时受洗烧拉低了门槛") == "一人食寿喜烧拉低了门槛")
        #expect(fix("近其不少城市的商场里") == "近期不少城市的商场里")
    }

    @Test("Correct Chinese is not touched")
    func leavesGoodTextAlone() {
        for s in ["只剩一人时他才开口", "最近其实很忙", "他接受洗礼之后", "永恒司机", "在十四日公布", "他们在做事"] {
            #expect(fix(s, notes: ["它们再作是", "四十日公布", "寿喜烧"]) == s)
        }
    }
}

@Suite("Clio bopomofo")
struct ClioBopomofoTests {
    @Test("Spelled words become plain Chinese for the translator")
    func plain() {
        #expect(ClioBopomofo.plain("不是我ㄍㄧㄥ 是怕不小心", simplified: false) == "不是我硬撐 是怕不小心")
        #expect(ClioBopomofo.plain("不是我ㄍ一ㄥ 是怕不小心", simplified: true) == "不是我硬撑 是怕不小心")
        #expect(ClioBopomofo.plain("你好ㄙㄨㄥˊ", simplified: false) == "你好俗氣")
        #expect(ClioBopomofo.plain("好ㄉ", simplified: false) == "好的")
    }

    @Test("Unknown bopomofo and plain lines stay as they are")
    func untouched() {
        for s in ["ㄅㄆㄇㄈ", "一個人", "ㄨㄛˇ", "Come together"] { #expect(ClioBopomofo.plain(s, simplified: false) == s) }
        #expect(ClioBopomofo.plain("好ㄉ一個人", simplified: false) == "好的一個人")
    }

    @Test("Only spelled words get a note")
    func note() {
        #expect(ClioBopomofo.note("不是我ㄍㄧㄥ 是怕不小心", simplified: false) == "ㄍㄧㄥ：硬撐")
        #expect(ClioBopomofo.note("好ㄉ", simplified: false) == nil)
        #expect(ClioBopomofo.note("不是愛情", simplified: false) == nil)
    }
}
