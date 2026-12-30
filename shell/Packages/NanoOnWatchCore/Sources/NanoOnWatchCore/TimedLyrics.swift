import Foundation

/// A song's lyrics: timed lines (from LRC) or plain lines.
///
/// Adapted from HomePlay 2.0 (`Shell/Apps/Lyrics.swift`): several time tags on one
/// line, `[offset:±ms]`, metadata tags skipped, blank timed lines kept as breaks.
public struct TimedLyrics: Codable, Equatable, Sendable {
    public struct Line: Codable, Equatable, Sendable {
        /// Seconds from the start; nil in plain lyrics.
        public var time: TimeInterval?
        /// Empty in timed lyrics marks an instrumental break; in plain lyrics a stanza break.
        public var text: String
        public init(time: TimeInterval?, text: String) { self.time = time; self.text = text }
    }

    public var lines: [Line]
    public var instrumental: Bool

    public init(lines: [Line], instrumental: Bool = false) {
        self.lines = lines
        self.instrumental = instrumental
    }

    public var isSynced: Bool { lines.first?.time != nil }
    public var isEmpty: Bool { !instrumental && !lines.contains { !$0.text.isEmpty } }
    /// The lines as one text, for language detection.
    public var text: String { lines.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n") }

    /// Shortest silence before the first line, or after a blank timed line, that
    /// shows the interlude dots (the Music app shows none for short gaps).
    public static let interludeMinimum: TimeInterval = 4

    /// Parses LRC or plain text. Text with no time tag becomes plain lyrics.
    public static func parse(_ raw: String) -> TimedLyrics {
        let rows = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var timed: [(time: TimeInterval, order: Int, text: String)] = []
        var offset: TimeInterval = 0
        for row in rows {
            var rest = Substring(row.trimmingCharacters(in: .whitespaces))
            var stamps: [TimeInterval] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                rest = rest[rest.index(after: close)...]
                if let t = time(tag) { stamps.append(t); continue }
                let lower = tag.lowercased()
                if lower.hasPrefix("offset:"),
                   let ms = Double(lower.dropFirst(7).trimmingCharacters(in: .whitespaces)) {
                    offset = ms / 1000
                }
            }
            let text = stripWordTags(String(rest)).trimmingCharacters(in: .whitespaces)
            for t in stamps { timed.append((t, timed.count, text)) }
        }
        if !timed.isEmpty {
            // A positive offset shows the lines earlier (LRC convention).
            let lines = timed.sorted { ($0.time, $0.order) < ($1.time, $1.order) }
                .map { Line(time: max(0, $0.time - offset), text: $0.text) }
            return TimedLyrics(lines: trimBreaks(LyricsCredits.removed(from: lines)))
        }
        var plain: [Line] = []
        for row in rows {
            let text = row.trimmingCharacters(in: .whitespaces)
            // Keep one blank line between stanzas, never two in a row.
            if text.isEmpty, plain.last?.text.isEmpty ?? true { continue }
            plain.append(Line(time: nil, text: text))
        }
        return TimedLyrics(lines: trimBreaks(LyricsCredits.removed(from: plain)))
    }

    /// "mm:ss", "mm:ss.x…", "mm:ss:xx" → seconds; nil for anything else.
    public static func time<S: StringProtocol>(_ tag: S) -> TimeInterval? {
        let parts = tag.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3, let m = Int(parts[0]), m >= 0 else { return nil }
        var secPart = String(parts[1]), frac = ""
        if parts.count == 3 {
            frac = String(parts[2])
        } else if let dot = secPart.firstIndex(of: ".") {
            frac = String(secPart[secPart.index(after: dot)...])
            secPart = String(secPart[..<dot])
        }
        guard let s = Int(secPart), s >= 0, s < 60, frac.allSatisfy(\.isNumber) else { return nil }
        let f = frac.isEmpty ? 0 : (Double("0." + frac) ?? 0)
        return Double(m * 60 + s) + f
    }

