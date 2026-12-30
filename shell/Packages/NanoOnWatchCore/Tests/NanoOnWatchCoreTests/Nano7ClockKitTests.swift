import Foundation
import Testing
@testable import NanoOnWatchCore

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

private func roundTrip<T: Codable>(_ v: T) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(v))
}

@Suite("nano 7 stopwatch")
struct Nano7StopwatchTests {
    @Test("Start, stop and start again add up; laps are split times, newest first")
    func startStopLaps() {
        var w = Nano7Stopwatch()
        #expect(!w.canReset)
        w.start(at: at(0))
        w.lap(at: at(2.5))
        w.stop(at: at(2.95))
        #expect(abs(w.elapsed(at: at(100)) - 2.95) < 1e-6)
        #expect(abs(w.currentLap(at: at(100)) - 0.45) < 1e-6)
        w.start(at: at(10))
        w.lap(at: at(11))
        #expect(abs(w.elapsed(at: at(12)) - 4.95) < 1e-6)
        #expect(w.laps.map(\.number) == [2, 1])
        #expect(abs(w.laps[0].time - 1.45) < 1e-6)
        #expect(w.laps[1].time == 2.5)
        w.start(at: at(20)) // already running: no restart
        #expect(abs(w.elapsed(at: at(12)) - 4.95) < 1e-6)
    }

    @Test("Keeps running across a relaunch: the saved start time carries on")
    func relaunch() throws {
        var w = Nano7Stopwatch()
        w.start(at: at(0))
        w.lap(at: at(30))
        let restored = try roundTrip(w)
        #expect(restored.isRunning)
        #expect(restored.elapsed(at: at(3600)) == 3600)
        #expect(restored.currentLap(at: at(3600)) == 3570)
    }

    @Test("A clock set back never makes time negative; Reset only when stopped")
    func clockBackAndReset() {
        var w = Nano7Stopwatch()
        w.start(at: at(0))
        w.stop(at: at(5))
        w.start(at: at(100))
        #expect(w.elapsed(at: at(50)) == 5)
        w.reset()
        #expect(w.isRunning)
        w.stop(at: at(101))
        #expect(w.canReset)
        w.reset()
        #expect(w == Nano7Stopwatch())
    }

    @Test("Truncated hundredths, hours from one hour on")
    func format() {
        #expect(Nano7Stopwatch.format(0) == "00:00.00")
        #expect(Nano7Stopwatch.format(2.959) == "00:02.95")
        #expect(Nano7Stopwatch.format(59.999) == "00:59.99")
        #expect(Nano7Stopwatch.format(3723.4) == "1:02:03.40")
        #expect(Nano7Stopwatch.format(-3) == "00:00.00")
    }
}

@Suite("nano 7 timer")
struct Nano7TimerTests {
    @Test("Start, pause in the background, resume: the remaining time is kept")
    func pauseResume() throws {
        var t = Nano7CountdownTimer()
        t.set(hours: 0, minutes: 10)
        let started = t.start(at: at(0))
        #expect(started)
        #expect(t.remaining(at: at(120)) == 480)
        t.pause(at: at(120))
        var r = try roundTrip(t)
        #expect(r.remaining(at: at(5000)) == 480)
        #expect(!r.isDue(at: at(5000)))
        r.resume(at: at(5000))
        #expect(r.remaining(at: at(5000)) == 480)
        #expect(!r.isDue(at: at(5479)))
        #expect(r.isDue(at: at(5480)))
        #expect(r.remaining(at: at(9999)) == 0)
    }

    @Test("Wheels are clamped and locked while running; one minute is the least")
    func wheels() {
        var t = Nano7CountdownTimer()
        t.set(hours: 30, minutes: 75)
        #expect(t.duration == Nano7CountdownTimer.maxDuration)
        t.set(hours: 0, minutes: 0)
        #expect(!t.canStart)
        let refused = t.start(at: at(0))
        #expect(!refused)
        t.set(hours: 1, minutes: 5)
        #expect(t.hours == 1 && t.minutes == 5)
        t.start(at: at(0))
        t.set(hours: 0, minutes: 1)
        #expect(t.duration == 3900)
        t.reset()
        #expect(t.phase == .idle && t.duration == 3900)
    }

