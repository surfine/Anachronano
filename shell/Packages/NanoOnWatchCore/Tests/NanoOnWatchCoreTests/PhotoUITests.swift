import Foundation
import Testing
@testable import NanoOnWatchCore

// Ticket G: Photos app screens, Settings › Photos, zoom/pan/swipe (docs/NANO7-PHONE-SKIN.md).

@Suite("Photos menu and settings model")
struct PhotoMenuTopTests {
    func photo(_ id: String) -> PhotoAssetRef {
        PhotoAssetRef(id: id, created: Date(timeIntervalSince1970: 1), pixelWidth: 400, pixelHeight: 300)
    }

    @Test("Top-level menu: All Photos then Photo Albums with counts; empty with no photos")
    func topRows() {
        let all = [photo("a"), photo("b"), photo("c")]
        let albums = [
            PhotoAlbumRef(id: "z", title: "Zoo", assetIDs: ["a"]),
            PhotoAlbumRef(id: "e", title: "Empty", assetIDs: []),
            PhotoAlbumRef(id: "f", title: "Favourites", kind: .favourites, assetIDs: ["b"]),
            PhotoAlbumRef(id: "b", title: "Beach", assetIDs: ["a", "b"]),
        ]
        #expect(PhotoMenu.topRows(allPhotos: all, albums: albums) == [.allPhotos(count: 3), .photoAlbums(count: 3)])
        #expect(PhotoMenu.topRows(allPhotos: [], albums: albums).isEmpty)
        // Photo Albums lists Favourites first, then albums by title, empty ones hidden.
        #expect(PhotoMenu.albums(albums).map(\.title) == ["Favourites", "Beach", "Zoo"])
        #expect(PhotoMenu.albums(albums).map(\.title) != ["Zoo", "Beach", "Favourites"])
    }

    @Test("Count strings: singular only for one")
    func countKeys() {
        #expect(PhotoMenu.photoCountKey(for: 1) == PhotoMenu.onePhotoKey)
        #expect(PhotoMenu.photoCountKey(for: 0) == PhotoMenu.photosCountKey)
        #expect(PhotoMenu.photoCountKey(for: 12) == PhotoMenu.photosCountKey)
        #expect(PhotoMenu.albumCountKey(for: 1) == PhotoMenu.oneAlbumKey)
        #expect(PhotoMenu.albumCountKey(for: 2) == PhotoMenu.albumsCountKey)
        #expect(PhotoMenu.allPhotosKey == 0x0dad_0ff9 && PhotoMenu.albumsKey == 0x0dad_0ffb)
        #expect(PhotoMenu.albumsKey != PhotoMenu.allPhotosKey)
    }

    @Test("Transitions: firmware keys, order, Random only picks real transitions")
    func transitions() {
        #expect(SlideshowTransition.allCases.map(\.titleKey) == [
            0x0dad_1017, 0x0dad_1018, 0x0dad_1019, 0x0dad_101a, 0x0dad_101b, 0x0dad_101c,
            0x0dad_101d, 0x0dad_101e, 0x0dad_101f, 0x0dad_1021,
        ])
        #expect(Set(SlideshowTransition.allCases.map(\.titleKey)).count == SlideshowTransition.allCases.count)
        #expect(Set(SlideshowTransition.allCases.map(\.englishTitle)).count == SlideshowTransition.allCases.count)
        var rng = SeededRandom(seed: 0x5011)
        var seen = Set<SlideshowTransition>()
        for _ in 0..<200 {
            let picked = SlideshowTransition.resolve(.random, using: &rng)
            #expect(picked != .random && picked != .none)
            #expect(SlideshowTransition.randomChoices.contains(picked))
            seen.insert(picked)
        }
        #expect(seen.count > 1)
        #expect(SlideshowTransition.resolve(.fadeToBlack) == .fadeToBlack)
        let s = SlideshowSettings()
        #expect(s.transition == .dissolve && s.timePerSlide == 3 && !s.repeats && !s.shuffle)
        let custom = SlideshowSettings(timePerSlide: 10, repeats: true, shuffle: true, transition: .cube)
        #expect(custom.transition == .cube && custom.timePerSlide == 10)
        // Settings persisted as JSON keep the transition.
        let data = try! JSONEncoder().encode(custom)
        #expect((try! JSONDecoder().decode(SlideshowSettings.self, from: data)) == custom)
    }
}

@Suite("Full-screen photo layout, zoom and swipes")
struct PhotoViewerTests {
    @Test("Layout from the guide figure p.37: 47 top, 50 bottom, controls 26 / 120 / 214 at y 407")
    func layout() {
        #expect(PhotoViewerLayout.topBarHeight == 47)
        #expect(PhotoViewerLayout.bottomBarHeight == 50)
        #expect(PhotoViewerLayout.bottomBarTop == 382)
        #expect(PhotoViewerLayout.controlsCenterY == 407)
        #expect(PhotoViewerLayout.previousCenterX == 26 && PhotoViewerLayout.playCenterX == 120 && PhotoViewerLayout.nextCenterX == 214)
        #expect(PhotoViewerLayout.previousCenterX + PhotoViewerLayout.nextCenterX == 240)
        #expect(PhotoViewerLayout.topBarHeight + PhotoViewerLayout.bottomBarHeight < 432)
        #expect(PhotoImageSizing.gridColumns == 4 && PhotoImageSizing.gridCell == 60)
    }

