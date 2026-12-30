import Foundation

public struct PodcastCue: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }
}

public enum PodcastTranscript {
    public static func parse(_ data: Data) -> [PodcastCue] {
        let text = decode(data)
        guard !text.isEmpty else { return [] }

        if let cues = parseJSON(text) {
            return sorted(cues)
        }
        if let cues = parseWebVTT(text) {
            return sorted(cues)
        }
        if let cues = parseSRT(text) {
            return sorted(cues)
        }
        return []
    }
}

// MARK: - Decoding and shared helpers

private func decode(_ data: Data) -> String {
    var text: String
    if let utf8 = String(data: data, encoding: .utf8) {
        text = utf8
    } else if let utf16 = String(data: data, encoding: .utf16) {
        text = utf16
    } else if let latin1 = String(data: data, encoding: .isoLatin1) {
        text = latin1
    } else {
        return ""
    }
    if text.hasPrefix("\u{FEFF}") {
        text.removeFirst()
    }
    return text
}

private func sorted(_ cues: [PodcastCue]) -> [PodcastCue] {
    cues.sorted { lhs, rhs in
        if lhs.start != rhs.start { return lhs.start < rhs.start }
        if lhs.end != rhs.end { return lhs.end < rhs.end }
        return lhs.text < rhs.text
    }
}

private func normalizeNewlines(_ text: String) -> String {
    var result = text.replacingOccurrences(of: "\r\n", with: "\n")
    result = result.replacingOccurrences(of: "\r", with: "\n")
    return result
}

private func isValidCue(start: Double, end: Double) -> Bool {
    start.isFinite && end.isFinite && start >= 0 && end > start && end < 1e12
}

private func makeCue(start: Double, end: Double, text: String) -> PodcastCue? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, isValidCue(start: start, end: end) else { return nil }
    return PodcastCue(start: start, end: end, text: trimmed)
}

// MARK: - Timestamp parsing

/// Parses `hh:mm:ss.mmm`, `mm:ss.mmm` or plain seconds. Returns nil when malformed.
private func parseTimestamp(_ raw: String) -> Double? {
    let value = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
    guard !value.isEmpty else { return nil }

    var hours: Double = 0
    var minutes: Double = 0
    var secondsPart: Substring

    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    switch parts.count {
    case 1:
        secondsPart = parts[0]
    case 2:
        guard let m = parseDigits(parts[0]) else { return nil }
        minutes = m
        secondsPart = parts[1]
    case 3:
        guard let h = parseDigits(parts[0]), let m = parseDigits(parts[1]) else { return nil }
        hours = h
        minutes = m
        secondsPart = parts[2]
    default:
        return nil
    }

    let secondParts = secondsPart.split(separator: ".", omittingEmptySubsequences: false)
    guard secondParts.count == 1 || secondParts.count == 2 else { return nil }
    guard let secs = parseDigits(secondParts[0]) else { return nil }
    guard secs < 60, minutes < 60 else { return nil }

    var fraction: Double = 0
    if secondParts.count == 2 {
        let digits = secondParts[1]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber && $0.isASCII }) else { return nil }
        let padded = digits.count >= 3 ? String(digits.prefix(3)) : String(digits) + String(repeating: "0", count: 3 - digits.count)
        guard let milli = Double(padded) else { return nil }
        fraction = milli / 1000
    }

    let total = hours * 3600 + minutes * 60 + secs + fraction
    return total.isFinite ? total : nil
}

private func parseDigits(_ s: Substring) -> Double? {
    guard !s.isEmpty, s.allSatisfy({ $0.isNumber && $0.isASCII }) else { return nil }
    return Double(s)
}

/// Parses a timing line like `00:00:01.000 --> 00:00:02.500 align:start position:0%`.
private func parseTimingLine(_ line: String) -> (start: Double, end: Double)? {
    let pieces = line.components(separatedBy: "-->")
    guard pieces.count == 2 else { return nil }
    guard let start = parseTimestamp(pieces[0]) else { return nil }
    let rhs = pieces[1].trimmingCharacters(in: .whitespaces)
    guard let endToken = rhs.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
    guard let end = parseTimestamp(String(endToken)) else { return nil }
    guard isValidCue(start: start, end: end) else { return nil }
    return (start, end)
}

// MARK: - WebVTT

private func parseWebVTT(_ text: String) -> [PodcastCue]? {
    let lines = normalizeNewlines(text).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard let firstNonEmpty = lines.first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
    guard firstNonEmpty.trimmingCharacters(in: .whitespaces).hasPrefix("WEBVTT") else { return nil }

    var cues: [PodcastCue] = []
    var block: [String] = []

    func flush() {
        if let cue = cueFromVTTBlock(block) {
            cues.append(cue)
        }
        block.removeAll()
    }

    for rawLine in lines {
        // The header may carry a trailing comment (`WEBVTT - title`); drop it entirely.
        if block.isEmpty, rawLine.trimmingCharacters(in: .whitespaces).hasPrefix("WEBVTT") {
            continue
        }
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            flush()
        } else {
            block.append(rawLine)
        }
    }
    flush()

    return cues
}

