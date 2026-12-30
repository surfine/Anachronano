import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("NanoOnWatchCore State & Math Tests")
struct NanoOnWatchCoreTests {
    @Test("ClockAngles computes smooth sweeping hands")
    func clockAnglesSmoothSweep() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = cal.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 3, minute: 30, second: 15, nanosecond: 500_000_000))!
        let angles = ClockAngles(date: date, calendar: cal)
        #expect(abs(angles.secondDegrees - 93.0) < 0.01)
        #expect(abs(angles.minuteDegrees - 181.55) < 0.01)
        #expect(abs(angles.hourDegrees - 105.129) < 0.01)
        #expect(angles.dayOfMonth == 6)
    }

    @Test("SpringBoard 2x2 and 1x1 pagination and icon reordering")
    func springBoardPaginationAndMove() {
        var sb = HomeSpringBoardModel()
        #expect(!sb.useSmallIcons, "one large icon until Settings asks for four (guide, p.10)")
        sb.useSmallIcons = true
        #expect(sb.pageCount == 3)
        #expect(sb.icons(onPage: 0) == [.nowPlaying, .music, .radio, .fitness])
        #expect(sb.icons(onPage: 2) == [.itunesU, .voiceMemos, .settings])

        sb.moveIcon(.nowPlaying, by: 2)
        #expect(sb.icons[0] == .music)
        #expect(sb.icons[2] == .nowPlaying)

        sb.useSmallIcons = false
        #expect(sb.pageCount == 11)
        #expect(sb.icons(onPage: 0) == [.music])
    }

    @Test("Stopwatch lap and reset behavior")
    func stopwatchLapsAndReset() {
        var sw = StopwatchState()
        sw.toggleStartStop()
        sw.tick(dt: 1.25)
        sw.lap()
        sw.tick(dt: 2.0)
        sw.lap()
        #expect(sw.laps.count == 2)
        #expect(abs(sw.laps[0] - 2.0) < 0.001)
        #expect(abs(sw.laps[1] - 1.25) < 0.001)
        sw.reset()
        #expect(!sw.isRunning)
        #expect(sw.elapsed == 0)
        #expect(sw.laps.isEmpty)
    }

    @Test("Timer countdown triggers ringing at zero")
    func timerCountdownAndRing() {
        var timer = TimerState()
        timer.setDuration(seconds: 60)
        timer.start()
        timer.tick(dt: 59.5)
        #expect(timer.isRunning)
        #expect(!timer.isRinging)
        timer.tick(dt: 1.0)
        #expect(!timer.isRunning)
        #expect(timer.isRinging)
        #expect(timer.remaining == 0)
    }

    @Test("Playback queue advances according to repeat mode when the engine reports the end of a track")
    func playbackRepeatModes() {
        var pb = PlaybackState(seed: 1)
        pb.play(LibraryFixtures.playableSongs, startAt: 0)
        pb.repeatMode = .one
        pb.trackDidFinish()
        #expect(pb.currentIndex == 0)
        #expect(pb.isPlaying)

        pb.repeatMode = .off
        pb.trackDidFinish()
        #expect(pb.currentIndex == 1)
    }

    @MainActor
    @Test("NanoOSStore navigation stack and persistence")
    func storeNavigationAndPersistence() {
        let suiteName = "NanoOnWatchTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let store = NanoOSStore(defaults: defaults)
        store.openApp(.settings)
        store.push(.settingsClockFace)
        #expect(store.currentRoute == .settingsClockFace)
        _ = store.pop()
        #expect(store.currentRoute == .settings)
        store.popToHome()
        #expect(store.currentRoute == nil)

        store.settings.clockFace = .mickey
        let reloaded = NanoOSStore(defaults: defaults)
        #expect(reloaded.settings.clockFace == .mickey)
    }

    @Test("Timer sleep iPod action pauses playback")
    func timerSleepIPod() {
        var timer = TimerState()
        timer.action = .sleepDevice
        timer.setDuration(seconds: 60)
        timer.start()
        timer.tick(dt: 61)
        #expect(!timer.isRinging)
        #expect(timer.didTriggerSleep)
    }

    @Test("Spoken word skip back 30s, and voice memo tags")
    func spokenWordAndVoiceMemos() {
        var pb = PlaybackState(seed: 1)
        let tracks = LibraryFixtures.library.tracks
        let spokenIdx = tracks.firstIndex { $0.isSpokenWord && $0.isPlayable }!
        pb.play(tracks, startAt: spokenIdx)
        #expect(pb.currentTrack?.isSpokenWord == true)
        // The engine plays at double speed and reports 40 s after 20 s of wall time.
        pb.speed = .double
        pb.sync(elapsed: 40)
        #expect(abs(pb.elapsed - 40) < 0.01)
        pb.skipBackward(seconds: 30)
        #expect(abs(pb.elapsed - 10) < 0.01)
        #expect(pb.pendingSeek == 10)

        var vm = VoiceMemoState()
        vm.toggleRecord()
        vm.elapsed = 3.5
        vm.stopAndSave()
        #expect(vm.memos.count == 1)
        vm.setTag(id: vm.memos[0].id, tag: .idea)
        #expect(vm.memos[0].tag == .idea)
    }

    @Test("Photo slideshow settings map to the firmware's durations")
    func photoSlideshowDurations() {
        #expect(PhotoSlideshowDuration.manual.seconds == nil)
        #expect(PhotoSlideshowDuration.seconds2.seconds == 2)
        #expect(PhotoSlideshowDuration.seconds20.seconds == 20)
        #expect(PhotoTransition.allCases.count == 10)
        #expect(PhotoTransition.fadeToBlack.titleZhTW == "黑畫面淡出淡入")
        #expect(PhotoTVOut.allCases == [.off, .on, .ask])
        #expect(PhotoTVSignal.allCases == [.ntsc, .pal])
    }
}
