import CoreGraphics
import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("nano 7 Home screen")
struct Nano7HomeLayoutTests {
    @Test("Height 432 equals the 1.1.2 emulator capture")
    func original() {
        let l = Nano7HomeLayout(canvasHeight: 432)
        #expect(l.rowsPerPage == 3 && l.pitch == 128)
        // Template matches in docs/coldboot-evidence/20261202-mac-home.png.
        #expect(l.iconOrigin(0) == CGPoint(x: 8, y: 30))
        #expect(l.iconOrigin(1) == CGPoint(x: 120, y: 30))
        #expect(l.iconOrigin(2) == CGPoint(x: 8, y: 158))
        #expect(l.iconOrigin(4) == CGPoint(x: 8, y: 286))
        #expect(l.iconOrigin(6) == CGPoint(x: 8, y: 30))
        #expect(l.page(of: 6) == 1)
        #expect(l.dotsY == 418)
        #expect(l.firstDotX(pages: 2) == 109)
        #expect(l.pageCount(apps: 8) == 2)
    }

    @Test("Any height: icons and labels never overlap each other or the dots")
    func noOverlap() {
        var h = 200.0
        while h <= 900 {
            let l = Nano7HomeLayout(canvasHeight: h)
            #expect((1...3).contains(l.rowsPerPage))
            if l.rowsPerPage > 1 { #expect(l.pitch >= Nano7HomeLayout.minimumRowPitch && l.pitch <= 128) }
            let last = l.iconOrigin(l.iconsPerPage - 1)
            if l.rowsPerPage > 1 || h >= 30 + 118 + 16 {
                #expect(last.y + Nano7HomeLayout.iconWithLabelHeight <= l.dotsY - Nano7HomeLayout.labelToDots + 1e-9, "h \(h)")
            }
            h += 0.5
        }
    }

    @Test("Rows per page never decrease as the canvas grows")
    func monotonic() {
        var previous = 0
        for h in stride(from: 150.0, through: 1000, by: 1) {
            let rows = Nano7HomeLayout(canvasHeight: h).rowsPerPage
            #expect(rows >= previous)
            previous = rows
        }
    }

    @Test("App order follows the user guide; page 1 is full and Clock, Settings open on page 2")
    func apps() {
        #expect(Nano7HomeApp.allCases.prefix(8) == [.music, .videos, .fitness, .podcasts, .photos, .radio, .clock, .settings])
        #expect(Nano7HomeApp.visible() == [.music, .videos, .fitness, .podcasts, .photos, .radio, .clock, .settings, .audiobooks, .voiceMemos])
        #expect(Nano7HomeApp.onHomeScreen == [.music, .videos, .fitness, .podcasts, .photos, .radio, .clock, .settings, .voiceMemos])
        #expect(Nano7HomeApp.onHomeScreen(hasBooks: true).contains(.audiobooks) && !Nano7HomeApp.onHomeScreen(hasBooks: false).contains(.audiobooks))
        #expect(Nano7HomeApp.visible(implemented: Set(Nano7HomeApp.allCases)) == Nano7HomeApp.allCases)
        #expect(Nano7HomeApp.visible(implemented: [.settings, .music]) == [.music, .settings])
        #expect(Set(Nano7HomeApp.allCases.map(\.iconIndex)).count == Nano7HomeApp.allCases.count)
    }

    @Test("Battery image index covers 10…32")
    func battery() {
        #expect(Nano7Battery.lightBarImageIndex(level: 0) == 10)
        #expect(Nano7Battery.lightBarImageIndex(level: 1) == 32)
        #expect(Nano7Battery.lightBarImageIndex(level: 2) == 32)
        #expect(Nano7Battery.lightBarImageIndex(level: -1) == 10)
        #expect(Nano7Battery.lightBarImageIndex(level: .nan) == 32)
        #expect(Nano7ListMetrics.visibleRows(canvasHeight: 432) == 7)
    }
}

@Suite("nano 7 Home button")
struct Nano7HomeButtonTests {
    @Test("One press goes Home, at release")
    func single() {
        var b = Nano7HomeButton()
        b.press(at: 10)
        #expect(b.isDown)
        #expect(b.release(at: 10.1, hasNowPlaying: true) == .goHome)
        #expect(b.release(at: 10.2, hasNowPlaying: true) == nil) // no press, no action
    }

