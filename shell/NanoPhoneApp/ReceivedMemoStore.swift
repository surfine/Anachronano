import AVFoundation
import NanoOnWatchCore
import Observation

/// Voice memos that came from the watch or were recorded here, kept in Documents/Voice Memos (the
/// nano's memos went to iTunes' "Voice Memos" playlist the same way). A memo is
/// written and indexed before the watch is told it may delete its copy.
@MainActor
@Observable
final class ReceivedMemoStore: MemoInbox {
    struct Memo: Identifiable, Codable, Equatable {
        var record: VoiceMemoRecord
        var fileName: String
        var receivedAt: Date
        /// What the listener calls it.
        var title: String?
        /// The song or episode that was playing when it was spoken.
        var heard: String?
        var id: String { record.id }
    }

    /// Newest recording first.
    private(set) var memos: [Memo] = []
    private(set) var playingID: String?
    /// 1, 2 or a half, for the nano 7's speed button.
    var rate: Float = 1 { didSet { player?.rate = rate } }
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private let demo: Bool
    let folder = URL.documentsDirectory.appending(path: "Voice Memos", directoryHint: .isDirectory)
    private var indexURL: URL { folder.appending(path: ".index.json") }

    init(demo: Bool) {
        self.demo = demo
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func load() {
        #if DEBUG
        if demo {
            memos = DemoData.memos(in: folder)
            return
        }
        #endif
        guard let data = try? Data(contentsOf: indexURL),
              let list = try? JSONDecoder().decode([Memo].self, from: data) else { return }
        memos = list.filter { FileManager.default.fileExists(atPath: url(of: $0).path) }
        recover()
        for memo in memos where memo.fileName.hasSuffix(Self.open) { wrap(memo) }
    }

    private static let open = "." + VoiceMemoNaming.recordingExtension

    /// Recordings the app did not live to close: they play up to that moment.
    private func recover() {
        let known = Set(memos.map(\.fileName))
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for file in files where file.lastPathComponent.hasSuffix(Self.open) && !known.contains(file.lastPathComponent) {
            guard let sound = try? AVAudioFile(forReading: file), sound.length > 0 else { continue }
            let date = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
            keep(VoiceMemoRecord(id: UUID().uuidString, date: date, duration: Double(sound.length) / sound.processingFormat.sampleRate,
                                 tag: .memo, fileName: file.lastPathComponent))
        }
    }

    /// The same sound in an M4A, as other apps like it. The original goes only once
    /// the new file is there and is as long.
    private func wrap(_ memo: Memo) {
        wrapping[memo.id] = Task {
            defer { wrapping[memo.id] = nil }
            let from = url(of: memo), to = from.deletingPathExtension().appendingPathExtension("m4a")
            try? FileManager.default.removeItem(at: to)
            guard let export = AVAssetExportSession(asset: AVURLAsset(url: from), presetName: AVAssetExportPresetPassthrough),
                  (try? await export.export(to: to, as: .m4a)) != nil,
                  let seconds = try? await AVURLAsset(url: to).load(.duration).seconds,
                  seconds > memo.record.duration - 1, contains(memoID: memo.id) else { return }
            change(memo.id) {
                $0.fileName = to.lastPathComponent
                $0.record.fileName = to.lastPathComponent
            }
            // Sound that is playing keeps its open file.
            try? FileManager.default.removeItem(at: from)
        }
    }

    @ObservationIgnored private var wrapping: [String: Task<Void, Never>] = [:]
    /// Returns when the memo's file is the one it keeps.
    func settle(_ id: String) async { await wrapping[id]?.value }

    /// Once its words are made, a memo is locked with the iPhone.
    func lock(_ id: String) {
        guard let memo = memos.first(where: { $0.id == id }) else { return }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url(of: memo).path)
    }

    func url(of memo: Memo) -> URL { folder.appending(path: memo.fileName) }

    // MARK: MemoInbox

    func contains(memoID: String) -> Bool { memos.contains { $0.id == memoID } }

    func save(fileAt source: URL, record: VoiceMemoRecord) throws {
        // Named like the nano's Recordings files: by date, so Files sorts them.
        let ext = (record.fileName ?? "").hasSuffix(Self.open) ? VoiceMemoNaming.recordingExtension : "m4a"
        let name = VoiceMemoNaming.fileName(for: record.date, id: record.id, ext: ext)
        let dest = folder.appending(path: name)
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.copyItem(at: source, to: dest)
        let memo = Memo(record: record, fileName: name, receivedAt: Date())
        try index(memo)
        if ext != "m4a" { wrap(memo) }
        onReceived()
    }

    /// A memo came from the watch.
    @ObservationIgnored var onReceived: () -> Void = {}

    private func index(_ memo: Memo) throws {
        var list = memos.filter { $0.id != memo.id }
        list.append(memo)
        list.sort { $0.record.date > $1.record.date }
        if !demo { try JSONEncoder().encode(list).write(to: indexURL, options: .atomic) }
        memos = list
    }

    /// A memo recorded into the folder on this iPhone.
    @discardableResult
    func keep(_ record: VoiceMemoRecord, heard: String? = nil) -> Memo {
        let memo = Memo(record: record, fileName: record.fileName ?? "", receivedAt: Date(), heard: heard)
        try? index(memo)
        wrap(memo)
        return memo
    }

    func rename(_ id: String, to title: String) { change(id) { $0.title = title.isEmpty ? nil : title } }
    func setTag(_ id: String, _ tag: VoiceMemoTag) { change(id) { $0.record.tag = tag } }

    private func change(_ id: String, _ edit: (inout Memo) -> Void) {
        guard var memo = memos.first(where: { $0.id == id }) else { return }
        edit(&memo)
        try? index(memo)
    }

    // MARK: Playback and deletion (on the iPhone only; the watch copy is already gone)

    var isPlaying: Bool { player?.isPlaying == true }
    var position: TimeInterval { player?.currentTime ?? 0 }

    func seek(_ memo: Memo, to time: TimeInterval) {
        if playingID != memo.id { togglePlay(memo) }
        player?.currentTime = time
        if player?.isPlaying == false { player?.play() }
    }

    /// Holds the place, where `togglePlay` lets go of it.
    func pausePlaying() { player?.pause() }
    func resumePlaying() { player?.play() }

    func stopPlaying() {
        player?.stop()
        player = nil
        playingID = nil
    }

    func togglePlay(_ memo: Memo) {
        if playingID == memo.id {
            player?.stop()
            playingID = nil
            return
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            player = try AVAudioPlayer(contentsOf: url(of: memo))
            player?.enableRate = true
            player?.rate = rate
            player?.play()
            playingID = memo.id
        } catch {
            playingID = nil
        }
    }

    /// Called by the list's timer to clear the play state at the end.
    func tick() {
        if playingID != nil, player?.isPlaying != true { playingID = nil }
    }

    func delete(_ old: Memo) {
        guard let memo = memos.first(where: { $0.id == old.id }) else { return }
        if playingID == memo.id { player?.stop(); playingID = nil }
        try? FileManager.default.removeItem(at: url(of: memo))
        memos.removeAll { $0.id == memo.id }
        if !demo { try? JSONEncoder().encode(memos).write(to: indexURL, options: .atomic) }
    }
}
