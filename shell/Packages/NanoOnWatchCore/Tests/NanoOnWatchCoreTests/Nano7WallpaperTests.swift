import Testing
@testable import NanoOnWatchCore

@Suite("nano 7 wallpapers")
struct Nano7WallpaperTests {
    /// The OS list, colour by colour (osos.dec 0x84486c).
    @Test("Every colour gets the OS list's images")
    func table() {
        let fifth = [446, 342, 447, 447, 447, 447, 447, 447, 446, 447, 447, 447]
        for id in ["2012-slate", "2012-silver", "2012-blue", "2012-green", "2012-yellow", "2012-pink", "2012-purple", "2012-red",
                   "2015-spaceGray", "2015-gold", "2015-pink", "2015-blue"] {
            let slot = Nano7FaceTone.colorSlot(id)
            #expect((0..<4).map { Nano7Wallpaper.image($0, bodyID: id) } == [342, 368, 394, 420].map { $0 + slot })
            #expect((0..<4).map { Nano7Wallpaper.thumbnail($0, bodyID: id) } == [355, 381, 407, 433].map { $0 + slot })
            #expect(Nano7Wallpaper.image(4, bodyID: id) == fifth[slot])
        }
        #expect(Nano7Wallpaper.image(99, bodyID: "2012-slate") == 342)
    }
}
