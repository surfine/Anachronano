import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("nano 7 swipe back")
struct Nano7SwipeBackTests {
    @Test("Emulator: 20 px does not move the screen, 60 px puts it at 40; it follows back toward 0")
    func measured() {
        var s = Nano7SwipeBack()
        #expect(s.update(dx: 20, dy: 0) == 0)
        #expect(!s.isTracking)
        #expect(s.update(dx: 60, dy: 0) == 40)
        #expect(s.isTracking)
        #expect(s.update(dx: 30, dy: 0) == 10)
        #expect(s.update(dx: 10, dy: 0) == 0)
    }

    @Test("Released at offset 40 slowly: stays (emulator); past half the screen: goes back")
    func commit() {
        var s = Nano7SwipeBack()
        s.update(dx: 60, dy: 0)
        let r1 = s.end(dx: 60, predictedDX: 60)
        #expect(!r1)
        s.update(dx: 141, dy: 0)
        let r2 = s.end(dx: 140, predictedDX: 140)
        #expect(!r2)
        s.update(dx: 141, dy: 0)
        let r3 = s.end(dx: 141, predictedDX: 141)
        #expect(r3)
        // A flick: short drag, far predicted end.
        s.update(dx: 50, dy: 0)
        let r4 = s.end(dx: 50, predictedDX: 300)
        #expect(r4)
        #expect(s.offset == 0 && !s.isTracking)
    }

    @Test("Vertical or leftward moves never start it; a drag that never started never goes back")
    func direction() {
        var s = Nano7SwipeBack()
        #expect(s.update(dx: 30, dy: 40) == 0)
        #expect(s.update(dx: -80, dy: 0) == 0)
        let r5 = s.end(dx: 200, predictedDX: 400)
        #expect(!r5)
    }

    @Test("Random drags: offset stays in 0…240 and is monotonic in the translation", arguments: PropertySeeds.all)
    func property(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        var s = Nano7SwipeBack()
        var last = -Double.infinity
        let xs = (0..<200).map { _ in rng.double(-100...500) }.sorted()
        for x in xs {
            let o = Nano7SwipeBack.offset(forTranslation: x)
            #expect(o >= 0 && o <= 240)
            #expect(o >= last)
            last = o
            s.update(dx: x, dy: 0)
        }
    }

    @Test("Home dimming: 0.5 at rest, matches the emulator's 34 and 42 grey, 0 at full width")
    func dimming() {
        #expect(Nano7SwipeBack.homeDimming(offset: 0) == 0.5)
        #expect(Nano7SwipeBack.homeDimming(offset: 240) == 0)
        // Home grey 59 under the black.
        #expect(abs(59 * (1 - Nano7SwipeBack.homeDimming(offset: 40)) - 34) < 1.5)
        #expect(abs(59 * (1 - Nano7SwipeBack.homeDimming(offset: 100)) - 42) < 1.5)
    }
}

@Suite("nano 7 row selection during a swipe")
struct Nano7TapGateTests {
    @Test("No swipe: the pressed row is blue and its tap runs")
    func plain() {
        let g = Nano7TapGate()
        #expect(g.showsSelection(isPressed: true))
        #expect(!g.showsSelection(isPressed: false))
        #expect(g.allowsTap(at: 5))
    }

    @Test("A swipe back clears the selection and swallows the release, also just after it")
    func swipe() {
        var g = Nano7TapGate()
        g.swipeBegan()
        #expect(!g.showsSelection(isPressed: true))
        #expect(!g.allowsTap(at: 1))
        g.swipeEnded(at: 2)
        #expect(!g.allowsTap(at: 2))
        #expect(!g.allowsTap(at: 2.29))
        #expect(g.allowsTap(at: 2.31))
        #expect(g.showsSelection(isPressed: true))
    }

    @Test("Random event orders: never a tap while swiping or within 0.3 s after", arguments: PropertySeeds.all)
    func property(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        var g = Nano7TapGate()
        var t = 0.0
        var swiping = false
        var lastEnd = -10.0
        for _ in 0..<300 {
            t += rng.double(0...0.4)
            switch rng.int(0...2) {
            case 0: g.swipeBegan(); swiping = true
            case 1: if swiping { g.swipeEnded(at: t); swiping = false; lastEnd = t }
            default:
                #expect(g.allowsTap(at: t) == (!swiping && t - lastEnd >= Nano7TapGate.afterSwipe))
            }
        }
    }
}

@Suite("nano 7 swipe hint")
struct Nano7SwipeHintTests {
    @Test("Shows on the first app opened, never again once dismissed")
    func once() {
        var h = Nano7SwipeHint(dismissed: false)
        let r10 = h.appOpened()
        #expect(r10)
        h.dismiss()
        #expect(!h.isShowing)
        for _ in 0..<5 {
            let again = h.appOpened()
            #expect(!again)
        }
        var stored = Nano7SwipeHint(dismissed: h.dismissed)
        let r11 = stored.appOpened()
        #expect(!r11)
    }