    @Test("Running display rounds up, so it reaches 0:00 only at the end")
    func format() {
        #expect(Nano7CountdownTimer.format(0.2) == "0:01")
        #expect(Nano7CountdownTimer.format(3600) == "1:00:00")
        #expect(Nano7CountdownTimer.format(0) == "0:00")
    }

    @Test("Firmware sounds: string keys in order, Marimba lower-case on disk")
    func sounds() {
        #expect(Nano7AlertSound.allCases.count == 25)
        #expect(Nano7AlertSound.marimba.stringKey == 0x0dad_0b19)
        #expect(Nano7AlertSound.xylophone.stringKey == 0x0dad_0b31)
        #expect(Nano7AlertSound.marimba.fileName == "marimba.m4a")
        #expect(Nano7AlertSound.oldCarHorn.fileName == "Old Car Horn.m4a")
        #expect(Nano7AlertSound.listed.first == .alarm)
    }
}

@Suite("nano 7 timer delivery")
struct Nano7TimerDeliveryTests {
    typealias D = Nano7TimerDelivery

    @Test("A sound goes to AlarmKit when allowed, else to a notification, else nowhere")
    func soundPlan() {
        #expect(D.plan(end: .sound(.harp), alarmKit: .authorized, notificationsAllowed: true, appOwnsPlayback: false)
            == D.Plan(alarmKit: true))
        #expect(D.plan(end: .sound(.harp), alarmKit: .denied, notificationsAllowed: true, appOwnsPlayback: false)
            == D.Plan(notification: .alert(.harp)))
        #expect(D.plan(end: .sound(.harp), alarmKit: .unavailable, notificationsAllowed: false, appOwnsPlayback: true)
            == D.Plan())
    }

    @Test("Sleep: a countdown Live Activity, never AlarmKit; the device account also needs the Stop Music offer")
    func sleepPlan() {
        #expect(D.plan(end: .sleep, alarmKit: .authorized, notificationsAllowed: true, appOwnsPlayback: true)
            == D.Plan(countdownActivity: true))
        #expect(D.plan(end: .sleep, alarmKit: .authorized, notificationsAllowed: true, appOwnsPlayback: false)
            == D.Plan(countdownActivity: true, notification: .stopMusicOffer))
        #expect(D.plan(end: .sleep, alarmKit: .denied, notificationsAllowed: false, appOwnsPlayback: false)
            == D.Plan(countdownActivity: true))
    }

    @Test("Timer Done only when in front at the end; the in-app sound only without AlarmKit")
    func onDue() {
        let front = D.onDue(end: .sound(.harp), appActive: true, lateBy: 0.3, deliveredByAlarmKit: false, isPlaying: true)
        #expect(front.showTimerDone && front.playSoundInApp && !front.pauseMusic)
        let ak = D.onDue(end: .sound(.harp), appActive: true, lateBy: 0.3, deliveredByAlarmKit: true, isPlaying: false)
        #expect(ak.showTimerDone && !ak.playSoundInApp)
        #expect(D.onDue(end: .sound(.harp), appActive: true, lateBy: 600, deliveredByAlarmKit: false, isPlaying: false) == D.OnDue())
        #expect(D.onDue(end: .sound(.harp), appActive: false, lateBy: 0, deliveredByAlarmKit: false, isPlaying: false) == D.OnDue())
        #expect(D.onDue(end: .sleep, appActive: true, lateBy: 900, deliveredByAlarmKit: false, isPlaying: true).pauseMusic)
        #expect(!D.onDue(end: .sleep, appActive: true, lateBy: 0, deliveredByAlarmKit: false, isPlaying: false).pauseMusic)
    }
}