    /// Enhanced LRC puts `<mm:ss.xx>` before each word; the line keeps the words only.
    static func stripWordTags(_ text: String) -> String {
        guard text.contains("<") else { return text }
        var out = "", rest = Substring(text)
        while let open = rest.firstIndex(of: "<"), let close = rest[open...].firstIndex(of: ">") {
            let inner = rest[rest.index(after: open)..<close]
            out += rest[..<open]
            if time(inner) == nil { out += rest[open...close] }
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        return out.replacingOccurrences(of: "  ", with: " ")
    }

    private static func trimBreaks(_ lines: [Line]) -> [Line] {
        var out = lines
        while out.last?.text.isEmpty == true { out.removeLast() }
        if out.first?.time == nil { while out.first?.text.isEmpty == true { out.removeFirst() } }
        return out
    }

    /// The line being sung at `t`: the last line whose time is at or before `t`;
    /// -1 before the first line or in plain lyrics.
    public func index(at t: TimeInterval) -> Int {
        guard isSynced else { return -1 }
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if (lines[mid].time ?? 0) <= t { lo = mid + 1 } else { hi = mid }
        }
        return lo - 1
    }

    /// An instrumental stretch around `t` long enough for the interlude dots:
    /// before the first line, or on a blank timed line. Returns where the dots
    /// sit (the index of the next sung line) and how far through the break `t` is.
    public func interlude(at t: TimeInterval) -> (beforeLine: Int, progress: Double)? {
        guard isSynced, !lines.isEmpty else { return nil }
        let i = index(at: t)
        let start: TimeInterval
        if i < 0 {
            start = 0
        } else if lines[i].text.isEmpty {
            start = lines[i].time ?? 0
        } else {
            return nil
        }
        guard let next = lines.indices.dropFirst(i + 1).first(where: { !lines[$0].text.isEmpty }),
              let end = lines[next].time, end - start >= Self.interludeMinimum else { return nil }
        return (next, min(1, max(0, (t - start) / (end - start))))
    }
}

/// LRCLIB (https://lrclib.net): an open lyrics database with no key. Requests
/// carry only the title, artist and duration. Adapted from HomePlay 2.0.
public enum LRCLIB {
    // The app passes the server's address, so that a build without online lyrics
    // does not carry it.

    private static func encode(_ s: String) -> String {
        // URLComponents leaves "&", "=" and "+" alone; titles often contain "&".
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    /// Exact lookup: title, artist and, when known, the duration in whole seconds.
    public static func getURL(server: String, title: String, artist: String, duration: TimeInterval) -> URL? {
        var q = "track_name=\(encode(title))&artist_name=\(encode(artist))"
        let d = Int(duration.rounded())
        if d >= 1, d <= 3600 { q += "&duration=\(d)" }
        return URL(string: server + "/api/get?" + q)
    }

    /// Search, for when the exact lookup finds nothing (durations from players
    /// often differ by a few seconds, or the title is written differently).
    /// Pass `artist: nil` for a title-only fallback when the artist name is
    /// romanized or localized differently from LRCLIB.
    public static func searchURL(server: String, title: String, artist: String? = nil) -> URL? {
        var q = "track_name=\(encode(title))"
        if let artist, !artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            q += "&artist_name=\(encode(artist))"
        }
        return URL(string: server + "/api/search?" + q)
    }

