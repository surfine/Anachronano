import AlarmKit
import AVFoundation
import CoreMotion
import MusicKit
import NanoOnWatchCore
import Observation
import SwiftUI
import UserNotifications

/// The nano's Clock app over the one stopwatch and the one timer every face uses
/// (`ClioClockModel`, which also owns their Live Activities and the alarm). What is
/// the nano's own stays here: the wheels, the alert sounds, "Sleep iPod" and the
/// clock settings, saved in UserDefaults. A sleep timer pauses the music itself while
/// the app runs; a suspended app cannot stop the system's player, so the end also
/// posts a notification that offers "Stop Music" (Core `PlayerTimerDelivery`).
@MainActor
@Observable
final class Nano7ClockModel {
    static let shared = Nano7ClockModel()

    @ObservationIgnored private let clock = ClioClockModel.shared
    /// The wheels and "When Timer Ends".
    private var wheels: PlayerCountdownTimer { didSet { save(wheels, Self.timerKey) } }

    var stopwatch: PlayerStopwatch {
        PlayerStopwatch(runningSince: clock.stopwatchStartedAt, banked: clock.stopwatchAccumulated, splits: clock.laps)
    }
    var timer: PlayerCountdownTimer {
        get {
            var t = wheels.following(endsAt: clock.timerPhase == .running ? clock.timerEnd : nil,
                                     pausedRemaining: clock.timerPhase == .paused ? clock.timerRemaining : nil)
            if clock.timerPhase != .idle, clock.timerEnding.stopsMusic { t.end = .sleep }
            return t
        }
        set {
            wheels.duration = newValue.duration
            wheels.end = newValue.end
        }
    }
    var settings: PlayerClockSettings {
        didSet {
            save(settings, PlayerClockSettings.defaultsKey)
            applySettings()
        }
    }
    /// The nano's "Timer Done" alert is up.
    var timerDone: Bool { clock.timerPhase == .finished }
    /// Bumped when the language changes, so the nano screen is rebuilt.
    private(set) var languageEpoch = 0
    /// Steps today for the LED face (nil until Motion access is given).
    private(set) var stepsToday: Int?

    @ObservationIgnored weak var playback: PlayerPlayback?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private let pedometer = CMPedometer()
    @ObservationIgnored private var restoreAmbient = false

    private static let timerKey = "nano7.clock.timer"
    nonisolated static let notificationID = "nano7.timer"

    private init() {
        let d = UserDefaults.standard
        let kept: PlayerCountdownTimer = Self.load(Self.timerKey) ?? PlayerCountdownTimer()
        wheels = kept.following(endsAt: nil, pausedRemaining: nil)
        settings = Self.load(PlayerClockSettings.defaultsKey) ?? PlayerClockSettings()
        adoptOldState(timer: kept)
        #if DEBUG
        // Screenshot state: -nano7ClockFace 0…5, -nano7StopwatchDemo YES, -nano7TimerDemo idle|running|paused
        if let f = d.object(forKey: "nano7ClockFace") as? String, let i = Int(f),
           let face = PlayerClockFaceKind(rawValue: i) { settings.face = face }
        if d.bool(forKey: "nano7StopwatchDemo") {
            var w = PlayerStopwatch()
            let now = Date()
            w.start(at: now.addingTimeInterval(-75.4))
            w.lap(at: now.addingTimeInterval(-50.1))
            w.lap(at: now.addingTimeInterval(-21.7))
            clock.reset()
            clock.adopt(w)
        }
        if let demo = d.string(forKey: "nano7TimerDemo") {
            clock.cancelTimer()
            switch demo {
            case "running": wheels.set(hours: 0, minutes: 25); startTimer()
            case "paused": wheels.set(hours: 1, minutes: 5); startTimer(); pauseTimer()
            // A one-minute timer started as by Start, to see it ring with the app
            // in the background or the screen locked.
            case "fire": wheels.set(hours: 0, minutes: 1); startTimer()
            default: wheels.set(hours: 0, minutes: 15)
            }
        }
        #endif
        applySettings()
        Nano7NotificationHandler.shared.install()
        ringWhenDone()
    }

    /// Until 2026-12 the nano screens kept a stopwatch, a timer and an alarm of
    /// their own. What was running goes on in the shared clock, once.
    private func adoptOldState(timer: PlayerCountdownTimer) {
        let d = UserDefaults.standard
        let stopwatchKey = "nano7.clock.stopwatch", alarmKey = "nano7.clock.alarm"
        if let old: PlayerStopwatch = Self.load(stopwatchKey) {
            clock.adopt(old)
            d.removeObject(forKey: stopwatchKey)
        }
        if let old = d.string(forKey: alarmKey).flatMap(UUID.init(uuidString:)) {
            try? AlarmManager.shared.cancel(id: old)
        }
        d.removeObject(forKey: alarmKey)
        guard timer.phase != .idle else { return }
        save(wheels, Self.timerKey)
        let left = timer.remaining(at: Date())
        guard left > 1, clock.timerPhase == .idle else { return }
        clock.startTimer(seconds: left, ending: ending)
        if case .paused = timer.phase { clock.pauseTimer() }
    }

