import Foundation
import Testing
@testable import NanoOnWatchCore

private func song(_ id: String) -> MusicEntry { MusicEntry(id: id, kind: .song, title: "t\(id)", isLibrary: true) }

@Suite("Music: playlist creation and editing")
struct Nano7PlaylistEditingTests {
    @Test("New Playlist N uses the firmware format and the first free number in either language")
    func naming() {
        let zh = "新播放列表 %lu"
        #expect(Nano7PlaylistNaming.name(1) == "New Playlist 1")
        #expect(Nano7PlaylistNaming.name(3, format: zh) == "新播放列表 3")
        #expect(Nano7PlaylistNaming.nextNumber(existing: []) == 1)
        #expect(Nano7PlaylistNaming.nextNumber(existing: ["New Playlist 1", "Road"]) == 2)
        #expect(Nano7PlaylistNaming.nextNumber(existing: ["New Playlist 1", "新播放列表 2", "New Playlist 4"],
                                               formats: [Nano7PlaylistNaming.englishFormat, zh]) == 3)
        #expect(Nano7PlaylistNaming.nextNumber(existing: ["New Playlist 10"]) == 1)
    }

    @Test("A draft keeps tap order, adds only songs and never the same song twice")
    func draft() {
        var d = Nano7PlaylistDraft(target: .newPlaylist)
        d.add([song("2"), song("1")])
        d.add([song("1"), MusicEntry(id: "al", kind: .album, title: "A", isLibrary: true), song("3")])
        #expect(d.items.map(\.id) == ["2", "1", "3"])
        #expect(d.contains("3") && !d.contains("al"))
        #expect(Nano7PlaylistDraft(target: .existing(id: "p")).target == .existing(id: "p"))
    }

    @Test("Edit state: a circle arms its row, again disarms, Delete only works on the armed row")
    func editState() {
        var s = Nano7PlaylistEditState()
        s.toggleArm("a")
        #expect(s.armed == nil) // not editing yet
        s.begin()
        s.toggleArm("a")
        #expect(s.armed == "a")
        s.toggleArm("b")
        #expect(s.armed == "b")
        let wrong = s.confirmDelete("a")
        #expect(!wrong)
        let right = s.confirmDelete("b")
        #expect(right && s.armed == nil)
        s.toggleArm("c"); s.toggleArm("c")
        #expect(s.armed == nil)
        s.toggleArm("d"); s.end()
        #expect(!s.isEditing && s.armed == nil)
    }

    @Test("Overlay hides deleted playlists and removed songs, applies local order, survives Codable")
    func overlay() throws {
        var o = Nano7PlaylistOverlay()
        let lists = [MusicEntry(id: "p1", kind: .playlist, title: "A", isLibrary: true),
                     MusicEntry(id: "p2", kind: .playlist, title: "B", isLibrary: true)]
        o.hide(playlist: "p2")
        #expect(o.visiblePlaylists(lists).map(\.id) == ["p1"])

        let songs = ["1", "2", "3", "2", "4"].map(song)
        o.remove(song: "2", from: "p1")
        #expect(o.apply(to: songs, playlist: "p1").map(\.id) == ["1", "3", "4"])
        #expect(o.apply(to: songs, playlist: "p3").map(\.id) == ["1", "2", "3", "2", "4"])

        o.setOrder(["4", "1"], for: "p1")
        #expect(o.apply(to: songs, playlist: "p1").map(\.id) == ["4", "1", "3"])
        o.remove(song: "4", from: "p1")
        #expect(o.order["p1"] == ["1"])

        let back = try JSONDecoder().decode(Nano7PlaylistOverlay.self, from: JSONEncoder().encode(o))
        #expect(back == o)
        o.clearLocalEdits(for: "p1")
        #expect(o.apply(to: songs, playlist: "p1").count == 5)
    }

    @Test("Grip drag: whole rows, clamped; move keeps every item")
    func reorder() {
        #expect(Nano7PlaylistOverlay.dragTarget(from: 1, translation: 60, rowHeight: 58, count: 4) == 2)
        #expect(Nano7PlaylistOverlay.dragTarget(from: 1, translation: 20, rowHeight: 58, count: 4) == 1)
        #expect(Nano7PlaylistOverlay.dragTarget(from: 1, translation: -500, rowHeight: 58, count: 4) == 0)
        #expect(Nano7PlaylistOverlay.dragTarget(from: 1, translation: 500, rowHeight: 58, count: 4) == 3)
        #expect(Nano7PlaylistOverlay.move(["a", "b", "c", "d"], from: 0, to: 2) == ["b", "c", "a", "d"])
        #expect(Nano7PlaylistOverlay.move(["a", "b", "c"], from: 2, to: 0) == ["c", "a", "b"])
        #expect(Nano7PlaylistOverlay.move(["a"], from: 5, to: 0) == ["a"])
    }
}
