import Foundation

/// Where a time is in an MP3 on a server, so a long episode can be read from
/// the middle without what comes before it.
///
/// An MP3 has no index. With one bit rate throughout, which nearly every
/// podcast has, the place follows from the time; otherwise the file has to be
/// read from the start.
public struct MP3Map: Equatable, Sendable {
    /// The first audio frame, after the ID3 tag.
    public private(set) var audioStart: Int
    /// Bytes a second; nil when the bit rate changes.
    public let bytesPerSecond: Double?
    /// The header bits every frame of this file has in common.
    let signature: UInt32

    struct Frame: Equatable {
        let length: Int
        let bitRate: Int
        let sampleRate: Int
        let samples: Int
    }

    /// `head`: the first bytes of the file. nil when it is no MP3, or when the
    /// ID3 tag is longer than `head` (see `tagLength`).
    public init?(head: Data) {
        let bytes = [UInt8](head)
        let from = Self.tagLength(head)
        guard from < bytes.count, let start = Self.firstFrame(in: bytes, from: from, signature: nil),
              let first = Self.frame(bytes, start) else { return nil }
        audioStart = start
        signature = Self.word(bytes, start) & Self.common
        let tag = bytes[start..<min(bytes.count, start + min(first.length, 200))]
        var steady = !Self.contains(tag, "Xing") && !Self.contains(tag, "VBRI")
        // The tag's own frame may be of another size; the ones after it count.
        var at = start + first.length, rate: Int?, count = 0
        while steady, count < 60, let frame = Self.frame(bytes, at) {
            if let rate, rate != frame.bitRate { steady = false }
            rate = frame.bitRate
            at += frame.length
            count += 1
        }
        bytesPerSecond = steady ? Double(rate ?? first.bitRate) / 8 : nil
    }

    /// The same file, when `head` was taken from `offset` on.
    public func moved(by offset: Int) -> MP3Map {
        var map = self
        map.audioStart += offset
        return map
    }

    /// The length of the ID3v2 tag at the head of a file, cover picture included.
    public static func tagLength(_ head: Data) -> Int {
        let b = [UInt8](head.prefix(10))
        guard b.count == 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 else { return 0 }
        return 10 + b[6...9].reduce(0) { $0 << 7 | Int($1 & 0x7F) }
    }

    /// About where `seconds` is; `frameStart(in:)` finds the frame from there.
    public func offset(of seconds: Double) -> Int? {
        bytesPerSecond.map { audioStart + Int(max(0, seconds) * $0) }
    }

    public func seconds(at offset: Int) -> Double? {
        bytesPerSecond.map { Double(offset - audioStart) / $0 }
    }

    /// The first whole frame in `data`, taken from the middle of the file.
    public func frameStart(in data: Data) -> Int? {
        Self.firstFrame(in: [UInt8](data), from: 0, signature: signature)
    }

    // MARK: Frames

    /// Sync, version, layer and sample rate.
    private static let common: UInt32 = 0xFFFE_0C00

    private static func word(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }

    /// Three frames in a row: a sync pattern alone turns up inside audio data too.
    private static func firstFrame(in b: [UInt8], from: Int, signature: UInt32?) -> Int? {
        var i = from
        while i + 4 <= b.count {
            if b[i] == 0xFF, let one = frame(b, i), signature == nil || word(b, i) & common == signature {
                let second = i + one.length
                if let two = frame(b, second), word(b, second) & common == word(b, i) & common {
                    let third = second + two.length
                    if third + 4 > b.count || frame(b, third) != nil { return i }
                }
            }
            i += 1
        }
        return nil
    }

    static func frame(_ b: [UInt8], _ i: Int) -> Frame? {
        guard i >= 0, i + 4 <= b.count else { return nil }
        let w = word(b, i)
        guard w >> 21 == 0x7FF else { return nil }
        let version = Int(w >> 19 & 3), layer = Int(w >> 17 & 3), rateIndex = Int(w >> 12 & 15)
        let sampleIndex = Int(w >> 10 & 3), padding = Int(w >> 9 & 1)
        // Layer III only; version 1 is reserved.
        guard version != 1, layer == 1, (1...14).contains(rateIndex), sampleIndex != 3 else { return nil }
        let mpeg1 = version == 3
        let rates = mpeg1 ? [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
            : [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
        let bitRate = rates[rateIndex - 1] * 1000
        let sampleRate = [44100, 48000, 32000][sampleIndex] / (mpeg1 ? 1 : version == 2 ? 2 : 4)
        let samples = mpeg1 ? 1152 : 576
        return Frame(length: samples / 8 * bitRate / sampleRate + padding, bitRate: bitRate, sampleRate: sampleRate, samples: samples)
    }

    private static func contains(_ bytes: ArraySlice<UInt8>, _ word: String) -> Bool {
        let w = Array(word.utf8)
        guard bytes.count >= w.count else { return false }
        return bytes.indices.dropLast(w.count - 1).contains { Array(bytes[$0..<$0 + w.count]) == w }
    }
}