    @Test("Two quick presses open Now Playing only when something is loaded")
    func double() {
        var b = Nano7HomeButton()
        b.press(at: 0); _ = b.release(at: 0.1, hasNowPlaying: true)
        b.press(at: 0.4)
        #expect(b.release(at: 0.5, hasNowPlaying: true) == .nowPlaying)
        var c = Nano7HomeButton()
        c.press(at: 0); _ = c.release(at: 0.1, hasNowPlaying: false)
        c.press(at: 0.4)
        #expect(c.release(at: 0.5, hasNowPlaying: false) == nil)
    }

    @Test("Presses further apart than the interval are separate single presses")
    func slow() {
        var b = Nano7HomeButton()
        b.press(at: 0); _ = b.release(at: 0.1, hasNowPlaying: true)
        b.press(at: 0.1 + Nano7HomeButton.multiClickInterval + 0.01)
        #expect(b.release(at: 0.7, hasNowPlaying: true) == .goHome)
    }

    @Test("Three presses: the accessibility shortcut, only when it is set")
    func triple() {
        for enabled in [false, true] {
            var b = Nano7HomeButton()
            var last: Nano7HomeButton.Action?
            for i in 0..<3 {
                b.press(at: Double(i) * 0.3)
                last = b.release(at: Double(i) * 0.3 + 0.1, hasNowPlaying: true, shortcutEnabled: enabled)
            }
            #expect(last == (enabled ? .accessibilityShortcut : nil))
            b.press(at: 0.95)
            #expect(b.release(at: 1.0, hasNowPlaying: true) == .goHome) // a fourth starts over
        }
    }

    @Test("A long hold acts like one press and ends the click sequence")
    func hold() {
        var b = Nano7HomeButton()
        b.press(at: 0); _ = b.release(at: 0.1, hasNowPlaying: true)
        b.press(at: 0.3)
        #expect(b.release(at: 2.3, hasNowPlaying: true) == .goHome)
        b.press(at: 2.5)
        #expect(b.release(at: 2.6, hasNowPlaying: true) == .goHome)
    }

    @Test("Random press sequences: every release is goHome, nowPlaying, shortcut or nil, and down/up alternate")
    func randomSequences() {
        var rng = SeededRandom(seed: 0x401E)
        for _ in 0..<300 {
            var b = Nano7HomeButton()
            var t = 0.0
            var homes = 0
            for _ in 0..<rng.int(1...12) {
                t += rng.double(0.05...1.2)
                b.press(at: t)
                t += rng.double(0.02...1.5)
                let a = b.release(at: t, hasNowPlaying: rng.bool(), shortcutEnabled: rng.bool())
                if a == .goHome { homes += 1 }
                #expect(!b.isDown)
                #expect((1...3).contains(b.clickCount))
            }
            #expect(homes >= 1) // the first release of a sequence always goes Home
        }
    }