    @Test("Closed without Dismiss: it shows again next time")
    func notDismissed() {
        var h = Nano7SwipeHint(dismissed: false)
        let r12 = h.appOpened()
        #expect(r12)
        h.appClosed()
        #expect(!h.isShowing)
        let r13 = h.appOpened()
        #expect(r13)
    }
}

@Suite("nano 7 Home paging and order")
struct Nano7HomePagingTests {
    @Test("Emulator: a slow 116 px drag settles back; past half a page or a flick turns it")
    func settle() {
        #expect(Nano7HomePaging.settle(page: 0, pages: 2, translation: -116, predicted: -116) == 0)
        #expect(Nano7HomePaging.settle(page: 0, pages: 2, translation: -121, predicted: -121) == 1)
        #expect(Nano7HomePaging.settle(page: 0, pages: 2, translation: -40, predicted: -300) == 1)
        #expect(Nano7HomePaging.settle(page: 1, pages: 2, translation: 130, predicted: 130) == 0)
        #expect(Nano7HomePaging.settle(page: 1, pages: 2, translation: -300, predicted: -400) == 1)
        #expect(Nano7HomePaging.settle(page: 0, pages: 2, translation: 300, predicted: 400) == 0)
    }

    @Test("Drag follows one to one inside, half past the ends")
    func drag() {
        #expect(Nano7HomePaging.dragOffset(translation: -116, page: 0, pages: 2) == -116)
        #expect(Nano7HomePaging.dragOffset(translation: 60, page: 0, pages: 2) == 30)
        #expect(Nano7HomePaging.dragOffset(translation: -60, page: 1, pages: 2) == -30)
        #expect(Nano7HomePaging.dragOffset(translation: 60, page: 1, pages: 2) == 60)
    }

    @Test("Default order: page 1 as on the device, Clock and Settings first on page 2")
    func placements() {
        let o = Nano7HomeOrder()
        let p = o.placements(visible: Nano7HomeApp.onHomeScreen)
        #expect(p.map(\.app) == [.music, .videos, .fitness, .podcasts, .photos, .radio, .clock, .settings, .voiceMemos])
        #expect(p.map(\.slot) == [0, 1, 2, 3, 4, 5, 6, 7, 10])
        #expect(o.pageCount(visible: Nano7HomeApp.onHomeScreen, iconsPerPage: 6) == 2)
        #expect(o.pageCount(visible: [.music], iconsPerPage: 6) == 1)
    }

    @Test("Moves swap slots; the order stays a permutation (random moves)", arguments: PropertySeeds.all)
    func moves(seed: UInt64) throws {
        var rng = SeededRandom(seed: seed)
        var o = Nano7HomeOrder()
        for _ in 0..<100 {
            let app = rng.pick(Nano7HomeApp.allCases)
            let slot = rng.int(-2...12)
            let before = o
            o.move(app, toSlot: slot)
            #expect(Set(o.apps) == Set(Nano7HomeApp.allCases))
            #expect(o.apps.count == Nano7HomeApp.allCases.count)
            if (0..<Nano7HomeApp.allCases.count).contains(slot) {
                #expect(o.slot(of: app) == slot)
                // Only the two slots changed.
                let changed = zip(before.apps, o.apps).filter { $0 != $1 }.count
                #expect(changed == 0 || changed == 2)
            } else {
                #expect(o == before)
            }
        }
        let data = try JSONEncoder().encode(o)
        #expect(try JSONDecoder().decode(Nano7HomeOrder.self, from: data) == o)
    }

    @Test("Jiggle drop: an icon's own centre maps back to its slot; outside the grid nothing")
    func slotHit() {
        for h in [432.0, 480, 520, 300] {
            let l = Nano7HomeLayout(canvasHeight: h)
            for page in 0..<2 {
                for i in 0..<l.iconsPerPage {
                    let slot = page * l.iconsPerPage + i
                    let o = l.iconOrigin(slot)
                    let c = CGPoint(x: o.x + Nano7HomeLayout.iconSize / 2, y: o.y + Nano7HomeLayout.iconSize / 2)
                    #expect(l.slot(at: c, page: page) == slot)
                }
            }
            #expect(l.slot(at: CGPoint(x: 120, y: 10), page: 0) == nil)
            #expect(l.slot(at: CGPoint(x: -5, y: 100), page: 0) == nil)
            #expect(l.slot(at: CGPoint(x: 100, y: Nano7HomeLayout.firstRowY + l.pitch * Double(l.rowsPerPage) + 1), page: 0) == nil)
        }
    }

    @Test("Bad stored orders are repaired")
    func repair() {
        let o = Nano7HomeOrder(apps: [.settings, .settings, .music])
        #expect(o.apps.first == .settings)
        #expect(o.apps.count == Nano7HomeApp.allCases.count)
        #expect(Set(o.apps) == Set(Nano7HomeApp.allCases))
    }
}