    // MARK: Settings

    var use24Hour: Bool {
        settings.uses24Hour(localeDefault: PlayerTimeText.localeUses24Hour(Locale.autoupdatingCurrent))
    }

    private func applySettings() {
        Nano7Clock.use24Hour = use24Hour
        if Nano7Assets.shared.setLanguageOverride(settings.language) { languageEpoch += 1 }
    }

    /// Settings › Reset Settings: the clock and language settings back to the nano's
    /// defaults (stopwatch and timer state are content, not settings, and stay).
    func resetSettings() {
        settings = PlayerClockSettings()
        wheels.end = .sound(.marimba)
    }

    // MARK: Stopwatch

    func stopwatchStartStop() { clock.toggle() }

    func stopwatchLapReset() {
        if clock.stopwatchRunning { clock.lap() } else { clock.reset() }
    }

    // MARK: Timer

    /// The ending the wheels are set to, for the shared timer.
    private var ending: ClioClockModel.Ending {
        switch wheels.end {
        case let .sound(sound): .init(sound: Nano7AlertSoundFiles.prepare(sound))
        case .sleep: .init(stopsMusic: true)
        }
    }

    func startTimer() {
        guard wheels.canStart, timer.phase == .idle else { return }
        clock.startTimer(seconds: wheels.duration, ending: ending)
        Task { await offerStopMusic() }
    }

    func pauseTimer() {
        clock.pauseTimer()
        withdrawOffer()
    }

    func resumeTimer() {
        clock.resumeTimer()
        Task { await offerStopMusic() }
    }

    func cancelTimer() {
        clock.cancelTimer()
        withdrawOffer()
    }

    /// 睡眠專注模式（使用者要求的擴充（非韌體；無韌體依據））：minutes > 0 時用原機計時器
    /// 的「Sleep iPod」結束方式（0x0dad0c32，`PlayerTimerEnd.sleep`）並在該分鐘數後
    /// 暫停音樂；0（專注模式關閉時系統帶入的預設值）取消篩選器啟動的 Sleep iPod 計時器。
    func applySleepFocus(minutes: Int) {
        let key = "nano7.clock.focusSleep"
        let endKey = "nano7.clock.focusSleepEnd"
        let defaults = UserDefaults.standard
        if minutes <= 0 {
            if defaults.bool(forKey: key) {
                if timer.end == .sleep, timer.phase != .idle { cancelTimer() }
                if let saved = defaults.data(forKey: endKey),
                   let end = try? JSONDecoder().decode(PlayerTimerEnd.self, from: saved) {
                    wheels.end = end
                }
                defaults.removeObject(forKey: endKey)
            }
            defaults.set(false, forKey: key)
            return
        }
        let clamped = min(max(minutes, 1), 1439)
        if timer.phase != .idle { cancelTimer() }
        if !defaults.bool(forKey: key), let data = try? JSONEncoder().encode(wheels.end) {
            defaults.set(data, forKey: endKey)
        }
        wheels.end = .sleep
        wheels.set(hours: clamped / 60, minutes: clamped % 60)
        defaults.set(true, forKey: key)
        startTimer()
    }

    /// OK on "Timer Done".
    func dismissTimerDone() {
        clock.dismissFinishedTimer()
        silence()
    }

    private func silence() {
        player?.stop()
        player = nil
        restoreSession()
    }

    /// The alarm rings at the end by itself. With alarms turned off for the app, the
    /// nano's alert plays its own sound; it stops however the alert goes away.
    private func ringWhenDone() {
        Task { [weak self, clock] in
            for await done in Observations({ clock.timerPhase == .finished }) {
                guard let self else { return }
                if !done { silence(); continue }
                withdrawOffer()
                if clock.alarmsOff, case let .sound(sound) = wheels.end { playInApp(sound) }
            }
        }
    }

    func becameActive() {
        clock.checkAlarms()
        refreshSteps()
    }

    /// The alert rings like an alarm: through the silent switch, ducking other apps'
    /// music rather than stopping it. A session the players already set to `.playback`
    /// is left as it is (it ignores the switch too); `.ambient` (the body's volume
    /// keys) is put back afterwards.
    private func playInApp(_ sound: PlayerAlertSound) {
        guard let url = Nano7AlertSoundFiles.source(sound) else { return }
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback {
            restoreAmbient = true
            try? session.setCategory(.playback, options: [.mixWithOthers, .duckOthers])
            try? session.setActive(true)
        }
        player = try? AVAudioPlayer(contentsOf: url)
        player?.numberOfLoops = -1
        player?.play()
    }

