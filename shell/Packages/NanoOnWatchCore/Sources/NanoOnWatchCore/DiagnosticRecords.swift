import Foundation

/// The kinds of file the app keeps in its local Diagnostics folder. Each file is the
/// JSON the producer gave us: a MetricKit metric payload, a MetricKit diagnostic
/// payload, or one main-run-loop wake sample (the 3D body's idle cost).
public enum DiagnosticRecordKind: String, CaseIterable, Codable, Sendable {
    case metric
    case diagnostic
    case wake
}

/// One stored record, identified by its file name. The name carries the UTC time the
/// record was received, so retention needs no file metadata.
public struct DiagnosticRecordFile: Equatable, Sendable {
    public let name: String
    public let kind: DiagnosticRecordKind
    public let date: Date

    public init(name: String, kind: DiagnosticRecordKind, date: Date) {
        self.name = name
        self.kind = kind
        self.date = date
    }
}

/// The app's own JSON records folder: writes date-named files and deletes anything
/// older than 30 days. Nothing here touches the network.
public struct DiagnosticRecordStore: Sendable {
    /// How long records are kept.
    public static let retentionDays = 30
    public static let folderName = "Diagnostics"

    /// Documents/Diagnostics: the app's Documents folder is shared (UIFileSharingEnabled),
    /// so the records can be copied out from the Files app or Finder's Files tab. The
    /// nano screen gets no row for them: the original has no such screen. The Finder
    /// inbox scan reads only Documents/Music and loose files in Documents, so this
    /// folder is never imported as music.
    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appending(path: "Documents", directoryHint: .isDirectory)
        return base.appending(path: folderName, directoryHint: .isDirectory)
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: File names

    private static let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return c
    }()

    /// `kind-yyyyMMdd-HHmmss.json` in UTC, with `-N` appended when more than one
    /// record arrives in the same second.
    public static func fileName(kind: DiagnosticRecordKind, date: Date, ordinal: Int? = nil) -> String {
        let c = utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let stamp = String(format: "%04d%02d%02d-%02d%02d%02d",
                           c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let suffix = ordinal.map { "-\($0)" } ?? ""
        return "\(kind.rawValue)-\(stamp)\(suffix).json"
    }

    /// Reads a file name written by `fileName`; nil for anything else.
    public static func parse(fileName: String) -> DiagnosticRecordFile? {
        guard fileName.hasSuffix(".json") else { return nil }
        let base = String(fileName.dropLast(5))
        let parts = base.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 || parts.count == 4,
              let kind = DiagnosticRecordKind(rawValue: parts[0]),
              parts[1].count == 8, parts[2].count == 6,
              parts[1].allSatisfy(\.isNumber), parts[2].allSatisfy(\.isNumber) else { return nil }
        if parts.count == 4 {
            guard !parts[3].isEmpty, parts[3].allSatisfy({ $0.isNumber }), Int(parts[3]) != nil else { return nil }
        }
        let day = parts[1], time = parts[2]
        func number(_ s: String, _ start: Int, _ length: Int) -> Int? { Int(s.dropFirst(start).prefix(length)) }
        guard let year = number(day, 0, 4), let month = number(day, 4, 2), let dom = number(day, 6, 2),
              let hour = number(time, 0, 2), let minute = number(time, 2, 2), let second = number(time, 4, 2) else { return nil }
        var comps = NSDateComponents() as DateComponents
        comps.calendar = utc
        comps.timeZone = utc.timeZone
        comps.year = year; comps.month = month; comps.day = dom
        comps.hour = hour; comps.minute = minute; comps.second = second
        guard let date = utc.date(from: comps),
              utc.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date).year == year
        else { return nil }
        return DiagnosticRecordFile(name: fileName, kind: kind, date: date)
    }

    /// Which records are older than the retention window at `now`. A record exactly
    /// 30 days old is kept; anything older is deleted.
    public static func filesToDelete(_ files: [DiagnosticRecordFile], now: Date,
                                     retentionDays: Int = DiagnosticRecordStore.retentionDays) -> [String] {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86_400)
        return files.filter { $0.date < cutoff }.map(\.name).sorted()
    }

    // MARK: Disk

    /// Writes one record and returns its URL. Creates the folder if needed.
    @discardableResult
    public func write(kind: DiagnosticRecordKind, data: Data, date: Date = Date(),
                      fileManager: FileManager = .default) throws -> URL {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        var ordinal: Int?
        var url = directory.appending(path: Self.fileName(kind: kind, date: date))
        while fileManager.fileExists(atPath: url.path) {
            let next = (ordinal ?? 0) + 1
            ordinal = next
            url = directory.appending(path: Self.fileName(kind: kind, date: date, ordinal: next))
        }
        try data.write(to: url, options: .atomic)
        return url
    }

    /// Deletes records older than `retentionDays` and returns their names. Files that
    /// do not follow the record naming scheme are left alone.
    @discardableResult
    public func prune(now: Date = Date(), retentionDays: Int = DiagnosticRecordStore.retentionDays,
                      fileManager: FileManager = .default) -> [String] {
        guard let urls = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        let records = urls.compactMap { Self.parse(fileName: $0.lastPathComponent) }
        let doomed = Self.filesToDelete(records, now: now, retentionDays: retentionDays)
        var deleted: [String] = []
        for name in doomed {
            let url = directory.appending(path: name)
            if (try? fileManager.removeItem(at: url)) != nil { deleted.append(name) }
        }
        return deleted
    }

    /// Stored record files, oldest first (same-second records in the order they were
    /// written). Excludes anything not written by this store.
    public func files(fileManager: FileManager = .default) -> [URL] {
        guard let urls = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return [] }
        func ordinal(_ name: String) -> Int {
            let parts = name.dropLast(5).split(separator: "-")
            return parts.count == 4 ? Int(parts[3]) ?? 0 : 0
        }
        return urls.compactMap { url -> (URL, Date)? in
            guard let record = Self.parse(fileName: url.lastPathComponent) else { return nil }
            return (url, record.date)
        }
        .sorted { a, b in
            if a.1 != b.1 { return a.1 < b.1 }
            let oa = ordinal(a.0.lastPathComponent), ob = ordinal(b.0.lastPathComponent)
            if oa != ob { return oa < ob }
            return a.0.lastPathComponent < b.0.lastPathComponent
        }
        .map(\.0)
    }
}

/// One 10-second sample of main-run-loop wake-ups while the 3D body is idle, stored
/// as JSON next to the MetricKit records.
public struct WakeSampleRecord: Codable, Equatable, Sendable {
    public let kind: String = DiagnosticRecordKind.wake.rawValue
    /// Seconds since 1970 when the 10-second sample began.
    public let startedAt: Double
    public let durationSeconds: Double
    public let wakes: Int
    public let wakesPerSecond: Double

    public init(startedAt: Double, durationSeconds: Double = 10, wakes: Int) {
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.wakes = wakes
        self.wakesPerSecond = durationSeconds > 0 ? Double(wakes) / durationSeconds : 0
    }
}