    @Test("Pan stops at the edges and reports the overflow that switches photo")
    func panEdges() {
        // A 240x320 photo fitted in the 240x432 canvas, zoomed 2.5x: width 600 (limit 180),
        // height 800 (limit 184).
        var z = PhotoZoom(scale: 2.5)
        z.clamp(contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        let a = z.pan(dx: 100, dy: 0, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(z.offsetX == 100 && a.x == 0)
        // Offsets add up: from +100, -320 wants -220, stops at the right edge (-180)
        // and overflows -40.
        let b = z.pan(dx: -320, dy: 0, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(z.offsetX == -180 && abs(b.x + 40) < 0.0001)
        #expect(PhotoSwipe.edgeSwitch(overflowX: b.x) == .next)
        // A small overflow does not switch.
        #expect(PhotoSwipe.edgeSwitch(overflowX: -39) == nil)
        // Past the left edge (+180), pushing right by 400 overflows +40: previous photo.
        let c = z.pan(dx: 400, dy: 0, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(z.offsetX == 180 && abs(c.x - 40) < 0.0001)
        #expect(PhotoSwipe.edgeSwitch(overflowX: c.x) == .previous)
    }

    @Test("Pinch clamps 1…5 and resets offsets at 1x; unzoomed photo has no pan room")
    func pinch() {
        var z = PhotoZoom(scale: 0.4)
        z.setScale(0.4, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(z.scale == 1 && z.offsetX == 0 && z.offsetY == 0 && !z.isZoomed)
        z.setScale(50, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(z.scale == 5)
        z.offsetX = 10_000; z.offsetY = -10_000
        z.setScale(2, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(z.offsetX == 120 && z.offsetY == -104)
        z.setScale(1, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(z.offsetX == 0 && z.offsetY == 0)
    }

    @Test("Double tap zooms to 2.5x around the tap and back to 1x")
    func doubleTap() {
        var z = PhotoZoom()
        // Tap the left half of the screen (x 40 of 240, y 216).
        let zoomedIn = z.toggleDoubleTap(atX: 40, y: 216, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(zoomedIn)
        #expect(z.scale == 2.5 && z.offsetX == 120 && z.offsetY == 0)
        // The tapped content point stays under the finger: with scale s and offset o,
        // the content point under screen x is the same before and after the zoom.
        #expect(((40 - 120) - z.offsetX) / z.scale == ((40 - 120) - 0) / 1.0)
        let zoomedInAgain = z.toggleDoubleTap(atX: 200, y: 100, contentWidth: 240, contentHeight: 320, canvasWidth: 240, canvasHeight: 432)
        #expect(!zoomedInAgain)
        #expect(z.scale == 1 && z.offsetX == 0 && z.offsetY == 0 && !z.isZoomed)
    }

    @Test("Swipe threshold, flick and direction")
    func swipe() {
        #expect(PhotoSwipe.direction(dx: -50, predictedDX: -50) == .next)
        #expect(PhotoSwipe.direction(dx: 50, predictedDX: 50) == .previous)
        #expect(PhotoSwipe.direction(dx: -10, predictedDX: -10) == nil)
        #expect(PhotoSwipe.direction(dx: -10, predictedDX: -80) == .next)
        #expect(PhotoSwipe.direction(dx: 20, predictedDX: 90) == .previous)
        #expect(PhotoSwipe.direction(dx: 39, predictedDX: 59) == nil)
    }
}

@Suite("Photo transitions in Nano7Transitions")
struct PhotoTransitionTests {
    @Test("Each photo transition is pinned to its firmware T10N resource")
    func pinned() {
        #expect(Nano7Transitions.photoControlsShow == PixoTiming(120, .linear, resource: 0x0dad_1870))
        #expect(Nano7Transitions.photoControlsHide == PixoTiming(300, .linear, resource: 0x0dad_1871))
        #expect(Nano7Transitions.photoSlideInFromTrailing == PixoTiming(270, .linear, resource: 0x0dad_1859))
        #expect(Nano7Transitions.photoSlideOutToLeading == PixoTiming(270, .linear, resource: 0x0dad_185c))
        #expect(Nano7Transitions.photoSlideInFromLeading == PixoTiming(270, .linear, resource: 0x0dad_1858))
        #expect(Nano7Transitions.photoSlideOutToTrailing == PixoTiming(270, .linear, resource: 0x0dad_185d))
        #expect(Nano7Transitions.photoDissolveIn == PixoTiming(270, .linear, resource: 0x0dad_1869))
        #expect(Nano7Transitions.photoDissolveOut == PixoTiming(270, .linear, resource: 0x0dad_186a))
        #expect(Nano7Transitions.photoZoom == PixoTiming(300, .quadEaseOut, delayMS: 50, resource: 0x0dad_1896))
        #expect(Nano7Transitions.photoZoomToggle == NanoTiming(.easeOut, 0.25))
        #expect(Nano7Transitions.photoCube == NanoTiming(.easeInOut, 0.35))
        #expect(Nano7Transitions.photoPageFlip == NanoTiming(.easeInOut, 0.35))
        #expect(Nano7Transitions.photoOrigami == NanoTiming(.easeInOut, 0.35))
    }
}
