import Foundation

// The iPhone's nano 7 Radio on internet radio (docs/NANO7-PHONE-SKIN.md「日用 3：廣播」):
// where a directory station sits on the FM dial, which radio region a country uses,
// the Live Pause ring buffer (the stream is cut into a local HLS playlist that
// AVPlayer plays and can pause and rewind in), and what to do when a stream fails.

// MARK: - FM frequency from the directory

/// Radio Browser has no frequency field. Stations that simulcast FM usually name the
/// frequency in their name ("ICRT 100.7", "KQED 88.5 FM") or tags ("fm 98.7").
public enum RadioFMFrequency {
    /// The broadcast FM band anywhere (Japan's wide band starts at 76).
    public static let band: ClosedRange<Double> = 76.0...108.0

    /// The first FM frequency named in `name`, then in `tags`. A decimal number in the
    /// band counts ("98.7", "98,7"); a whole number only with "FM" or "MHz" next to it
    /// ("100 FM", "FM100"), so "Radio 100" or "Top 100" is not read as 100 MHz.
    public static func parse(name: String, tags: String = "") -> Double? {
        parse(name) ?? parse(tags)
    }

    public static func parse(_ text: String) -> Double? {
        let s = Array(text.lowercased())
        var i = 0
        while i < s.count {
            guard s[i].isASCII, s[i].isNumber, i == 0 || !(s[i - 1].isASCII && (s[i - 1].isNumber || s[i - 1] == "." || s[i - 1] == ",")) else {
                i += 1
                continue
            }
            var j = i
            while j < s.count, s[j].isASCII, s[j].isNumber { j += 1 }
            let whole = String(s[i..<j])
            var fraction = ""
            var k = j
            if k + 1 < s.count, s[k] == "." || s[k] == ",", s[k + 1].isASCII, s[k + 1].isNumber {
                k += 1
                let start = k
                while k < s.count, s[k].isASCII, s[k].isNumber { k += 1 }
                fraction = String(s[start..<k])
            }
            defer { i = max(k, i + 1) }
            // Followed by more digits or a dot ("98.7.1", "1.234"): a version or price, not MHz.
            guard fraction.count <= 2, whole.count <= 3 else { continue }
            if k < s.count, s[k] == "." || s[k] == ",", k + 1 < s.count, s[k + 1].isNumber { continue }
            guard let value = Double(fraction.isEmpty ? whole : "\(whole).\(fraction)"), band.contains(value) else { continue }
            if fraction.isEmpty {
                let before = String(s[max(0, i - 4)..<i]).trimmingCharacters(in: .whitespaces)
                let after = String(s[k..<min(s.count, k + 5)]).trimmingCharacters(in: .whitespaces)
                guard before.hasSuffix("fm") || after.hasPrefix("fm") || after.hasPrefix("mhz") else { continue }
            }
            return (value * 10).rounded() / 10
        }
        return nil
    }
}

extension RadioRegion {
    /// The region whose band a country uses (Settings › Radio › Radio Regions: "choose a
    /// region that best matches the radio frequency specifications in your country",
    /// user guide 2015 p.33). The Americas and Australia use the 200 kHz grid.
    public static func forCountry(_ code: String?) -> RadioRegion {
        guard let code = code?.uppercased(), code.count == 2 else { return .asia }
        if code == "JP" { return .japan }
        if ["AU", "NZ"].contains(code) { return .australia }
        let americas: Set<String> = ["US", "CA", "MX", "BR", "AR", "CL", "CO", "PE", "VE", "EC", "BO", "PY", "UY",
                                     "GT", "HN", "SV", "NI", "CR", "PA", "CU", "DO", "HT", "JM", "PR", "BS", "BB",
                                     "TT", "BZ", "GY", "SR", "KR", "PH"]
        if americas.contains(code) { return .americas }
        let europe: Set<String> = ["AD", "AL", "AT", "BA", "BE", "BG", "BY", "CH", "CY", "CZ", "DE", "DK", "EE", "ES",
                                   "FI", "FO", "FR", "GB", "GI", "GR", "HR", "HU", "IE", "IS", "IT", "LI", "LT", "LU",
                                   "LV", "MC", "MD", "ME", "MK", "MT", "NL", "NO", "PL", "PT", "RO", "RS", "RU", "SE",
                                   "SI", "SK", "SM", "UA", "VA", "XK", "TR", "IL", "MA", "TN", "DZ", "EG", "ZA"]
        if europe.contains(code) { return .europe }
        return .asia
    }