private func cueFromVTTBlock(_ block: [String]) -> PodcastCue? {
    guard !block.isEmpty else { return nil }

    var index = 0
    let first = block[0].trimmingCharacters(in: .whitespaces)
    // Non-cue blocks: comments, style/region definitions and the file header.
    if first.hasPrefix("NOTE") || first.hasPrefix("STYLE") || first.hasPrefix("REGION") || first.hasPrefix("WEBVTT") {
        return nil
    }
    // Optional cue identifier line (anything that isn't a timing line).
    if !first.contains("-->") {
        index = 1
        guard block.count > index else { return nil }
    }

    let timing = block[index].trimmingCharacters(in: .whitespaces)
    guard let cue = parseTimingLine(timing) else { return nil }
    let body = trimmedBodyLines(block[(index + 1)...]).joined(separator: "\n")
    return makeCue(start: cue.start, end: cue.end, text: stripVTTCueTags(body))
}

/// Drops blank lines around a cue payload while keeping interior line breaks.
private func trimmedBodyLines(_ lines: ArraySlice<String>) -> [String] {
    var result = Array(lines)
    while let first = result.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
        result.removeFirst()
    }
    while let last = result.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
        result.removeLast()
    }
    return result
}

/// Removes `<...>` markup while preserving everything outside it. Known cue tags
/// (`<v Speaker>`, `<c.class>`, `<i>`, `<00:01:02.000>`, ...) are dropped, and common
/// HTML entities are decoded so captions read naturally.
private func stripVTTCueTags(_ text: String) -> String {
    var result = ""
    result.reserveCapacity(text.count)
    var depth = 0
    for char in text {
        if char == "<" {
            depth += 1
        } else if char == ">" {
            if depth > 0 { depth -= 1 }
        } else if depth == 0 {
            result.append(char)
        }
    }
    return decodeEntities(result)
}

private func decodeEntities(_ text: String) -> String {
    guard text.contains("&") else { return text }
    let tokens: [(String, String)] = [
        ("&amp;", "&"),
        ("&lt;", "<"),
        ("&gt;", ">"),
        ("&quot;", "\""),
        ("&apos;", "'"),
        ("&#39;", "'"),
        ("&nbsp;", " "),
    ]
    var result = ""
    result.reserveCapacity(text.count)
    var rest = text[...]
    while let ampIndex = rest.firstIndex(of: "&") {
        result.append(contentsOf: rest[rest.startIndex..<ampIndex])
        var matched = false
        for (entity, replacement) in tokens {
            if rest[ampIndex...].hasPrefix(entity) {
                result.append(replacement)
                let following = rest.index(ampIndex, offsetBy: entity.count)
                rest = rest[following...]
                matched = true
                break
            }
        }
        if !matched {
            result.append("&")
            rest = rest[rest.index(after: ampIndex)...]
        }
    }
    result.append(contentsOf: rest)
    return result
}

// MARK: - SRT

private func parseSRT(_ text: String) -> [PodcastCue]? {
    let lines = normalizeNewlines(text).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var cues: [PodcastCue] = []
    var block: [String] = []

    func flush() {
        if let cue = cueFromSRTBlock(block) {
            cues.append(cue)
        }
        block.removeAll()
    }

    for rawLine in lines {
        if rawLine.trimmingCharacters(in: .whitespaces).isEmpty {
            flush()
        } else {
            block.append(rawLine)
        }
    }
    flush()

    return cues
}

// MARK: - Podcasting 2.0 JSON segments

private struct JSONSegment: Decodable {
    let startTime: Double
    let endTime: Double
    let body: String
}

private struct JSONSegmentsDocument: Decodable {
    let segments: [JSONSegment]
}

/// Podcasting 2.0 transcript documents are either a bare array of segments or an
/// object carrying a `segments` array. Returns nil when the payload is not JSON,
/// so the caller can fall back to the subtitle parsers.
private func parseJSON(_ text: String) -> [PodcastCue]? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let jsonData = trimmed.data(using: .utf8), let first = trimmed.first else { return nil }

    let segments: [JSONSegment]
    if first == "[" {
        guard let decoded = try? JSONDecoder().decode([JSONSegment].self, from: jsonData) else { return nil }
        segments = decoded
    } else if first == "{" {
        guard let decoded = try? JSONDecoder().decode(JSONSegmentsDocument.self, from: jsonData) else { return nil }
        segments = decoded.segments
    } else {
        return nil
    }

    var cues: [PodcastCue] = []
    for segment in segments {
        if let cue = makeCue(start: segment.startTime, end: segment.endTime, text: segment.body) {
            cues.append(cue)
        }
    }
    return cues
}

private func cueFromSRTBlock(_ block: [String]) -> PodcastCue? {
    guard !block.isEmpty else { return nil }

    var index = 0
    if !block[0].contains("-->") {
        // The identifier line must look like an SRT sequence number.
        let identifier = block[0].trimmingCharacters(in: .whitespaces)
        guard !identifier.isEmpty, identifier.allSatisfy({ $0.isNumber && $0.isASCII }) else { return nil }
        index = 1
        guard block.count > index else { return nil }
    }
    let timing = block[index].trimmingCharacters(in: .whitespaces)
    guard let cue = parseTimingLine(timing) else { return nil }

    let body = trimmedBodyLines(block[(index + 1)...]).joined(separator: "\n")
    return makeCue(start: cue.start, end: cue.end, text: stripVTTCueTags(body))
}

extension PodcastTranscript {
    /// The newest active cue wins overlaps. End times are exclusive.
    public static func activeIndex(in cues: [PodcastCue], at time: Double) -> Int? {
        var low = 0, high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return cues[..<low].lastIndex { time < $0.end }
    }
}
