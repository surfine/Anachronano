import Foundation

/// User guide p.46: Memo, Podcast, Interview, Lecture, Idea, Meeting.
public enum VoiceMemoTag: String, CaseIterable, Codable, Sendable {
    case memo = "Memo"
    case podcast = "Podcast"
    case interview = "Interview"
    case lecture = "Lecture"
    case idea = "Idea"
    case meeting = "Meeting"
    /// Only the nano 7 has it (SilverDB 0x0dad11a5).
    case presentation = "Presentation"

    public var titleZhTW: String {
        switch self {
        case .memo: "備忘錄"
        case .podcast: "Podcast"
        case .interview: "訪談"
        case .lecture: "演講"
        case .idea: "靈感"
        case .meeting: "會議"
        case .presentation: "簡報"
        }
    }

    public func title(_ language: PlayerLanguage) -> String {
        language == .zhTW ? titleZhTW : rawValue
    }

    /// The nano 6's labels, in its order.
    public static let nano6 = allCases.filter { $0 != .presentation }

    /// The nano 6's label button.
    public var next: VoiceMemoTag {
        let all = Self.nano6
        guard let i = all.firstIndex(of: self) else { return .memo }
        return all[(i + 1) % all.count]
    }
}

/// Where a memo is on its way to the iPhone. The nano moves memos into iTunes'
/// "Voice Memos" playlist and removes them from the iPod (user guide p.46); the
/// watch deletes one only after the iPhone confirms it has the file.
public enum MemoTransferState: String, Codable, Sendable {
    case pending
    case sending
}

public struct VoiceMemoRecord: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let date: Date
    public let duration: TimeInterval
    public var tag: VoiceMemoTag
    /// The M4A file in the Recordings folder; nil only for screenshot stand-ins.
    public var fileName: String?
    public var transfer: MemoTransferState

    public init(id: String, date: Date, duration: TimeInterval, tag: VoiceMemoTag,
                fileName: String? = nil, transfer: MemoTransferState = .pending) {
        self.id = id
        self.date = date
        self.duration = duration
        self.tag = tag
        self.fileName = fileName
        self.transfer = transfer
    }

    /// The list shows the label, then the date and time it was recorded (user guide
    /// p.45–46) and the length.
    public func detailLine(_ language: PlayerLanguage, timeZone: TimeZone = .current) -> String {
        "\(VoiceMemoNaming.dateTime(date, language, timeZone: timeZone))  \(VoiceMemoNaming.duration(duration))"
    }
}

public enum VoiceMemoNaming {
    /// A recording under way. Every AAC frame stands on its own, so a file cut off by a
    /// crash or an empty battery plays up to that moment; an M4A would not open at all.
    public static let recordingExtension = "aac"

    /// `Recordings/` file name: the start time, so files sort by date like the list.
    public static func fileName(for date: Date, id: String, ext: String = "m4a") -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(format: "%04d%02d%02d-%02d%02d%02d",
                           c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        return "\(stamp)-\(LibraryFiles.safe(id).prefix(8)).\(ext)"
    }