    /// SilverDB name (Settings › Radio › Radio Regions).
    public var stringKey: UInt32 {
        switch self {
        case .americas: 0x0dad_10e5
        case .asia: 0x0dad_10e6
        case .australia: 0x0dad_10e7
        case .europe: 0x0dad_10e8
        case .japan: 0x0dad_10e9
        }
    }
}

// MARK: - Compressed audio frames

/// One MP3 (MPEG audio layer III) or AAC ADTS frame header. HLS "packed audio"
/// segments are these frames back to back, so the stream can be cut between frames.
public struct AudioFrameHeader: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case mp3, adts }
    public let kind: Kind
    public let length: Int
    public let samples: Int
    public let sampleRate: Int

    public var duration: TimeInterval { Double(samples) / Double(sampleRate) }

    static let mpeg1Rates = [44100, 48000, 32000]
    static let mp3Bitrates: [[Int]] = [
        // MPEG-1 layer III
        [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0],
        // MPEG-2 / 2.5 layer III
        [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0],
    ]
    static let adtsRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    /// Reads a header at `bytes[i]`, or nil when there is none.
    public static func parse(_ b: UnsafeBufferPointer<UInt8>, at i: Int) -> AudioFrameHeader? {
        guard i + 7 <= b.count, b[i] == 0xFF, b[i + 1] & 0xE0 == 0xE0 else { return nil }
        let layer = (b[i + 1] >> 1) & 0x03
        if layer == 0 {
            // ADTS: 12-bit sync (0xFFF), layer 00.
            guard b[i + 1] & 0xF0 == 0xF0 else { return nil }
            let rateIndex = Int((b[i + 2] >> 2) & 0x0F)
            guard rateIndex < adtsRates.count else { return nil }
            let length = (Int(b[i + 3] & 0x03) << 11) | (Int(b[i + 4]) << 3) | Int(b[i + 5] >> 5)
            let blocks = Int(b[i + 6] & 0x03) + 1
            let header = (b[i + 1] & 0x01) == 1 ? 7 : 9
            guard length > header else { return nil }
            return AudioFrameHeader(kind: .adts, length: length, samples: 1024 * blocks, sampleRate: adtsRates[rateIndex])
        }
        // MPEG audio, layer III only (layer bits 01).
        guard layer == 1 else { return nil }
        let version = (b[i + 1] >> 3) & 0x03 // 3 = MPEG-1, 2 = MPEG-2, 0 = MPEG-2.5, 1 reserved
        guard version != 1 else { return nil }
        let bitrateIndex = Int(b[i + 2] >> 4)
        let rateIndex = Int((b[i + 2] >> 2) & 0x03)
        guard bitrateIndex != 0, bitrateIndex != 15, rateIndex != 3 else { return nil }
        let padding = Int((b[i + 2] >> 1) & 0x01)
        let mpeg1 = version == 3
        let kbps = mp3Bitrates[mpeg1 ? 0 : 1][bitrateIndex]
        let rate = mpeg1Rates[rateIndex] / (version == 3 ? 1 : version == 2 ? 2 : 4)
        let samples = mpeg1 ? 1152 : 576
        let length = samples / 8 * kbps * 1000 / rate + padding
        guard length > 4 else { return nil }
        return AudioFrameHeader(kind: .mp3, length: length, samples: samples, sampleRate: rate)
    }
}

/// Splits a byte stream into whole frames. Bytes that are not a frame (an ID3 tag at
/// the start, garbage after a reconnect) are skipped; a frame counts only when the
/// next frame's header follows it, so a false sync inside audio data is not taken.
public struct AudioFrameSplitter: Sendable {
    public private(set) var kind: AudioFrameHeader.Kind?
    private var pending = [UInt8]()
    /// Bytes thrown away while looking for frames (a stream that never syncs is not audio).
    public private(set) var skippedBytes = 0