    /// Strips common feature / edition / remaster / live suffixes from a song
    /// title so LRCLIB can match entries stored under the base title.
    public static func cleanTitle(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        var s = trimmed
        let bracketPatterns = [
            #"\s*[\(\[（【][^\)\]）】]*(?:feat\.?|ft\.?|featuring|with\s|remaster|live|unplugged|version|ver\.|edit|mix|acoustic|deluxe|bonus|mono|stereo|single|radio|instrumental|soundtrack|ost|from\s|(?:19|20)\d{2})[^\)\]）】]*[\)\]）】]"#
        ]
        for pattern in bracketPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(s.startIndex..<s.endIndex, in: s)
                s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "")
            }
        }
        let dashPattern = #"\s+[-–—]\s+(?:(?:19|20)\d{2}\s+)?(?:remaster|live|mtv\s+unplugged|unplugged|acoustic|single|radio|version|ver\.|edit|mix|mono|stereo|from\s|deluxe|bonus|instrumental).*$"#
        if let regex = try? NSRegularExpression(pattern: dashPattern, options: [.caseInsensitive]) {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: "")
        }
        let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? trimmed : cleaned
    }

    /// Chinese script variants (Traditional ↔ Simplified) via CoreFoundation,
    /// excluding strings identical to `text`.
    public static func scriptVariants(_ text: String) -> [String] {
        var results: [String] = []
        for transform in ["Hant-Hans", "Hans-Hant"] {
            let mutable = NSMutableString(string: text)
            if CFStringTransform(mutable, nil, transform as CFString, false) {
                let converted = mutable as String
                if converted != text, !results.contains(converted) {
                    results.append(converted)
                }
            }
        }
        return results
    }

    /// Normalizes a name for loose comparison: strips diacritics, punctuation,
    /// and whitespace, and lowercases (e.g. "A.F.U." → "afu", "AFÜ" → "afu").
    public static func normalizeToken(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// One LRCLIB record → lyrics; prefers the timed version. Nil when it has none.
    public static func decode(_ data: Data) -> TimedLyrics? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return lyrics(from: o)
    }

    /// The search result to use: has lyrics (or is instrumental), prefers synced
    /// lyrics and artist/album matches within the duration tolerance, closest first.
    public static func pick(
        _ data: Data,
        duration: TimeInterval,
        artist: String? = nil,
        album: String? = nil,
        requireStrictDuration: Bool = false
    ) -> TimedLyrics? {
        guard let records = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        let artistNorm = artist.map(normalizeToken) ?? ""
        let albumNorm = album.map(normalizeToken) ?? ""

        var best: (lyrics: TimedLyrics, score: Double)?
        for o in records {
            guard let l = lyrics(from: o) else { continue }
            let recArtist = normalizeToken(o["artistName"] as? String ?? "")
            let recAlbum = normalizeToken(o["albumName"] as? String ?? "")

            let artistMatches = !artistNorm.isEmpty && !recArtist.isEmpty
                && (recArtist.contains(artistNorm) || artistNorm.contains(recArtist))
            let albumMatches = !albumNorm.isEmpty && !recAlbum.isEmpty
                && (recAlbum.contains(albumNorm) || albumNorm.contains(recAlbum))

            let diff: Double
            if duration >= 1 {
                guard let d = o["duration"] as? Double else { continue }
                diff = abs(d - duration)
                let limit: Double = (requireStrictDuration && !artistMatches && !albumMatches) ? 3 : 5
                guard diff <= limit else { continue }
            } else {
                if requireStrictDuration && !artistMatches && !albumMatches { continue }
                diff = 0
            }

            var score: Double = 0
            if artistMatches { score += 100 }
            if albumMatches { score += 40 }
            if l.isSynced { score += 50 }
            // Pinyin or romaji only when nothing else is there.
            if LyricsRomanization.detect(l) != nil { score -= 500 }
            score -= diff

            if best == nil || score > best!.score {
                best = (l, score)
            }
        }
        return best?.lyrics
    }

    private static func lyrics(from o: [String: Any]) -> TimedLyrics? {
        if (o["instrumental"] as? Bool) == true { return TimedLyrics(lines: [], instrumental: true) }
        if let synced = o["syncedLyrics"] as? String {
            let l = TimedLyrics.parse(synced)
            if !l.isEmpty, l.isSynced { return l }
        }
        if let plain = o["plainLyrics"] as? String {
            let l = TimedLyrics.parse(plain)
            if !l.isEmpty { return l }
        }
        return nil
    }
}