    public static func duration(_ t: TimeInterval) -> String {
        let s = max(0, Int(t.rounded(.down)))
        if s >= 3600 {
            return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
        }
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    public static func dateTime(_ date: Date, _ language: PlayerLanguage, timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let h = c.hour ?? 0, m = c.minute ?? 0
        let h12 = h % 12 == 0 ? 12 : h % 12
        if language == .zhTW {
            return String(format: "%d/%d/%d %@%d:%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                          h < 12 ? "上午" : "下午", h12, m)
        }
        return String(format: "%d/%d/%02d %d:%02d %@", c.month ?? 0, c.day ?? 0, (c.year ?? 0) % 100,
                      h12, m, h < 12 ? "AM" : "PM")
    }
}

public struct VoiceMemoState: Equatable, Sendable {
    public var isRecording: Bool = false
    public var isPaused: Bool = false
    /// Seconds recorded so far, as reported by the recorder.
    public var elapsed: TimeInterval = 0
    /// Average input level in dBFS, as reported by the recorder's meter.
    public var inputPower: Double = VUMeter.floorDB
    /// Newest first.
    public var memos: [VoiceMemoRecord] = []
    /// The recording in progress: its ID, start time and file in Recordings/.
    public private(set) var recordingID: String?
    public private(set) var recordingDate: Date?
    public private(set) var recordingFileName: String?
    /// The memo being played back from the list, if any.
    public var playingMemoID: String?
    /// The words of the latest memos, from the iPhone.
    public var notes: [MemoNote] = []
    /// The last recording did not start, or stopped by itself.
    public var failed = false

    public init() {}

    /// Record button: start, pause, or resume.
    public mutating func toggleRecord(id: String = UUID().uuidString, date: Date = Date()) {
        if !isRecording {
            isRecording = true
            isPaused = false
            failed = false
            elapsed = 0
            inputPower = VUMeter.floorDB
            recordingID = id
            recordingDate = date
            recordingFileName = VoiceMemoNaming.fileName(for: date, id: id, ext: VoiceMemoNaming.recordingExtension)
            playingMemoID = nil
        } else {
            isPaused.toggle()
        }
    }

    /// Stop button. A memo shorter than 0.2 s is dropped, as before.
    /// Returns the saved memo so the app can persist it.
    @discardableResult
    public mutating func stopAndSave(id: String? = nil, date: Date? = nil, fileName: String? = nil) -> VoiceMemoRecord? {
        guard isRecording else { return nil }
        var saved: VoiceMemoRecord?
        if elapsed > 0.2 {
            let memo = VoiceMemoRecord(
                id: id ?? recordingID ?? UUID().uuidString,
                date: date ?? recordingDate ?? Date(),
                duration: elapsed, tag: .memo,
                fileName: fileName ?? recordingFileName
            )
            memos.insert(memo, at: 0)
            saved = memo
        }
        isRecording = false
        isPaused = false
        elapsed = 0
        inputPower = VUMeter.floorDB
        recordingID = nil
        recordingDate = nil
        recordingFileName = nil
        return saved
    }

    /// The recorder could not start (no microphone permission): leave without a memo.
    public mutating func abandonRecording() {
        isRecording = false
        isPaused = false
        elapsed = 0
        inputPower = VUMeter.floorDB
        recordingID = nil
        recordingDate = nil
        recordingFileName = nil
    }

    public mutating func setTag(id: String, tag: VoiceMemoTag) {
        if let idx = memos.firstIndex(where: { $0.id == id }) {
            memos[idx].tag = tag
        }
    }

    @discardableResult
    public mutating func deleteMemo(id: String) -> VoiceMemoRecord? {
        guard let i = memos.firstIndex(where: { $0.id == id }) else { return nil }
        if playingMemoID == id { playingMemoID = nil }
        return memos.remove(at: i)
    }

    // MARK: - Transfer to the iPhone

    /// Memos waiting to go to the iPhone, oldest first.
    public var pendingTransfers: [VoiceMemoRecord] {
        memos.filter { $0.transfer == .pending && $0.fileName != nil }.reversed()
    }

    public mutating func markSending(id: String) {
        if let i = memos.firstIndex(where: { $0.id == id }) { memos[i].transfer = .sending }
    }

    /// The transfer failed or was cancelled; try again at the next sync.
    public mutating func transferFailed(id: String) {
        if let i = memos.firstIndex(where: { $0.id == id }) { memos[i].transfer = .pending }
    }

    /// The iPhone confirmed it saved the memo: remove it from the watch. Returns the
    /// removed memo so the caller can delete its file. A confirmation for a memo
    /// that was never sent is ignored, so a stray message cannot delete a recording.
    @discardableResult
    public mutating func confirmTransferred(id: String) -> VoiceMemoRecord? {
        guard let i = memos.firstIndex(where: { $0.id == id }), memos[i].transfer == .sending else { return nil }
        if playingMemoID == id { playingMemoID = nil }
        return memos.remove(at: i)
    }
}

/// The voice-memo VU meter (n6_0263 plate, n6_0268 needle, n6_0264 glass and pivot).
public enum VUMeter {
    public static let floorDB: Double = -60

    /// The plate's printed scale, measured from the 240x240 bitmap: each mark's
    /// angle from straight up about the pivot (120, 166). The marks read 50, 30, 20,
    /// 10, 7, 5, 0; they are taken as dB below full scale.
    public static let scale: [(db: Double, degrees: Double)] = [
        (-50, -53.0), (-30, -38.8), (-20, -20.2), (-10, 0.0), (-7, 22.8), (-5, 39.6), (0, 53.4),
    ]

    public static let pivot = (x: 120.0, y: 166.0)

    /// Needle angle for an input level, clamped to the ends of the scale.
    public static func needleDegrees(forDB db: Double) -> Double {
        guard db.isFinite else { return scale[0].degrees }
        if db <= scale[0].db { return scale[0].degrees }
        if db >= scale[scale.count - 1].db { return scale[scale.count - 1].degrees }
        for k in 1..<scale.count where db <= scale[k].db {
            let (d0, a0) = scale[k - 1], (d1, a1) = scale[k]
            return a0 + (db - d0) / (d1 - d0) * (a1 - a0)
        }
        return scale[scale.count - 1].degrees
    }

    /// A VU needle rises and falls over about 300 ms. One step of that ballistics:
    /// move `current` toward `target` by the fraction a 300 ms time constant allows in `dt`.
    public static func smoothed(current: Double, target: Double, dt: TimeInterval, timeConstant: TimeInterval = 0.3) -> Double {
        guard dt > 0, timeConstant > 0 else { return current }
        let k = 1 - exp(-dt / timeConstant)
        return current + (target - current) * k
    }
}

/// What the store reports so the app can persist voice memos.
public enum VoiceMemoEvent: Equatable, Sendable {
    case saved(VoiceMemoRecord)
    case updated(VoiceMemoRecord)
    case deleted(VoiceMemoRecord)
}
