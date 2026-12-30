import Foundation

/// Puts back words the recognizer heard right and wrote wrong ("受洗烧" for
/// "寿喜烧", "恒司" for "航司").
///
/// The episode's own notes are the reference: when a stretch of the transcript
/// sounds like a stretch of the notes but is written differently, the notes'
/// spelling wins. A character is only ever swapped for one that sounds the
/// same, or nearly so with the same words around it, so nothing is added,
/// removed or rephrased and every time stays where it was.
struct ClioTranscriptCorrector {
    /// Names of new things the recognizer's dictionary lacks.
    private static let known = ["寿喜烧", "壽喜燒"]
    /// (heard, meant, not after, not before): the wrong form is not a word itself.
    private static let slips: [(String, String, String, String)] = [
        ("恒司", "航司", "永", ""), ("恆司", "航司", "永", ""),
        ("一人时", "一人食", "剩仅只当独在", "候间刻"), ("一人時", "一人食", "剩僅只當獨在", "候間刻"),
        ("近其", "近期", "最附", "实實他它她中余餘次"),
    ]
    /// Left alone: they sound alike all the time and the notes cannot tell which is meant.
    private static let common = Set("的地得他她它们們在再做作是事时時有又以已和与與不了着著过過到道就这這那哪吗嗎吧呢啊")
    private static let numerals = Set("零〇一二两兩三四五六七八九十百千万萬亿億几幾半")

    private var bySound: [String: [Character]] = [:]
    private var byNeighbours: [String: Character] = [:]
    private var sounds: [Character: String] = [:]

    init(notes: [String]) {
        for run in (Self.known + notes).flatMap(Self.hanRuns) {
            for n in 3...6 where run.count >= n {
                for i in 0...(run.count - n) {
                    let gram = Array(run[i..<i + n])
                    let key = gram.map { sound($0) }.joined(separator: " ")
                    if bySound[key] == nil { bySound[key] = gram }
                    guard n == 4 || n == 5 else { continue }
                    for k in gram.indices { byNeighbours[Self.pattern(gram, hole: k)] = gram[k] }
                }
            }
        }
    }

    mutating func correct(_ units: [String]) -> [String] {
        var out = units
        // Only stretches of single Chinese characters; a number or a Latin word ends one.
        var start = 0
        while start < out.count {
            guard Self.isHan(out[start]) else { start += 1; continue }
            var end = start
            while end < out.count, Self.isHan(out[end]) { end += 1 }
            let fixed = correct(run: out[start..<end].map { Character($0) })
            for (k, c) in fixed.enumerated() { out[start + k] = String(c) }
            start = end
        }
        return out
    }

    private mutating func correct(run original: [Character]) -> [Character] {
        var run = original
        for n in stride(from: 6, through: 3, by: -1) where run.count >= n {
            for i in 0...(run.count - n) {
                let gram = Array(run[i..<i + n])
                guard let meant = bySound[gram.map { sound($0) }.joined(separator: " ")], meant != gram else { continue }
                let changed = gram.indices.filter { gram[$0] != meant[$0] }
                guard changed.count < n, changed.allSatisfy({ allowed(gram[$0], meant[$0]) }) else { continue }
                run.replaceSubrange(i..<i + n, with: meant)
            }
        }
        for n in [5, 4] where run.count >= n {
            for i in 0...(run.count - n) {
                let gram = Array(run[i..<i + n])
                for k in gram.indices {
                    guard let meant = byNeighbours[Self.pattern(gram, hole: k)], meant != gram[k],
                          allowed(gram[k], meant), Self.near(sound(gram[k]), sound(meant)) else { continue }
                    run[i + k] = meant
                    break
                }
            }
        }
        for (heard, meant, notAfter, notBefore) in Self.slips {
            let from = Array(heard), to = Array(meant)
            guard run.count >= from.count else { continue }
            for i in 0...(run.count - from.count) where Array(run[i..<i + from.count]) == from {
                if i > 0, notAfter.contains(run[i - 1]) { continue }
                let next = i + from.count
                if next < run.count, notBefore.contains(run[next]) { continue }
                run.replaceSubrange(i..<next, with: to)
            }
        }
        return run
    }

    private func allowed(_ heard: Character, _ meant: Character) -> Bool {
        !Self.common.contains(meant) && !Self.numerals.contains(meant) && !Self.numerals.contains(heard)
    }

    /// Pinyin without tones.
    private mutating func sound(_ c: Character) -> String {
        if let known = sounds[c] { return known }
        let latin = String(c).applyingTransform(.mandarinToLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)?.lowercased() ?? String(c)
        sounds[c] = latin
        return latin
    }

    /// One letter apart ("heng" and "hang"), which is how a slip sounds.
    static func near(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let x = Array(a), y = Array(b)
        if x.count == y.count { return zip(x, y).filter { $0 != $1 }.count == 1 }
        let (long, short) = x.count > y.count ? (x, y) : (y, x)
        guard long.count == short.count + 1 else { return false }
        return long.indices.contains { k in long[..<k] + long[(k + 1)...] == short[...] }
    }

    private static func pattern(_ gram: [Character], hole: Int) -> String {
        var g = gram
        g[hole] = "*"
        return String(g)
    }

    private static func isHan(_ s: String) -> Bool {
        s.count == 1 && s.unicodeScalars.allSatisfy { (0x3400...0x9FFF).contains($0.value) }
    }

    private static func hanRuns(_ text: String) -> [[Character]] {
        text.split { !isHan(String($0)) }.map(Array.init)
    }
}
