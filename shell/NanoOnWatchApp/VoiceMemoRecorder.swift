import AVFoundation
import NanoOnWatchCore
import os
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

/// Records voice memos with AVAudioRecorder (AAC in Recordings/,
/// user guide p.46) and plays them back. Like `MusicEngine`, it follows the store:
/// the Voice Memos screen changes `store.voiceMemo`, `reconcile()` makes the
/// recorder match and reports time and input level for the VU needle.
@MainActor
final class VoiceMemoRecorder: NSObject, AVAudioPlayerDelegate {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "voicememo")

    private let store: PlayerOSStore
    private let library: LibraryStore
    private var recorder: AVAudioRecorder?
    private var recordingID: String?
    private var starting = false
    private var player: AVAudioPlayer?
    private var playingID: String?
    /// The level the needle shows, with VU ballistics applied.
    private var shownPower = VUMeter.floorDB
    private var lastLoggedSecond = -1
    /// The wrist is down: nobody sees the level, so it is not measured.
    var isUnseen = false
    /// When the file last grew.
    private var grewAt = ContinuousClock.now
    private var retried = false

    init(store: PlayerOSStore, library: LibraryStore) {
        self.store = store
        self.library = library
    }

    func reconcile() {
        reconcileRecording()
        reconcilePlayback()
    }

    private func reconcileRecording() {
        let vm = store.voiceMemo
        if vm.isRecording {
            if recorder == nil || recordingID != vm.recordingID {
                guard !starting, let id = vm.recordingID, let name = vm.recordingFileName else { return }
                starting = true
                Task { await self.start(id: id, fileName: name) }
                return
            }
            guard let recorder else { return }
            if vm.isPaused, recorder.isRecording {
                recorder.pause()
                Self.log.info("paused at \(recorder.currentTime, format: .fixed(precision: 1))")
            } else if !vm.isPaused, !recorder.isRecording {
                recorder.record()
                Self.log.info("resumed")
            }
            if !vm.isPaused { watch(recorder, elapsed: vm.elapsed) }
            if recorder.isRecording, isUnseen {
                store.voiceMemo.elapsed = recorder.currentTime
            } else if recorder.isRecording {
                recorder.updateMeters()
                let raw = Double(recorder.averagePower(forChannel: 0))
                shownPower = VUMeter.smoothed(current: shownPower, target: raw.isFinite ? raw : VUMeter.floorDB, dt: 0.1)
                store.voiceMemo.elapsed = recorder.currentTime
                store.voiceMemo.inputPower = shownPower
                let second = Int(recorder.currentTime)
                if second != lastLoggedSecond {
                    lastLoggedSecond = second
                    Self.log.info("recording \(recorder.currentTime, format: .fixed(precision: 1)) s, input \(raw, format: .fixed(precision: 1)) dBFS")
                }
            } else {
                shownPower = VUMeter.floorDB
                store.voiceMemo.inputPower = VUMeter.floorDB
            }
        } else if let recorder {
            // Stop was pressed; the store already saved the memo with the time
            // reported on the last tick. Close the file.
            let seconds = recorder.currentTime
            recorder.stop()
            self.recorder = nil
            recordingID = nil
            Self.log.info("stopped, file closed after \(seconds, format: .fixed(precision: 1)) s")
        }
    }

    /// A recording that stands still is found now, not after the meeting: started once
    /// more, and if that does not help, paused with a tap on the wrist that says so.
    private func watch(_ recorder: AVAudioRecorder, elapsed: TimeInterval) {
        let now = ContinuousClock.now
        if recorder.currentTime > elapsed {
            if elapsed == 0 { PlayerFeedback.play(.start) }
            grewAt = now
            retried = false
        } else if now - grewAt > .seconds(5) {
            Self.log.error("the recording stands still")
            recorder.pause()
            store.voiceMemo.isPaused = true
            store.voiceMemo.failed = true
            PlayerFeedback.play(.failure)
        } else if now - grewAt > .seconds(2), !retried {
            retried = true
            recorder.record()
        }
    }

    private func start(id: String, fileName: String) async {
        defer { starting = false }
        let allowed = await AVAudioApplication.requestRecordPermission()
        guard allowed else {
            Self.log.error("microphone permission denied")
            fail()
            return
        }
        guard await AudioSessionCoordinator.shared.activate(for: .recording) else {
            fail()
            return
        }
        // The user may have pressed stop while permission was being asked.
        guard store.voiceMemo.isRecording, store.voiceMemo.recordingID == id else { return }
        let url = library.recordingURL(fileName: fileName)
        // Speech has nothing above 12 kHz: a quarter of the bytes to write, and to send
        // to the iPhone over Bluetooth.
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVAudioFileTypeKey: 0x6164_7473, // 'adts', kAudioFileAAC_ADTSType: no AudioToolbox here
            AVSampleRateKey: 24_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 40_000,
        ]
        do {
            let r = try AVAudioRecorder(url: url, settings: settings)
            r.isMeteringEnabled = true
            guard r.record() else {
                Self.log.error("recorder refused to start")
                fail()
                return
            }
            recorder = r
            recordingID = id
            grewAt = .now
            retried = false
            if store.voiceMemo.isPaused { r.pause() }
            Self.log.info("recording to \(fileName, privacy: .public)")
        } catch {
            Self.log.error("recorder: \(error.localizedDescription, privacy: .public)")
            fail()
        }
    }

    private func fail() {
        store.voiceMemo.abandonRecording()
        store.voiceMemo.failed = true
        PlayerFeedback.play(.failure)
    }

    private func reconcilePlayback() {
        let wanted = store.voiceMemo.playingMemoID
        guard wanted != playingID else { return }
        player?.stop()
        player = nil
        playingID = wanted
        guard let wanted, let memo = store.voiceMemo.memos.first(where: { $0.id == wanted }),
              let name = memo.fileName else { return }
        let url = library.recordingURL(fileName: name)
        Task {
            guard await AudioSessionCoordinator.shared.activate(for: .music) else {
                self.store.voiceMemo.playingMemoID = nil
                return
            }
            guard self.playingID == wanted else { return }
            do {
                let p = try AVAudioPlayer(contentsOf: url)
                p.delegate = self
                p.play()
                self.player = p
                Self.log.info("playing memo \(name, privacy: .public) \(p.duration, format: .fixed(precision: 1)) s")
            } catch {
                Self.log.error("memo playback: \(error.localizedDescription, privacy: .public)")
                self.store.voiceMemo.playingMemoID = nil
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == id else { return }
            self.player = nil
            self.playingID = nil
            self.store.voiceMemo.playingMemoID = nil
        }
    }
}
