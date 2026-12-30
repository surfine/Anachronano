import Foundation
import Testing
@testable import NanoOnWatchCore

// Daily-use fixes from the 2026-12-19 watch audit: route direction, crown volume on
// Now Playing, and Apple Music songs handed to the iPhone.
@MainActor
@Suite("Watch daily use")
struct WatchDailyUseTests {
    private func makeStore() -> NanoOSStore {
        NanoOSStore(defaults: UserDefaults(suiteName: "NanoWatchDaily-\(UUID().uuidString)")!)
    }

    private func track(_ id: String, _ source: TrackSource) -> MusicTrack {
        MusicTrack(id: id, title: id, artist: "A", album: "B", duration: 180,
                   fileName: source == .local ? "\(id).m4a" : nil, source: source)
    }

    @Test("Push, pop and replace set the slide direction")
    func navigationDirection() {
        let store = makeStore()
        store.navigationStack = []
        store.push(.musicMenu)
        #expect(store.navigationDirection == .push)
        store.push(.nowPlaying)
        #expect(store.navigationDirection == .push)
        _ = store.pop()
        #expect(store.navigationDirection == .pop)
        store.popToHome()
        #expect(store.navigationDirection == .pop)
        store.navigationStack = [.clock]
        #expect(store.navigationDirection == .push)
    }

    @Test("Crown volume steps by 1/16, stops at the volume limit and shows the overlay")
    func crownVolume() {
        let store = makeStore()
        store.playback.volume = 0.5
        store.adjustPlaybackVolume(quarterTurns: 2)
        #expect(abs(store.playback.volume - 0.625) < 1e-9)
        #expect(store.isShowingVolumeOverlay)
        store.setVolumeLimit(0.7)
        store.adjustPlaybackVolume(quarterTurns: 8)
        #expect(abs(store.playback.volume - 0.7) < 1e-9)
        store.adjustPlaybackVolume(quarterTurns: -40)
        #expect(store.playback.volume == 0)
        store.tick(dt: NanoTransitions.volumeOverlayHold + 0.1)
        #expect(!store.isShowingVolumeOverlay)
    }

    @Test("The Apple Music queue keeps only Apple Music songs and the tapped one")
    func appleMusicQueue() {
        let list = [track("l1", .local), track("am-1", .appleMusic), track("l2", .local), track("am-2", .appleMusic)]
        let q = WatchRemoteMapping.appleMusicQueue(list, startAt: 3)
        #expect(q?.songIDs == ["1", "2"])
        #expect(q?.startAt == 1)
        #expect(WatchRemoteMapping.appleMusicQueue(list, startAt: 0) == nil)
        #expect(WatchRemoteMapping.appleMusicQueue(list, startAt: 9) == nil)
    }

    @Test("A long Apple Music list is cut to a window around the tapped song")
    func appleMusicQueueWindow() {
        let n = WatchRemoteMapping.appleMusicQueueLimit * 3
        let list = (0..<n).map { track("am-\($0)", .appleMusic) }
        let q = WatchRemoteMapping.appleMusicQueue(list, startAt: n - 1)
        #expect(q?.songIDs.count == WatchRemoteMapping.appleMusicQueueLimit)
        #expect(q.map { $0.songIDs[$0.startAt] } == "\(n - 1)")
        let mid = WatchRemoteMapping.appleMusicQueue(list, startAt: n / 2)
        #expect(mid.map { $0.songIDs[$0.startAt] } == "\(n / 2)")
    }

    @Test("Tapping an Apple Music song plays it on the iPhone and opens the remote")
    func appleMusicTapGoesToPhone() {
        let store = makeStore()
        store.navigationStack = []
        var sent: ([String], Int)?
        store.playAppleMusicOnPhone = { ids, start in sent = (ids, start); return true }
        let list = [track("am-7", .appleMusic), track("am-8", .appleMusic)]
        #expect(store.playFromList(list, startAt: 1))
        #expect(sent?.0 == ["7", "8"])
        #expect(sent?.1 == 1)
        #expect(store.currentRoute == .iphoneRemote)
        #expect(store.informationalOverlay == nil)
    }

    @Test("Without the iPhone an Apple Music tap explains itself and stays put")
    func appleMusicTapOffline() {
        let store = makeStore()
        store.navigationStack = [.musicMenu]
        store.playAppleMusicOnPhone = { _, _ in false }
        #expect(!store.playFromList([track("am-7", .appleMusic)], startAt: 0))
        #expect(store.currentRoute == .musicMenu)
        #expect(store.informationalOverlay != nil)
    }

    @Test("The new remote command round-trips and maps to no system command")
    func playAppleMusicCodec() throws {
        let message = WatchRemoteMessage.command(.playAppleMusic(songIDs: ["a", "b"], startAt: 1))
        #expect(try WatchRemoteCodec.decode(WatchRemoteCodec.encode(message)) == message)
        #expect(WatchRemoteMapping.remoteCommand(for: .playAppleMusic(songIDs: [], startAt: 0)) == nil)
    }
}

@Suite("A stopwatch kept by date elsewhere")
struct KeptStopwatchTests {
    @Test("Lap times and lap lengths turn into each other")
    func laps() {
        let kept = StopwatchState(isRunning: true, elapsed: 12, lapTimes: [10, 7, 3])
        #expect(kept.laps == [3, 4, 3])
        #expect(kept.lapTimes == [10, 7, 3])
        var next = kept
        next.lap()
        #expect(next.laps.first == 2, "the next lap starts where the last one ended")
        #expect(StopwatchState(isRunning: false, elapsed: 0, lapTimes: []) == StopwatchState())
    }

    @MainActor
    @Test("The store leaves the clocks alone when the app keeps them")
    func clocksDoNotRun() {
        let store = NanoOSStore(defaults: UserDefaults(suiteName: "KeptClock-\(UUID().uuidString)")!)
        store.stopwatch.toggleStartStop()
        store.timer.start()
        store.tick(dt: 1, clocksRun: false)
        #expect(store.stopwatch.elapsed == 0)
        #expect(store.timer.remaining == 300)
    }
}
