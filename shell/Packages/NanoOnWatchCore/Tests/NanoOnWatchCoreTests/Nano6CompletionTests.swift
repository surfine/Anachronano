import Foundation
import Testing
@testable import NanoOnWatchCore

@MainActor
@Suite("nano 6: playlists, Genius, Live Pause, history, Home")
struct Nano6CompletionTests {
    private func song(_ n: Int, artist: String = "Artist", genre: String = "Jazz", compilation: Bool = false) -> MusicTrack {
        MusicTrack(id: "s\(n)", title: "Song \(n)", artist: artist, album: "Album \(n / 4) \(artist)", genre: genre,
                   duration: 180, fileName: "s\(n).m4a", isCompilation: compilation)
    }

    private func store(_ tracks: [MusicTrack], playlists: [LibraryPlaylist] = []) -> NanoOSStore {
        let store = NanoOSStore(defaults: UserDefaults(suiteName: "Nano6Completion-\(UUID())")!)
        store.localLibrary = MusicLibrary(tracks: tracks, playlists: playlists)
        return store
    }

    @Test("Add, choose, Done: a new playlist, and back where it began")
    func draft() {
        let store = store((0..<3).map { song($0) })
        store.push(.musicMenu)
        store.push(.musicList(.playlists))
        let before = store.navigationStack
        store.beginAddingToPlaylist()
        store.addToDraft(["s0"])
        store.addToDraft(["s2", "s1"])
        store.finishAddingToPlaylist()
        #expect(store.navigationStack == before)
        #expect(store.playlistDraft == nil)
        let list = store.localLibrary.playlists.first
        #expect(list?.trackIDs == ["s0", "s2", "s1"])
        #expect(list.map { WatchPlaylists.isMadeHere($0.id) } == true)
    }

    @Test("Nothing chosen makes no playlist; leaving Add keeps what was picked")
    func emptyDraft() {
        let store = store([song(0)])
        store.push(.musicMenu)
        store.beginAddingToPlaylist()
        store.finishAddingToPlaylist()
        #expect(store.localLibrary.playlists.isEmpty)
        store.beginAddingToPlaylist()
        store.addToDraft(["s0"])
        store.popToHome()
        #expect(store.playlistDraft == nil)
        #expect(store.navigationStack.isEmpty)
        #expect(store.localLibrary.playlists.map(\.trackIDs) == [["s0"]])
    }

    @Test("Playlists from the iPhone are not changed on the watch")
    func syncedStay() {
        let synced = LibraryPlaylist(id: "phone", name: "Mix", trackIDs: ["s0"])
        let store = store([song(0), song(1)], playlists: [synced])
        store.addToPlaylist("phone", trackIDs: ["s1"])
        store.setPlaylist("phone", trackIDs: [])
        store.deletePlaylist("phone")
        #expect(store.localLibrary.playlists == [synced])
    }

    @Test("New names take the first free number in either language")
    func names() {
        #expect(WatchPlaylists.newName(existing: [], language: .zhTW) == "新播放列表 1")
        #expect(WatchPlaylists.newName(existing: ["新播放列表 1", "新播放列表 3"], language: .zhTW) == "新播放列表 2")
    }

    @Test("The inventory leaves out playlists made on the watch, so a sync cannot remove them")
    func inventory() {
        let library = MusicLibrary(tracks: [song(0)], playlists: [
            LibraryPlaylist(id: "phone", name: "Mix", trackIDs: ["s0"]),
            LibraryPlaylist(id: WatchPlaylists.prefix + "a", name: "新播放列表 1", trackIDs: ["s0"]),
        ])
        let inventory = WatchInventory.describing(library: library, photos: PhotoLibrary(), memosAwaiting: 0,
                                                  capacity: WatchCapacity(totalBytes: 0, freeBytes: 0))
        #expect(Array(inventory.playlists.keys) == ["phone"])
    }

    @Test("A song that is not on a compilation keeps the digest it had")
    func digest() {
        #expect(SyncDigest.track(song(1)) != SyncDigest.track(song(1, compilation: true)))
        var plain = TrackMetadata(id: "s1", title: "Song 1", duration: 180)
        let before = SyncDigest.track(plain)
        plain.isCompilation = false
        #expect(SyncDigest.track(plain) == before)
        plain.isCompilation = true
        #expect(SyncDigest.track(plain) != before)
    }

    @Test("Compilations are their own list, and their guests are not among the artists")
    func compilations() {
        let catalog = MusicCatalog(library: MusicLibrary(tracks: [song(0), song(4, artist: "Guest", compilation: true)]), language: .zhTW)
        #expect(catalog.compilations.count == 1)
        #expect(catalog.artistsWithoutCompilations.map(\.title) == ["Artist"])
    }

    @Test("Genius lists songs that are on the watch, the chosen one first")
    func genius() {
        let catalog = MusicCatalog(library: MusicLibrary(tracks: (0..<40).map { song($0, artist: "Artist \($0 % 8)") }), language: .zhTW)
        guard case let .songs(list) = catalog.genius(seedID: "s3") else { Issue.record("no playlist"); return }
        #expect(list.first?.id == "s3")
        #expect(Set(list.map(\.id)).count == list.count)
        #expect(catalog.genius(seedID: "none") == .unavailableForSong)
    }

    @Test("Live Pause moves to where the bar is let go, within its 15 minutes")
    func livePause() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        var pause = LivePauseState()
        pause.move(toBehind: 90, at: now)
        #expect(pause.behindLive(at: now.addingTimeInterval(60)) == 90)
        pause.pause(at: now)
        pause.move(toBehind: 30, at: now.addingTimeInterval(20))
        #expect(pause.behindLive(at: now.addingTimeInterval(25)) == 35)
        pause.move(toBehind: 10_000, at: now)
        #expect(pause.behindLive(at: now) == LivePauseState.window)
    }

    @Test("The history goes by month, newest first")
    func months() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Taipei")!
        let day: (Int, Int, Int) -> Date = { calendar.date(from: DateComponents(year: $0, month: $1, day: $2))! }
        let workouts = [day(2026, 12, 3), day(2026, 10, 31), day(2026, 12, 1)].enumerated().map {
            WorkoutRecord(id: "\($0.offset)", date: $0.element, mode: .walk, steps: 1, duration: 60, distanceKm: 0.1, calories: 1)
        }
        let months = WorkoutRecords(workouts).months(calendar: calendar)
        #expect(months.map(\.month) == [day(2026, 12, 1), day(2026, 10, 1)])
        #expect(months.map(\.workouts.count) == [2, 1])
    }

    @Test("An icon dropped on a place takes it")
    func homeIcons() {
        let store = store([])
        let icons = store.springBoard.icons
        store.placeHomeIcon(icons[0], at: 5)
        #expect(store.springBoard.icons[5] == icons[0])
        #expect(Set(store.springBoard.icons) == Set(icons))
        store.placeHomeIcon(icons[0], at: 0)
        #expect(store.springBoard.icons == icons)
    }

    @Test("A goal of one's own survives saving the settings")
    func customWorkouts() throws {
        var settings = NanoSettings()
        settings.customWorkouts = [.distance(kilometres: 7.5)]
        let copy = try JSONDecoder().decode(NanoSettings.self, from: JSONEncoder().encode(settings))
        #expect(copy.customWorkouts == settings.customWorkouts)
    }
}
