import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Local diagnostics records retention")
struct DiagnosticRecordStoreTests {
    func tempStore() -> (DiagnosticRecordStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "diag-\(UUID().uuidString)", directoryHint: .isDirectory)
        return (DiagnosticRecordStore(directory: dir), dir)
    }

    func epoch(_ iso: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withFullDate, .withTime, .withTimeZone, .withColonSeparatorInTime]
        return f.date(from: iso)!
    }

    @Test("File names carry kind and UTC time, and parse back")
    func naming() {
        let date = epoch("2026-12-19T04:15:30Z")
        let name = DiagnosticRecordStore.fileName(kind: .metric, date: date)
        #expect(name == "metric-20261219-041530.json")
        let parsed = DiagnosticRecordStore.parse(fileName: name)
        #expect(parsed?.kind == .metric)
        #expect(parsed?.date == date)
        #expect(DiagnosticRecordStore.parse(fileName: "diagnostic-20261219-041530-2.json")?.kind == .diagnostic)
        #expect(DiagnosticRecordStore.parse(fileName: "wake-20261219-041530.json")?.kind == .wake)
        #expect(DiagnosticRecordStore.parse(fileName: "notes.json") == nil)
        #expect(DiagnosticRecordStore.parse(fileName: "metric-20261399-041530.json") == nil)
        #expect(DiagnosticRecordStore.parse(fileName: "metric-20261219-041530-abc.json") == nil)
        #expect(DiagnosticRecordStore.parse(fileName: "other-20261219-041530.json") == nil)
    }

    @Test("Same-second records get distinct files")
    func collision() throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let date = epoch("2026-12-19T04:15:30Z")
        let a = try store.write(kind: .diagnostic, data: Data("a".utf8), date: date)
        let b = try store.write(kind: .diagnostic, data: Data("b".utf8), date: date)
        let c = try store.write(kind: .diagnostic, data: Data("c".utf8), date: date)
        #expect(a.lastPathComponent == "diagnostic-20261219-041530.json")
        #expect(b.lastPathComponent == "diagnostic-20261219-041530-1.json")
        #expect(c.lastPathComponent == "diagnostic-20261219-041530-2.json")
        #expect(try Data(contentsOf: b) == Data("b".utf8))
        #expect(store.files().map(\.lastPathComponent) == [a, b, c].map(\.lastPathComponent))
    }

    @Test("Retention keeps 30 days and deletes anything older; unrelated files are left alone")
    func retention() throws {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = epoch("2026-12-19T04:15:30Z")
        let day = 86_400.0
        let old = try store.write(kind: .metric, data: Data("old".utf8), date: now.addingTimeInterval(-31 * day))
        let boundary = try store.write(kind: .diagnostic, data: Data("30d".utf8), date: now.addingTimeInterval(-30 * day))
        let recent = try store.write(kind: .wake, data: Data("new".utf8), date: now.addingTimeInterval(-29 * day))
        let today = try store.write(kind: .metric, data: Data("now".utf8), date: now)
        let unrelated = dir.appending(path: "readme.txt")
        try Data("keep".utf8).write(to: unrelated)

        let deleted = store.prune(now: now)
        #expect(deleted == [old.lastPathComponent])
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: boundary.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
        #expect(FileManager.default.fileExists(atPath: today.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(store.files().count == 3)

        // Pure rule: exactly 30 days stays, one second older goes.
        let entries = [
            DiagnosticRecordFile(name: "a", kind: .metric, date: now.addingTimeInterval(-30 * day)),
            DiagnosticRecordFile(name: "b", kind: .metric, date: now.addingTimeInterval(-30 * day - 1)),
            DiagnosticRecordFile(name: "c", kind: .metric, date: now.addingTimeInterval(-31 * day)),
            DiagnosticRecordFile(name: "d", kind: .metric, date: now),
        ]
        #expect(DiagnosticRecordStore.filesToDelete(entries, now: now) == ["b", "c"])
        #expect(DiagnosticRecordStore.retentionDays == 30)
    }

    @Test("Wake sample records its duration and per-second wake count")
    func wakeRecord() throws {
        let record = WakeSampleRecord(startedAt: 1_800_000_000, durationSeconds: 10, wakes: 1830)
        #expect(record.kind == "wake")
        #expect(record.wakesPerSecond == 183)
        let data = try JSONEncoder().encode(record)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(obj?["kind"] as? String == "wake")
        #expect(obj?["wakes"] as? Int == 1830)
        #expect(obj?["wakesPerSecond"] as? Double == 183)
    }
}