@Suite("nano 7 clock faces")
struct Nano7ClockFaceTests {
    @Test("Every body colour has a variant; shared colours share; dark models get black")
    func tones() {
        let ids = Nano7BodyColor.all.map(\.id)
        #expect(Set(ids.map(Nano7FaceTone.colorSlot)).count == 12)
        #expect(Nano7FaceTone.colorSlot("2012-silver") == Nano7FaceTone.colorSlot("2015-silver"))
        #expect(Nano7FaceTone.colorSlot("2012-red") == Nano7FaceTone.colorSlot("2015-red"))
        #expect(Nano7FaceTone.accentSlot("2012-slate") == nil && Nano7FaceTone.accentSlot("2015-spaceGray") == nil)
        #expect(Set(ids.compactMap(Nano7FaceTone.accentSlot)).count == 10)
        #expect(Set(ids.map(Nano7FaceTone.ledColor)) == Set(0...10))
        #expect(Nano7FaceTone.largeBackground("2015-spaceGray") == .init(0, 0, 0))
        #expect(Nano7FaceTone.largeBackground("2015-blue") == .init(74, 134, 215))
    }

    @Test("Thumbnails stay inside their face's firmware run")
    func thumbnails() {
        let runs: [Nano7ClockFaceKind: ClosedRange<Int>] = [
            .analog: 1047...1057, .analogColor: 1072...1083, .digital: 1085...1096,
            .digitalLarge: 1123...1133, .led: 1147...1157, .world: 1158...1158,
        ]
        for c in Nano7BodyColor.all {
            for f in Nano7ClockFaceKind.allCases {
                #expect(runs[f]!.contains(Nano7FaceTone.thumbnail(f, bodyID: c.id)), "\(f) \(c.id)")
            }
        }
    }

    @Test("LED glyph runs do not run into each other")
    func ledGlyphs() {
        #expect(Nano7LEDGlyph.time(9, color: 10) < Nano7LEDGlyph.steps(0, color: 0))
        #expect(Nano7LEDGlyph.steps(9, color: 10) < Nano7LEDGlyph.date(0, color: 0))
        #expect(Nano7LEDGlyph.date(9, color: 10) < Nano7LEDGlyph.colon(color: 0) - 12)
        #expect(Nano7LEDGlyph.day(1, color: 0) == 864)
        #expect(Nano7LEDGlyph.day(7, color: 10) == 946)
    }

    @Test("Hands at 10:09:30")
    func hands() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let d = cal.date(from: DateComponents(year: 2026, month: 4, day: 24, hour: 22, minute: 9, second: 30))!
        let a = Nano7ClockHands.angles(d, calendar: cal)
        #expect(a.hour == 304.75)
        #expect(a.minute == 57)
        #expect(a.second == 180)
    }

    @Test("12/24-hour text")
    func timeText() {
        #expect(Nano7TimeText.hour(0, use24Hour: false) == 12)
        #expect(Nano7TimeText.hour(13, use24Hour: false) == 1)
        #expect(Nano7TimeText.hhmm(hour24: 21, minute: 41, use24Hour: false, padHour: false) == "9:41")
        #expect(Nano7TimeText.hhmm(hour24: 9, minute: 5, use24Hour: true, padHour: false) == "09:05")
        #expect(Nano7TimeText.hhmm(hour24: 0, minute: 5, use24Hour: false, padHour: true) == "12:05")
        #expect(!Nano7TimeText.localeUses24Hour(Locale(identifier: "en_US")))
        #expect(Nano7TimeText.localeUses24Hour(Locale(identifier: "en_GB")))
        var s = Nano7ClockSettings()
        #expect(s.uses24Hour(localeDefault: true))
        s.use24Hour = false
        #expect(!s.uses24Hour(localeDefault: true))
    }
}