    private func restoreSession() {
        guard restoreAmbient else { return }
        restoreAmbient = false
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient)
        try? session.setActive(true)
    }

    /// Plays a sound once (tapping a row of the "When Timer Ends" list), in the
    /// session as it is: with `.ambient` the silent switch mutes it, like a preview.
    func preview(_ sound: PlayerAlertSound) {
        guard let url = Nano7AlertSoundFiles.source(sound) else { return }
        player?.stop()
        player = try? AVAudioPlayer(contentsOf: url)
        player?.play()
    }

    func stopPreview() {
        if !timerDone { player?.stop(); player = nil }
    }

    // MARK: "Stop Music" (sleep timer)

    private func offerStopMusic() async {
        guard clock.timerPhase == .running, clock.timerEnding.stopsMusic, let endsAt = clock.timerEnd else { return }
        let center = UNUserNotificationCenter.current()
        guard !(playback?.appOwnsPlayback ?? true),
              (try? await center.requestAuthorization(options: [.alert, .sound])) == true,
              clock.timerEnd == endsAt else { return }
        let content = UNMutableNotificationContent()
        content.title = Nano7Assets.shared.string(0x0dad_0c34, "Timer Done")
        content.body = Nano7SettingsText(language: Nano7Assets.shared.language).sleepTimerBody
        content.categoryIdentifier = Nano7NotificationHandler.sleepCategory
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, endsAt.timeIntervalSinceNow), repeats: false)
        try? await center.add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: trigger))
    }

    private func withdrawOffer() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
    }

    // MARK: Steps (LED face)

    func refreshSteps() {
        guard settings.face == .led, CMPedometer.isStepCountingAvailable() else { return }
        let start = Calendar.current.startOfDay(for: Date())
        pedometer.queryPedometerData(from: start, to: Date()) { @Sendable [weak self] data, _ in
            let n = data?.numberOfSteps.intValue
            Task { @MainActor in self?.stepsToday = n }
        }
    }

    // MARK: Storage

    private func save<T: Encodable>(_ v: T, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(v), forKey: key)
    }

    private static func load<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
}

/// The firmware's alert sounds (m4a in `NanoAssets7/Sounds`, not in git). Alerts
/// played by the system need Linear PCM in a CAF under Library/Sounds, so the chosen
/// one is converted there on first use.
enum Nano7AlertSoundFiles {
    static func source(_ sound: PlayerAlertSound) -> URL? {
        let url = Bundle.main.url(forResource: "NanoAssets7", withExtension: nil)?
            .appending(path: "Sounds/\(sound.fileName)")
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// The file name for `UNNotificationSound(named:)` and AlarmKit's `.named`, or nil.
    static func prepare(_ sound: PlayerAlertSound) -> String? {
        guard let src = source(sound) else { return nil }
        let name = "nano7-" + sound.rawValue.replacingOccurrences(of: " ", with: "-") + ".caf"
        guard let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appending(path: "Sounds") else { return nil }
        let dst = dir.appending(path: name)
        if FileManager.default.fileExists(atPath: dst.path) { return name }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let input = try AVAudioFile(forReading: src)
            let format = input.processingFormat
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            ]
            let output = try AVAudioFile(forWriting: dst, settings: settings, commonFormat: format.commonFormat,
                                         interleaved: format.isInterleaved)
            // System alert sounds must be under 30 s.
            let frames = AVAudioFrameCount(min(Double(input.length), 29 * format.sampleRate))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
            try input.read(into: buffer, frameCount: frames)
            try output.write(from: buffer)
            return name
        } catch {
            try? FileManager.default.removeItem(at: dst)
            return nil
        }
    }
}

/// Notifications: the timer's own banners are not shown while the app is in front
/// (the nano shows "Timer Done"); the sleep timer's "Stop Music" button pauses the
/// device account's player from the background.
final class Nano7NotificationHandler: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Nano7NotificationHandler()
    nonisolated static let sleepCategory = "nano7.sleep"
    nonisolated static let stopMusic = "nano7.stopMusic"

    func install() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let t = Nano7SettingsText(language: Nano7Assets.shared.language)
        let stop = UNNotificationAction(identifier: Self.stopMusic, title: t.stopMusic, options: [])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.sleepCategory, actions: [stop],
                                                                 intentIdentifiers: [])])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        notification.request.identifier == Nano7ClockModel.notificationID ? [] : [.banner, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == Self.stopMusic else { return }
        await MainActor.run { ClioRuntime.shared.playback.handle(.pause) }
    }
}