    @Test("Cancel drops a half press")
    func cancel() {
        var b = Nano7HomeButton()
        b.press(at: 0)
        b.cancel()
        #expect(b.release(at: 0.1, hasNowPlaying: true) == nil)
    }
}

@Suite("nano 7 transition table and Music menu")
struct Nano7TransitionTimingTests {
    @Test("Each row is pinned")
    func pinned() {
        #expect(Nano7Transitions.navigationPush == PixoTiming(270, .linear, resource: 0x0dad_1859))
        #expect(Nano7Transitions.appOpen == PixoTiming(270, .quadEaseOut, resource: 0x0dad_1874))
        #expect(Nano7Transitions.appClose == PixoTiming(245, .linear, resource: 0x0dad_1875))
        #expect(Nano7Transitions.trackListSlide == PixoSlide(timing: PixoTiming(270, .linear, resource: 0x0dad_1859), distance: 240))
        #expect(Nano7Transitions.nowPlayingControlsShow == PixoTiming(120, .linear, resource: 0x0dad_1870))
        #expect(Nano7Transitions.nowPlayingControlsHide == PixoTiming(300, .linear, resource: 0x0dad_1871))
        #expect(Nano7Transitions.radioControlsShow == PixoTiming(175, .quadEaseOut, delayMS: 175, resource: 0x0dad_189f))
        #expect(Nano7Transitions.radioControlsHide == PixoTiming(120, .quadEaseIn, resource: 0x0dad_18a0))
        #expect(Nano7Transitions.swipeBackFinish == PixoTiming(270, .linear, resource: 0x0dad_185d))
        #expect(Nano7Transitions.homePageSettle == NanoTiming(.easeOut, 0.3))
        #expect(Nano7Transitions.homeButtonHighlight == NanoTiming(.easeOut, 0.1))
        #expect(Nano7Transitions.swipeBackSettle == NanoTiming(.easeOut, 0.25))
        #expect(Nano7Transitions.homeEditToggleAnimates == false)
        #expect(Nano7Transitions.homeIconDrop == NanoTiming(.easeInOut, 0.2))
        #expect(Nano7PhoneCanvas.homeRingDiameter == 0.44 && Nano7PhoneCanvas.homeRingLine == 0.035)
        #expect(Nano7Transitions.pushTransition == .moveFromTrailing)
    }

    @Test("Music menu: guide order, Now Playing only while loaded")
    func menu() {
        // Firmware menu resource order (osos.dec 0x8572ec), without Audiobooks/iTunes U;
        // Podcasts (0x0dad0ac5, icons 1221/1222) opens the Podcasts list.
        #expect(Nano7MusicCategory.menu(hasNowPlaying: false)
            == [.geniusMixes, .playlists, .artists, .albums, .songs, .genres, .composers, .compilations, .podcasts])
        #expect(Nano7MusicCategory.menu(hasNowPlaying: true).first == .nowPlaying)
        #expect(Nano7MusicCategory.allCases.compactMap(\.entryKind) == [.playlist, .artist, .album, .song])
        #expect(Nano7MusicCategory.podcasts.titleKey == 0x0dad_0ac5 && Nano7MusicCategory.podcasts.englishTitle == "Podcasts")
        #expect(Nano7MusicCategory.podcasts.iconIndex.normal == 1221 && Nano7MusicCategory.podcasts.iconIndex.highlighted == 1222)
    }
}

