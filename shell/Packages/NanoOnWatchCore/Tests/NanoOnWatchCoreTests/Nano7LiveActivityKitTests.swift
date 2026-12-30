import Foundation
import Testing
@testable import NanoOnWatchCore

private let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

private func roundTrip<T: Codable>(_ v: T) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(v))
}

@Suite("nano 7 Live Activities (使用者要求的擴充)")
struct Nano7LiveActivityKitTests {
    @Test("Stopwatch: running state counts by itself from its dates; stopped state freezes")
    func stopwatchState() throws {
        var w = Nano7Stopwatch()
        w.start(at: at(0))
        w.lap(at: at(2.5))
        let running = Nano7StopwatchActivityState(w, at: at(4))
        #expect(running.isRunning && running.frozenAt == nil)
        #expect(abs(running.elapsed(at: at(10)) - 10) < 1e-6)
        #expect(abs(running.currentLap(at: at(10)) - 7.5) < 1e-6)
        #expect(running.lapCount == 1 && running.lastLap == 2.5)
        #expect(running.openEnd > at(8 * 3600))
        w.stop(at: at(5))
        let stopped = Nano7StopwatchActivityState(w, at: at(6))
        #expect(!stopped.isRunning)
        #expect(abs(stopped.elapsed(at: at(500)) - 5) < 1e-6)
        #expect(abs(stopped.currentLap(at: at(500)) - 2.5) < 1e-6)
        #expect(try roundTrip(stopped) == stopped)
    }

    @Test("Timer follows its AlarmKit alarm changed from the Lock Screen")
    func reconcile() {
        typealias D = Nano7TimerDelivery
        let running = Nano7CountdownTimer.Phase.running(endsAt: at(60))
        let paused = Nano7CountdownTimer.Phase.paused(remaining: 30)
        #expect(D.reconcile(running, alarm: .paused) == .pause)
        #expect(D.reconcile(paused, alarm: .countdown) == .resume)
        #expect(D.reconcile(running, alarm: .gone) == .reset)
        #expect(D.reconcile(paused, alarm: .gone) == .reset)
        #expect(D.reconcile(running, alarm: .countdown) == .none)
        #expect(D.reconcile(running, alarm: .alerting) == .none)
        #expect(D.reconcile(.idle, alarm: .gone) == .none)
    }
}