@Suite("nano 7 Settings list")
struct Nano7SettingsListTests {
    @Test("Grouped list geometry matches the emulator capture")
    func geometry() {
        // Bluetooth group: border rows 32 and 89; General group: 100…389 (5 rows).
        let firstTop = 27 + Nano7GroupedList.topMargin
        #expect(firstTop == 32)
        #expect(firstTop + Nano7GroupedList.groupHeight(rows: 1) - 1 == 89)
        let second = firstTop + Nano7GroupedList.groupHeight(rows: 1) + Nano7GroupedList.groupGap
        #expect(second == 100)
        #expect(second + Nano7GroupedList.groupHeight(rows: 5) - 1 == 389)
        #expect(Nano7GroupedList.groupX + Nano7GroupedList.groupWidth - 1 == 234)
        #expect(Nano7GroupedList.pinstripe.count == 7)
    }

    @Test("The iPhone group's rows")
    func rows() {
        #expect(Nano7SettingsRow.allCases == [.musicAccount, .playlists, .watchSync, .display, .importedSongs])
    }
}

@Suite("nano 7 app open and close point")
struct Nano7LaunchPointTests {
    @Test("Settings opens from page 2 (its own page), from its icon's centre")
    func settings() {
        let order = Nano7HomeOrder()
        let l = Nano7HomeLayout(canvasHeight: 432)
        let p = l.launchPoint(slot: order.slot(of: .settings))
        #expect(p.page == 1)
        #expect(abs(p.x - (120 + 56) / 240.0) < 1e-9)
        #expect(abs(p.y - (30 + 56) / 432.0) < 1e-9)
        #expect(l.launchPoint(slot: order.slot(of: .music)).page == 0)
    }

    @Test("Every slot, every height: the page is the icon's page and the anchor is inside the canvas")
    func all() {
        for h in [300.0, 432, 480, 520, 600] {
            let l = Nano7HomeLayout(canvasHeight: h)
            for slot in 0..<(3 * l.iconsPerPage) {
                let p = l.launchPoint(slot: slot)
                #expect(p.page == slot / l.iconsPerPage)
                #expect(p.x > 0 && p.x < 1 && p.y > 0 && p.y < 1)
                #expect(l.slot(at: CGPoint(x: p.x * 240, y: p.y * h), page: p.page) == slot)
            }
        }
    }

    @Test("After moving Settings in jiggle mode, it opens from its new page")
    func moved() {
        var order = Nano7HomeOrder()
        order.move(.settings, toSlot: 1)
        #expect(Nano7HomeLayout(canvasHeight: 432).launchPoint(slot: order.slot(of: .settings)).page == 0)
    }
}

@Suite("iPhone sync words and watch storage")
struct PhoneSyncTextTests {
    static let phases: [PhoneSyncEngine.Phase] = [
        .idle, .waitingForWatch, .preparing(done: 2, total: 5), .queued(files: 0), .queued(files: 1),
        .queued(files: 7), .failed(.memoNotSaved("disk full")), .failed(.watchAppNewer),
    ]

    @Test("English has no Chinese characters, Chinese differs from English, both non-empty", arguments: phases)
    func languages(phase: PhoneSyncEngine.Phase) {
        let en = PhoneSyncText.status(phase, zh: false)
        let zh = PhoneSyncText.status(phase, zh: true)
        #expect(!en.isEmpty && !zh.isEmpty && en != zh)
        #expect(!en.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3000...0x303F).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) })
        #expect(zh.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) })
    }

    @Test("The phase-B bug: queued 0 files reads in English under an English iPhone")
    func queued() {
        #expect(PhoneSyncText.status(.queued(files: 0), zh: false) == "Changes Sent to Apple Watch")
        #expect(PhoneSyncText.status(.queued(files: 0), zh: true) == "變更已送到 Apple Watch")
    }

    @Test("Watch storage: a simulated watch's report (the Mac's disk) is not shown")
    func storage() {
        let gb: Int64 = 1_000_000_000
        let mac = WatchCapacity(totalBytes: 994 * gb, freeBytes: 13 * gb)
        #expect(WatchStorageDisplay.shown(mac, reportedBySimulator: true) == nil)
        #expect(WatchStorageDisplay.shown(nil, reportedBySimulator: false) == nil)
        #expect(WatchStorageDisplay.shown(WatchCapacity(totalBytes: 0, freeBytes: 0), reportedBySimulator: false) == nil)
        #expect(WatchStorageDisplay.shown(WatchCapacity(totalBytes: 10, freeBytes: 11), reportedBySimulator: false) == nil)
        let real = WatchStorageDisplay.shown(WatchCapacity(totalBytes: 64 * gb, freeBytes: 41 * gb), reportedBySimulator: false)
        #expect(real?.total == 64 * gb && real?.free == 41 * gb)
    }
}