@Suite("Songs imported from Files")
struct ImportedSongTests {
    func song(_ title: String, hash: String, artist: String = "", id: String? = nil) -> ImportedSong {
        let i = id ?? ImportedSongLibrary.newID()
        return ImportedSong(id: i, storedName: ImportedSongLibrary.storedName(id: i, originalName: "x.mp3") ?? "",
                            originalName: title + ".mp3", title: title, artist: artist, duration: 61.5,
                            byteCount: 1000, contentHash: hash, addedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test("IDs are file: prefixed and never look like MusicKit or MediaPlayer IDs")
    func ids() {
        let id = ImportedSongLibrary.newID(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        #expect(id == "file:00000000-0000-0000-0000-000000000001")
        #expect(ImportedSongLibrary.isImportedID(id))
        #expect(!ImportedSongLibrary.isImportedID("i.abc") && !ImportedSongLibrary.isImportedID("1234567"))
    }

    @Test("Stored names keep a playable extension, lower-cased; others are refused")
    func storedNames() {
        let id = "file:AB-12"
        #expect(ImportedSongLibrary.storedName(id: id, originalName: "Song.MP3") == "AB-12.mp3")
        #expect(ImportedSongLibrary.storedName(id: id, originalName: "a.b.flac") == "AB-12.flac")
        #expect(ImportedSongLibrary.storedName(id: id, originalName: "notes.txt") == nil)
        #expect(ImportedSongLibrary.storedName(id: id, originalName: "noext") == nil)
        #expect(ImportedSongLibrary.storedName(id: "file:../../x", originalName: "a.mp3") == "x.mp3")
        #expect(ImportedSongLibrary.storedName(id: "file:/", originalName: "a.mp3") == nil)
    }

    @Test("Title: the tag, else the file name without its extension")
    func titles() {
        #expect(ImportedSongLibrary.displayTitle(metadataTitle: " Hey ", originalName: "x.mp3") == "Hey")
        #expect(ImportedSongLibrary.displayTitle(metadataTitle: "  ", originalName: "My Song.m4a") == "My Song")
        #expect(ImportedSongLibrary.displayTitle(metadataTitle: nil, originalName: "dir/a.b.wav") == "a.b")
        #expect(ImportedSongLibrary.displayTitle(metadataTitle: nil, originalName: ".mp3") == ".mp3")
    }

    @Test("The same file twice is kept once; remove takes it out")
    func dedupe() {
        var lib = ImportedSongLibrary()
        let a = song("A", hash: "h1")
        #expect(lib.add(a) == .added(a))
        #expect(lib.add(song("A copy", hash: "h1")) == .duplicate(a))
        #expect(lib.songs.count == 1)
        #expect(lib.remove(id: a.id) == a)
        #expect(lib.remove(id: a.id) == nil)
        #expect(lib.songs.isEmpty)
    }

    @Test("Title order is case-, accent- and number-aware, stable by ID")
    func order() {
        var lib = ImportedSongLibrary()
        for (t, h, id) in [("b", "1", "file:2"), ("Á", "2", "file:1"), ("track 10", "3", "file:3"),
                           ("track 9", "4", "file:4"), ("B", "5", "file:0")] {
            _ = lib.add(song(t, hash: h, id: id))
        }
        #expect(lib.sortedByTitle.map(\.title) == ["Á", "B", "b", "track 9", "track 10"])
        #expect(lib.entries.allSatisfy { $0.kind == .song && $0.isLibrary })
        #expect(lib.entries.first?.durationMs == 61500)
    }

    @Test("Sync candidates are transferable with the file's size")
    func tracks() {
        var lib = ImportedSongLibrary()
        _ = lib.add(song("A", hash: "h", artist: "X"))
        let t = lib.phoneTracks[0]
        #expect(t.availability == .transferable && t.estimatedBytes == 1000)
        #expect(t.metadata.artist == "X" && ImportedSongLibrary.isImportedID(t.id))
    }

    @Test("JSON round trip (random libraries)")
    func roundTrip() throws {
        var rng = SeededRandom(seed: 0x1F11E)
        let alphabet = Array("abcXYZ éü音樂 ")
        for _ in 0..<100 {
            var lib = ImportedSongLibrary()
            for n in 0..<rng.int(0...8) {
                _ = lib.add(song(rng.string(from: alphabet, maxLength: 12), hash: "\(n)", artist: rng.string(from: alphabet, maxLength: 6)))
            }
            #expect(try ImportedSongLibrary.decode(lib.encoded()) == lib)
        }
    }

    @Test("Merged Songs and imported-only artists")
    func merge() {
        var lib = ImportedSongLibrary()
        _ = lib.add(song("b song", hash: "1", artist: "Local Band", id: "file:1"))
        _ = lib.add(song("c song", hash: "2", artist: "Shared", id: "file:2"))
        let account = [MusicEntry(id: "i.1", kind: .song, title: "A song", isLibrary: true),
                       MusicEntry(id: "i.2", kind: .song, title: "Z song", isLibrary: true)]
        #expect(Nano7LibraryMerge.songs(account: account, imported: lib).map(\.id) == ["i.1", "file:1", "file:2", "i.2"])
        let artists = Nano7LibraryMerge.importedArtists(lib, excluding: ["shared"])
        #expect(artists.map(\.title) == ["Local Band"])
        #expect(Nano7LibraryMerge.importedSongs(artist: "local band", in: lib).map(\.id) == ["file:1"])
    }
}
