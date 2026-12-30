import AVFoundation
import NanoOnWatchCore
import Observation

/// Records voice memos on the iPhone, for every face. A finished memo joins the
/// ones from the watch in `ReceivedMemoStore`.
///
/// What went wrong for others is watched for here: a recording that never began, one
/// that stopped by itself when headphones left, and one lost because the app ended.
@MainActor
@Observable
final class MemoRecorder {
    enum Phase { case idle, recording, paused }

    private(set) var phase: Phase = .idle
    private(set) var elapsed: TimeInterval = 0
    /// The latest loudness, 0…1, newest last: what the screen draws.
    private(set) var levels: [Double] = []
    /// The listener said no to the microphone.
    private(set) var isDenied = false
    /// The microphone gave nothing: said out loud, never found out at the end.
    private(set) var failed = false
    /// The microphone in use, by its own name.
    private(set) var microphone = ""
    static let shownLevels = 64

    /// Every change, for the Lock Screen.
    @ObservationIgnored var onChange: () -> Void = {}
    /// After a memo is kept or let go, for the music to go on.
    @ObservationIgnored var onEnd: (ReceivedMemoStore.Memo?) -> Void = { _ in }

    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var record: (id: String, date: Date, name: String)?
    @ObservationIgnored private var heard: String?
    @ObservationIgnored private var metering: Task<Void, Never>?
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    @ObservationIgnored private let store: ReceivedMemoStore

    init(store: ReceivedMemoStore) { self.store = store }

    static var isAllowed: Bool { AVAudioApplication.shared.recordPermission == .granted }

    /// `quiet` pauses whatever this app is playing, once the microphone is allowed.
    /// `heard` is what was playing: a thought often belongs to a song.
    func start(heard: String? = nil, quiet: () -> Void) async {
        guard phase == .idle, record == nil else { return }
        let now = Date(), id = UUID().uuidString
        record = (id, now, VoiceMemoNaming.fileName(for: now, id: id, ext: VoiceMemoNaming.recordingExtension))
        guard await AVAudioApplication.requestRecordPermission(), let record else {
            isDenied = true
            self.record = nil
            return
        }
        isDenied = false
        failed = false
        self.heard = heard
        quiet()
        store.stopPlaying()
        do {
            let session = AVAudioSession.sharedInstance()
            // AirPods at their best where they can, their phone quality where they cannot.
            try session.setCategory(.record, mode: .default, options: [.allowBluetoothHFP, .bluetoothHighQualityRecording])
            // A ringing phone is no reason to stop, and the start and stop can be felt.
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
            try session.setActive(true)
            let r = try AVAudioRecorder(url: store.folder.appending(path: record.name), settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVAudioFileTypeKey: kAudioFileAAC_ADTSType,
                AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ])
            r.isMeteringEnabled = true
            guard r.record() else { throw CocoaError(.fileWriteUnknown) }
            recorder = r
        } catch {
            try? FileManager.default.removeItem(at: store.folder.appending(path: record.name))
            self.record = nil
            failed = true
            giveBack()
            onEnd(nil)
            return
        }
        elapsed = 0
        levels = []
        phase = .recording
        nameMicrophone()
        meter()
        watch()
        onChange()
    }

    private func watch() {
        let center = NotificationCenter.default, session = AVAudioSession.sharedInstance()
        // A call: what was said is kept, and it goes on by itself when the system says so.
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let began = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated {
                if began { self?.pause() } else if options.contains(.shouldResume) { self?.resume() }
            }
        })
        // Headphones taken off or put on: go on with the microphone that is there.
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.microphoneChanged()
            }
        })
    }

    private func microphoneChanged() {
        nameMicrophone()
        if phase == .recording, recorder?.isRecording == false { recorder?.record() }
    }

    private func nameMicrophone() {
        microphone = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? ""
    }

    func pause() {
        guard phase == .recording else { return }
        recorder?.pause()
        phase = .paused
        onChange()
    }

    func resume() {
        guard phase == .paused else { return }
        try? AVAudioSession.sharedInstance().setActive(true)
        if recorder?.record() == true {
            failed = false
            phase = .recording
            onChange()
        }
    }

    /// Closes the file and keeps it. Under half a second there is nothing to keep.
    @discardableResult
    func stop() -> ReceivedMemoStore.Memo? {
        guard let recorder, let record else { return nil }
        let seconds = recorder.currentTime
        recorder.stop()
        end()
        let url = store.folder.appending(path: record.name)
        var memo: ReceivedMemoStore.Memo?
        if seconds >= 0.5 {
            memo = store.keep(VoiceMemoRecord(id: record.id, date: record.date, duration: seconds, tag: .memo, fileName: record.name),
                              heard: heard)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
        onChange()
        onEnd(memo)
        return memo
    }

    private func end() {
        metering?.cancel()
        metering = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        recorder = nil
        record = nil
        phase = .idle
        giveBack()
    }

    /// The session is for playing again, and other apps may go on.
    private func giveBack() {
        let session = AVAudioSession.sharedInstance()
        try? session.setPrefersNoInterruptionsFromSystemAlerts(false)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(.playback)
    }

    private func meter() {
        metering = Task { [weak self] in
            var last = 0.0, still = 0
            while !Task.isCancelled {
                guard let self, let recorder else { return }
                if phase == .recording {
                    recorder.updateMeters()
                    elapsed = recorder.currentTime
                    // -50 dB is a quiet room; speech is around -25.
                    let db = Double(recorder.averagePower(forChannel: 0))
                    levels.append(max(0, min(1, (db + 50) / 45)))
                    if levels.count > Self.shownLevels { levels.removeFirst(levels.count - Self.shownLevels) }
                    // The clock must move. A second without: once more; two: say so.
                    still = elapsed > last ? 0 : still + 1
                    last = elapsed
                    if still == 12 { recorder.record() }
                    if still >= 25 {
                        still = 0
                        pause()
                        failed = true
                    }
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    #if DEBUG
    /// Simulator screenshots: a recording under way, without the microphone.
    func showDemo() {
        phase = .recording
        elapsed = 83
        microphone = "iPhone"
        levels = (0..<Self.shownLevels).map { 0.12 + 0.75 * abs(sin(Double($0) * 0.37) * cos(Double($0) * 0.11)) }
        onChange()
    }
    #endif
}