    public init() {}

    public struct Frame: Equatable, Sendable {
        public let bytes: [UInt8]
        public let header: AudioFrameHeader
    }

    public mutating func append(_ data: some Collection<UInt8>) -> [Frame] {
        pending.append(contentsOf: data)
        var out: [Frame] = []
        var i = 0
        pending.withUnsafeBufferPointer { b in
            while i + 7 <= b.count {
                guard let h = AudioFrameHeader.parse(b, at: i), kind == nil || h.kind == kind else {
                    i += 1
                    skippedBytes += 1
                    continue
                }
                let next = i + h.length
                if next + 7 > b.count { break } // wait for the next header to confirm
                guard let n = AudioFrameHeader.parse(b, at: next), n.kind == h.kind, n.sampleRate == h.sampleRate else {
                    i += 1
                    skippedBytes += 1
                    continue
                }
                kind = h.kind
                out.append(Frame(bytes: Array(b[i..<next]), header: h))
                i = next
            }
        }
        pending.removeFirst(i)
        return out
    }
}

// MARK: - ICY metadata

/// Shoutcast/Icecast interleave `icy-metaint` audio bytes with a metadata block: one
/// length byte (×16) then `StreamTitle='…';`. This takes the audio out and reports
/// each new metadata text.
public struct IcyDemuxer: Sendable {
    public let metaInterval: Int
    private var untilMeta: Int
    private var metaLength: Int?
    private var meta = [UInt8]()

    /// `metaInterval` 0 or less: the stream has no interleaved metadata.
    public init(metaInterval: Int) {
        self.metaInterval = metaInterval
        untilMeta = metaInterval
    }

    public mutating func feed(_ data: some Collection<UInt8>) -> (audio: [UInt8], metadata: [String]) {
        guard metaInterval > 0 else { return (Array(data), []) }
        var audio = [UInt8]()
        audio.reserveCapacity(data.count)
        var texts: [String] = []
        for byte in data {
            if untilMeta > 0 {
                audio.append(byte)
                untilMeta -= 1
            } else if metaLength == nil {
                metaLength = Int(byte) * 16
                if metaLength == 0 {
                    metaLength = nil
                    untilMeta = metaInterval
                }
            } else {
                meta.append(byte)
                if meta.count == metaLength {
                    let text = String(decoding: meta.prefix { $0 != 0 }, as: UTF8.self)
                    if !text.isEmpty { texts.append(text) }
                    meta.removeAll(keepingCapacity: true)
                    metaLength = nil
                    untilMeta = metaInterval
                }
            }
        }
        return (audio, texts)
    }
}

// MARK: - Live Pause ring buffer (local HLS)

/// The broadcast so far, as HLS packed-audio segments of about `targetDuration`
/// seconds, keeping the last `window` seconds (user guide 2015 p.30: up to 15
/// minutes; "when the 15-minute limit is reached, the earlier recording is cleared as
/// the recording continues"). AVPlayer plays `playlist()` as a live stream with a
/// seekable window, so pausing and skipping back stay inside what is recorded.
public struct TimeshiftBuffer: Sendable {
    public struct Segment: Equatable, Sendable {
        public let sequence: Int
        public let duration: TimeInterval
        /// Packed audio: an ID3 tag with the 90 kHz start time, then the frames.
        public let data: [UInt8]
    }

    public let window: TimeInterval
    public let targetDuration: TimeInterval
    public private(set) var segments: [Segment] = []
    public private(set) var kind: AudioFrameHeader.Kind?
    private var nextSequence = 0
    private var open: [UInt8] = []
    private var openDuration: TimeInterval = 0
    private var openSamples = 0
    private var samplesWritten: Int64 = 0
    private var sampleRate = 0

    public init(window: TimeInterval = LivePauseState.window, targetDuration: TimeInterval = 1) {
        self.window = window
        self.targetDuration = targetDuration
    }

    /// Seconds recorded and still held.
    public var duration: TimeInterval { segments.reduce(0) { $0 + $1.duration } }
    public var firstSequence: Int { segments.first?.sequence ?? nextSequence }
    public var byteCount: Int { segments.reduce(0) { $0 + $1.data.count } }

    /// Adds frames; closes a segment whenever it reaches the target duration.
    public mutating func append(_ frames: [AudioFrameSplitter.Frame]) {
        for f in frames {
            if kind == nil { kind = f.header.kind }
            if f.header.sampleRate != sampleRate, openSamples > 0 { closeSegment() }
            if openSamples == 0 {
                sampleRate = f.header.sampleRate
                open = Self.timestampTag(samples: samplesWritten, sampleRate: sampleRate)
            }
            open.append(contentsOf: f.bytes)
            openSamples += f.header.samples
            openDuration += f.header.duration
            if openDuration >= targetDuration - 1e-9 { closeSegment() }
        }
    }

    private mutating func closeSegment() {
        guard openSamples > 0 else { return }
        segments.append(Segment(sequence: nextSequence, duration: openDuration, data: open))
        nextSequence += 1
        samplesWritten += Int64(openSamples)
        open = []
        openSamples = 0
        openDuration = 0
        // Drop the oldest once the rest still fills the window.
        while let first = segments.first, duration - first.duration >= window {
            segments.removeFirst()
        }
    }

    public func segment(_ sequence: Int) -> Segment? {
        guard let first = segments.first, sequence >= first.sequence else { return nil }
        let i = sequence - first.sequence
        return i < segments.count ? segments[i] : nil
    }

    /// Segment file extension and MIME type for the HLS server.
    public var fileExtension: String { kind == .adts ? "aac" : "mp3" }
    public var mimeType: String { kind == .adts ? "audio/aac" : "audio/mpeg" }

    /// A live media playlist (no ENDLIST): the server keeps adding segments.
    public func playlist(segmentPrefix: String = "") -> String {
        let target = max(1, Int((segments.map(\.duration).max() ?? targetDuration).rounded(.up)))
        var s = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-MEDIA-SEQUENCE:\(firstSequence)\n"
        for seg in segments {
            s += String(format: "#EXTINF:%.3f,\n", seg.duration)
            s += "\(segmentPrefix)\(seg.sequence).\(fileExtension)\n"
        }
        return s
    }

    /// HLS packed audio must start with an ID3 PRIV frame
    /// "com.apple.streaming.transportStreamTimestamp" holding the segment's first
    /// sample time as a 33-bit 90 kHz count (HLS spec RFC 8216 §3.4).
    public static func timestampTag(samples: Int64, sampleRate: Int) -> [UInt8] {
        let ts = UInt64(samples) * 90000 / UInt64(max(1, sampleRate)) & 0x1_FFFF_FFFF
        let owner = Array("com.apple.streaming.transportStreamTimestamp".utf8) + [0]
        let payload = owner + (0..<8).map { UInt8(truncatingIfNeeded: ts >> (56 - 8 * $0)) }
        func syncsafe(_ v: Int) -> [UInt8] { [UInt8((v >> 21) & 0x7F), UInt8((v >> 14) & 0x7F), UInt8((v >> 7) & 0x7F), UInt8(v & 0x7F)] }
        let frame = Array("PRIV".utf8) + syncsafe(payload.count) + [0, 0] + payload
        return Array("ID3".utf8) + [4, 0, 0] + syncsafe(frame.count) + frame
    }
}

// MARK: - Live Pause bar

/// The Live Pause control (user guide 2015 p.31): the bar spans what is recorded,
/// from the oldest second held to the live broadcast; the knob is where playback is.
/// Left label: time from the start of the recording to the knob; right label: how far
/// behind live, as "-mm:ss" (SilverDB 0x0dad1065 / 0x0dad1066).
public struct LivePauseBar: Equatable, Sendable {
    /// Seconds recorded (0…15 min).
    public let recorded: TimeInterval
    /// Seconds behind the live broadcast (0…recorded).
    public let behind: TimeInterval

    public init(recorded: TimeInterval, behind: TimeInterval) {
        let r = max(0, recorded.isFinite ? recorded : 0)
        self.recorded = r
        self.behind = min(r, max(0, behind.isFinite ? behind : 0))
    }

    public var position: TimeInterval { recorded - behind }
    public var fraction: Double { recorded > 0 ? position / recorded : 1 }
    public var isLive: Bool { behind < 1 }

    /// Where a drag on a `width`-wide bar puts playback, as seconds behind live.
    /// Dragging all the way right is live ("Catch up to the live broadcast").
    public func behind(atFraction f: Double) -> TimeInterval {
        let f = min(1, max(0, f.isFinite ? f : 1))
        return recorded * (1 - f)
    }

    /// ⟲30 (tap): 30 s further back, not past the oldest second held.
    public func skippingBack(_ s: TimeInterval = LivePauseState.skipInterval) -> TimeInterval {
        min(recorded, behind + s)
    }

    /// ▶▶ (tap 30 s, touch and hold about 10 s per step): towards live, not past it.
    public func skippingForward(_ s: TimeInterval = LivePauseState.skipInterval) -> TimeInterval {
        max(0, behind - s)
    }

    public static func label(_ t: TimeInterval) -> (minutes: Int, seconds: Int) {
        let s = max(0, Int(t.isFinite ? t : 0))
        return (s / 60, s % 60)
    }
}

// MARK: - Bad streams

/// What the radio does when a station does not play. Each tune gets `attempts`
/// tries: the Live Pause path (recorder + local HLS) first, then AVPlayer straight on
/// the stream URL (some servers send formats the recorder cannot cut). A station that
/// fails both is marked dead for the session; seek and scan skip dead stations, and
/// when the user got there by seeking, the radio moves on in the same direction. A
/// station the user picked directly stays tuned and shows "No Radio Signal".
public struct RadioStreamFailover: Equatable, Sendable {
    public enum Path: Equatable, Sendable { case timeshift, direct }
    public enum Reason: Equatable, Sendable { case timeout, httpError(Int), notAudio, playerFailed, ended }
    public enum HowTuned: Equatable, Sendable { case direct, seekForward, seekBackward, scan }
    public enum Decision: Equatable, Sendable {
        case retry(Path)
        case seek(forward: Bool)
        case noSignal
    }

    /// Seconds without the first audio before the attempt counts as failed.
    public static let startTimeout: TimeInterval = 10
    /// Seconds a running stream may deliver nothing before it counts as dropped.
    public static let stallTimeout: TimeInterval = 15

    public private(set) var dead: Set<String> = []
    private var tried: [String: [Path]] = [:]

    public init() {}

    /// The first path to try for a station: HLS streams have nothing to cut and go direct.
    public func firstPath(isHLS: Bool) -> Path { isHLS ? .direct : .timeshift }

    public mutating func started(_ stationID: String, path: Path) {
        tried[stationID, default: []].append(path)
    }

    /// A station that plays is alive again (it may have been down earlier).
    public mutating func playing(_ stationID: String) {
        dead.remove(stationID)
        tried[stationID] = nil
    }

    public mutating func failed(_ stationID: String, reason: Reason, how: HowTuned, othersAvailable: Bool) -> Decision {
        let paths = tried[stationID] ?? []
        // The recorder could not read it (or the server refused the recorder's request):
        // AVPlayer may still play it.
        if paths.last == .timeshift, !paths.contains(.direct) {
            return .retry(.direct)
        }
        dead.insert(stationID)
        tried[stationID] = nil
        switch how {
        case .direct: return .noSignal
        case .seekForward, .scan: return othersAvailable ? .seek(forward: true) : .noSignal
        case .seekBackward: return othersAvailable ? .seek(forward: false) : .noSignal
        }
    }

    /// Refresh (Local Stations): every station gets another chance.
    public mutating func reset() {
        dead.removeAll()
        tried.removeAll()
    }
}

// MARK: - Scan

/// Touch and hold ⏮ / ⏭ "until the screen says Scanning" (user guide 2015 p.30): the
/// radio steps through the stations, staying on each for `dwell` seconds, until the
/// screen is tapped. The firmware's dwell time is not documented; 5 s is assumed.
public enum RadioScan {
    public static let holdToStart: TimeInterval = 0.5
    public static let dwell: TimeInterval = 5
}
