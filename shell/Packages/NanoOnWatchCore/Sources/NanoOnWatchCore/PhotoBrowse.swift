import Foundation

// The nano 7 Photos app over the iPhone's photo library (PhotoKit lives in the app;
// this is the pure part). Menu: All Photos then the albums (user guide 2015 p.37,
// `TPhotosMenuTopLevelCntlr`); Settings › Photos: Time Per Slide, Repeat, Shuffle
// Photos (`PhotosSettings_Screen`, p.38). docs/NANO7-PHONE-SKIN.md
// 「影片、Podcast、照片：基礎層」.

/// What PhotoKit lets the app see.
public enum PhotoAccess: Equatable, Sendable {
    case notDetermined, denied, restricted
    /// The user picked some photos ("Limited Access"): only those exist for the app.
    case limited
    case full

    public var canRead: Bool { self == .limited || self == .full }
}

public struct PhotoAssetRef: Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var created: Date?
    public var pixelWidth: Int
    public var pixelHeight: Int

    public init(id: String, created: Date?, pixelWidth: Int, pixelHeight: Int) {
        self.id = id
        self.created = created
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

public struct PhotoAlbumRef: Equatable, Identifiable, Sendable {
    public enum Kind: Equatable, Sendable { case user, favourites, shared }
    public var id: String
    public var title: String
    public var kind: Kind
    /// Oldest first, only assets the app can read (limited access hides the rest).
    public var assetIDs: [String]

    public init(id: String, title: String, kind: Kind = .user, assetIDs: [String]) {
        self.id = id
        self.title = title
        self.kind = kind
        self.assetIDs = assetIDs
    }
}

/// The Photos menu rows.
public enum PhotoMenuRow: Equatable, Sendable {
    /// 0x0dad0ff9 "All Photos".
    case allPhotos(count: Int)
    case album(PhotoAlbumRef)
}

/// The top-level Photos menu (`TPhotosMenuTopLevelCntlr`).
public enum PhotoMenuTopRow: Equatable, Sendable {
    /// 0x0dad0ff9 "All Photos", count "%d Photos" / "1 Photo".
    case allPhotos(count: Int)
    /// 0x0dad0ffb "Photo Albums", count "%d Albums" / "1 Album".
    case photoAlbums(count: Int)
}

public enum PhotoMenu {
    public static let allPhotosKey: UInt32 = 0x0dad_0ff9
    /// 0x0dad0ffb "Photo Albums" (the top-level menu's second row).
    public static let albumsKey: UInt32 = 0x0dad_0ffb
    /// "%d Photos" / "1 Photo".
    public static let photosCountKey: UInt32 = 0x0dad_1001
    public static let onePhotoKey: UInt32 = 0x0dad_1002
    /// "%d Albums" / "1 Album" (0x0dad0c88 / 0x0dad0c89).
    public static let albumsCountKey: UInt32 = 0x0dad_0c88
    public static let oneAlbumKey: UInt32 = 0x0dad_0c89

    /// The top-level Photos menu: All Photos then Photo Albums, each with its count
    /// (`TPhotosMenuTopLevelCntlr`). Empty with no photos (the screen shows "No Photos",
    /// `NoContent_Screen_NoPhotos`, `n7_1187`, 0x0dad0cc9).
    public static func topRows(allPhotos: [PhotoAssetRef], albums: [PhotoAlbumRef]) -> [PhotoMenuTopRow] {
        guard !allPhotos.isEmpty else { return [] }
        return [.allPhotos(count: allPhotos.count), .photoAlbums(count: Self.albums(albums).count)]
    }

    /// All Photos first, then Favourites, then the user's albums by title; empty
    /// albums (or ones limited access empties) are left out. No photos: no rows.
    public static func rows(allPhotos: [PhotoAssetRef], albums: [PhotoAlbumRef]) -> [PhotoMenuRow] {
        guard !allPhotos.isEmpty else { return [] }
        return [.allPhotos(count: allPhotos.count)] + Self.albums(albums).map(PhotoMenuRow.album)
    }

    /// The albums shown in Photos and Photo Albums: non-empty, Favourites first, then
    /// by title (`LibrarySort.precedes`).
    public static func albums(_ albums: [PhotoAlbumRef]) -> [PhotoAlbumRef] {
        let visible = albums.filter { !$0.assetIDs.isEmpty }
        let favourites = visible.filter { $0.kind == .favourites }
        let others = visible.filter { $0.kind != .favourites }.sorted { LibrarySort.precedes($0.title, $1.title) }
        return favourites + others
    }

    /// The firmware string key for a count: "1 Photo" or "%d Photos".
    public static func photoCountKey(for count: Int) -> UInt32 { count == 1 ? onePhotoKey : photosCountKey }
    /// "1 Album" or "%d Albums".
    public static func albumCountKey(for count: Int) -> UInt32 { count == 1 ? oneAlbumKey : albumsCountKey }

    /// Oldest first, as the nano's All Photos (dates missing go last, then by ID).
    public static func allPhotosOrder(_ photos: [PhotoAssetRef]) -> [PhotoAssetRef] {
        photos.sorted { a, b in
            switch (a.created, b.created) {
            case let (x?, y?) where x != y: x < y
            case (_?, nil): true
            case (nil, _?): false
            default: a.id < b.id
            }
        }
    }
}

// MARK: - Slideshow

/// Settings › Photos › Transitions (0x0dad100e; `TPhotosSettingsCntlr_Transitions`
/// exists in the firmware, so the row is shown). Labels are the firmware strings
/// 0x0dad1017–1021 in string-table order; the submenu resource itself was not decoded.
public enum SlideshowTransition: String, CaseIterable, Codable, Sendable {
    case none, random, dissolve, slide, push, fadeToBlack, zoom, cube, pageFlip, origami

    public var titleKey: UInt32 {
        switch self {
        case .none: 0x0dad_1017
        case .random: 0x0dad_1018
        case .dissolve: 0x0dad_1019
        case .slide: 0x0dad_101a
        case .push: 0x0dad_101b
        case .fadeToBlack: 0x0dad_101c
        case .zoom: 0x0dad_101d
        case .cube: 0x0dad_101e
        case .pageFlip: 0x0dad_101f
        case .origami: 0x0dad_1021
        }
    }

    public var englishTitle: String {
        switch self {
        case .none: "None"
        case .random: "Random"
        case .dissolve: "Dissolve"
        case .slide: "Slide"
        case .push: "Push"
        case .fadeToBlack: "Fade To Black"
        case .zoom: "Zoom"
        case .cube: "Cube"
        case .pageFlip: "Page Flip"
        case .origami: "Origami"
        }
    }

    /// What Random picks from: every concrete transition except None.
    public static let randomChoices: [SlideshowTransition] = [
        .dissolve, .slide, .push, .fadeToBlack, .zoom, .cube, .pageFlip, .origami,
    ]

    /// Random resolves to one of `randomChoices`; everything else is itself.
    public static func resolve<G: RandomNumberGenerator>(_ transition: SlideshowTransition, using g: inout G) -> SlideshowTransition {
        guard transition == .random else { return transition }
        return randomChoices[Int.random(in: 0..<randomChoices.count, using: &g)]
    }

    public static func resolve(_ transition: SlideshowTransition) -> SlideshowTransition {
        var g = SystemRandomNumberGenerator()
        return resolve(transition, using: &g)
    }
}

public struct SlideshowSettings: Codable, Equatable, Sendable {
    /// Time Per Slide options (0x0dad1012–1016).
    public static let timeOptions: [TimeInterval] = [2, 3, 5, 10, 20]
    public static let timeKeys: [UInt32] = [0x0dad_1012, 0x0dad_1013, 0x0dad_1014, 0x0dad_1015, 0x0dad_1016]

    /// Defaults are not in the firmware strings; 3 s, Repeat off, Shuffle off and
    /// Dissolve are inferred from iPod photo slideshows of the period.
    public var timePerSlide: TimeInterval = 3
    public var repeats = false
    public var shuffle = false
    public var transition: SlideshowTransition = .dissolve

    public init(timePerSlide: TimeInterval = 3, repeats: Bool = false, shuffle: Bool = false,
                transition: SlideshowTransition = .dissolve) {
        self.timePerSlide = Self.timeOptions.contains(timePerSlide) ? timePerSlide : 3
        self.repeats = repeats
        self.shuffle = shuffle
        self.transition = transition
    }
}

/// The order a slideshow shows an album in. It starts at the photo on screen (p.38:
/// ▶ in the photo controls); with Shuffle the rest follow in a random order; with
/// Repeat it goes round again (a new shuffle each round), else it ends.
public struct SlideshowPlan: Equatable, Sendable {
    public private(set) var order: [Int]
    public private(set) var position = 0
    public let settings: SlideshowSettings
    public let count: Int

    public init<G: RandomNumberGenerator>(count: Int, startAt start: Int, settings: SlideshowSettings, using g: inout G) {
        self.count = count
        self.settings = settings
        let s = count > 0 ? min(max(0, start), count - 1) : 0
        order = Self.round(count: count, first: s, shuffle: settings.shuffle, using: &g)
    }

    public init(count: Int, startAt start: Int, settings: SlideshowSettings) {
        var g = SystemRandomNumberGenerator()
        self.init(count: count, startAt: start, settings: settings, using: &g)
    }

    static func round<G: RandomNumberGenerator>(count: Int, first: Int, shuffle: Bool, using g: inout G) -> [Int] {
        guard count > 0 else { return [] }
        if shuffle {
            return [first] + (0..<count).filter { $0 != first }.shuffled(using: &g)
        }
        // In order from the photo on screen to the end of the album; a repeat starts at the top.
        return Array(first..<count)
    }

    public var current: Int? { order.indices.contains(position) ? order[position] : nil }

    /// The photo after the current one; nil ends the slideshow.
    public mutating func advance<G: RandomNumberGenerator>(using g: inout G) -> Int? {
        if position + 1 < order.count {
            position += 1
            return current
        }
        guard settings.repeats, count > 0 else { return nil }
        if settings.shuffle {
            // Avoid showing the same photo twice in a row across rounds.
            var next = Array(0..<count).shuffled(using: &g)
            if count > 1, next.first == current { next.swapAt(0, 1) }
            order = next
        } else {
            order = Array(0..<count)
        }
        position = 0
        return current
    }

    public mutating func advance() -> Int? {
        var g = SystemRandomNumberGenerator()
        return advance(using: &g)
    }

    /// Swipe right during a slideshow: one photo back (p.38); stays at the first.
    public mutating func back() -> Int? {
        if position > 0 { position -= 1 }
        return current
    }
}

// MARK: - Image sizes

/// Pixel sizes to ask PhotoKit for, from the canvas (240x432 units) and how many
/// screen pixels a canvas unit takes (display scale x the body's canvas scale).
public enum PhotoImageSizing {
    /// Thumbnail grid: four 60-unit square cells a row on the 240 canvas. Firmware:
    /// the `Touch_ThumbnailGrid_Screen_Default` view (0x0dad165f) has four `gami`
    /// (byte-reversed "imag") image subviews, one per column; 240 / 4 = 60. The manual
    /// has no grid figure (p.37 shows the full-screen photo); its bars are measured in
    /// `PhotoViewerLayout`.
    public static let gridColumns = 4
    public static var gridCell: Double { PlayerPhoneCanvas.canvasWidth / Double(gridColumns) }

    /// A square fill for a grid cell.
    public static func thumbnail(pixelsPerUnit: Double) -> (width: Int, height: Int) {
        let side = Int((gridCell * max(1, pixelsPerUnit)).rounded(.up))
        return (side, side)
    }

    /// Fits the photo in the canvas (portrait 240x432 or, turned, 432x240), never larger
    /// than the photo. Double-tap zoom asks again at `zoom`.
    public static func fullScreen(photoWidth w: Int, photoHeight h: Int, pixelsPerUnit: Double,
                                  landscape: Bool, zoom: Double = 1) -> (width: Int, height: Int) {
        guard w > 0, h > 0 else { return (0, 0) }
        let boxW = (landscape ? PlayerPhoneCanvas.originalHeight : PlayerPhoneCanvas.canvasWidth) * max(1, pixelsPerUnit) * max(1, zoom)
        let boxH = (landscape ? PlayerPhoneCanvas.canvasWidth : PlayerPhoneCanvas.originalHeight) * max(1, pixelsPerUnit) * max(1, zoom)
        let s = min(1, min(boxW / Double(w), boxH / Double(h)))
        return (max(1, Int((Double(w) * s).rounded())), max(1, Int((Double(h) * s).rounded())))
    }

    /// Bytes a decoded image takes (RGBA), for an `NSCache` cost.
    public static func cost(width: Int, height: Int) -> Int { width * height * 4 }

    /// Cache budget: about 40 full-screen images at 3x on the 1:1 canvas.
    public static func cacheBudget(pixelsPerUnit: Double) -> Int {
        let full = fullScreen(photoWidth: 4032, photoHeight: 3024, pixelsPerUnit: pixelsPerUnit, landscape: true)
        return 40 * cost(width: full.width, height: full.height)
    }
}

// MARK: - Full-screen photo layout

/// Measurements of the full-screen photo screen, from the user guide figure (MA1624
/// p.37, cropped and scaled to 240×432): the top overlay is rows 0…46 (47 px), the
/// bottom bar rows 382…431 (50 px). The grid button is 34×34 at (10, 4) with the
/// 30×30 bitmap `n7_1471` inside; "12∕19" is 15 pt Helvetica bold white with its
/// digits 18…27. The bottom controls are the 73×73 bitmaps `n7_1473` (←),
/// `n7_1475` (▶) and `n7_1474` (→), their ink centred at x 26, 120 and 214 and
/// y 407 (the last bar's middle).
public enum PhotoViewerLayout {
    public static let topBarHeight: Double = 47
    public static let bottomBarHeight: Double = 50
    public static let bottomBarTop: Double = PlayerPhoneCanvas.originalHeight - bottomBarHeight
    public static let gridButtonSize: Double = 34
    public static let gridButtonOrigin = (x: 10.0, y: 4.0)
    public static let counterCenterX: Double = 120
    public static let counterCapTop: Double = 18
    public static let counterFontSize: Double = 15
    public static let previousCenterX: Double = 26
    public static let playCenterX: Double = 120
    public static let nextCenterX: Double = 214
    public static let controlsCenterY: Double = 407
    public static let controlBitmapSize: Double = 73
}

// MARK: - Zoom, pan and swipes

/// Pinch zoom and pan of the full-screen photo. Scale 1…5; a double tap toggles 2.5×
/// (the guide gives no factor; inferred). `offsetX` / `offsetY` are the photo's
/// displacement from the screen centre in canvas units.
public struct PhotoZoom: Equatable, Sendable {
    public static let minScale = 1.0
    public static let maxScale = 5.0
    public static let doubleTapScale = 2.5

    public var scale: Double
    public var offsetX: Double
    public var offsetY: Double

    public init(scale: Double = 1, offsetX: Double = 0, offsetY: Double = 0) {
        self.scale = scale
        self.offsetX = offsetX
        self.offsetY = offsetY
    }

    public var isZoomed: Bool { scale > Self.minScale + 0.0001 }

    /// The largest pan offsets for a photo fitted at `contentWidth` ×
    /// `contentHeight` into the canvas.
    public static func limits(scale: Double, contentWidth: Double, contentHeight: Double,
                              canvasWidth: Double, canvasHeight: Double) -> (x: Double, y: Double) {
        (max(0, (contentWidth * scale - canvasWidth) / 2), max(0, (contentHeight * scale - canvasHeight) / 2))
    }

    public mutating func clamp(contentWidth: Double, contentHeight: Double, canvasWidth: Double, canvasHeight: Double) {
        let l = Self.limits(scale: scale, contentWidth: contentWidth, contentHeight: contentHeight,
                            canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        offsetX = min(max(offsetX, -l.x), l.x)
        offsetY = min(max(offsetY, -l.y), l.y)
    }

    /// Moves the photo by (dx, dy) as far as its edges allow and returns the part of
    /// the movement that had no room: the finger pushing past an edge. Past the left
    /// edge (positive overflow x) a zoomed photo switches to the previous photo, past
    /// the right edge (negative overflow x) to the next (user guide p.9–10, p.37–38).
    @discardableResult
    public mutating func pan(dx: Double, dy: Double, contentWidth: Double, contentHeight: Double,
                             canvasWidth: Double, canvasHeight: Double) -> (x: Double, y: Double) {
        let l = Self.limits(scale: scale, contentWidth: contentWidth, contentHeight: contentHeight,
                            canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        let wantX = offsetX + dx
        let wantY = offsetY + dy
        offsetX = min(max(wantX, -l.x), l.x)
        offsetY = min(max(wantY, -l.y), l.y)
        return (wantX - offsetX, wantY - offsetY)
    }

    /// Pinch: a new scale, clamped to 1…5; at 1× the offsets are cleared.
    public mutating func setScale(_ new: Double, contentWidth: Double, contentHeight: Double,
                                  canvasWidth: Double, canvasHeight: Double) {
        scale = min(max(new, Self.minScale), Self.maxScale)
        if scale <= Self.minScale + 0.0001 {
            scale = Self.minScale
            offsetX = 0
            offsetY = 0
        } else {
            clamp(contentWidth: contentWidth, contentHeight: contentHeight, canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        }
    }

    /// Double tap at a canvas point: zoom to 2.5× keeping that point under the finger,
    /// or back to 1×. Returns true when it zoomed in.
    @discardableResult
    public mutating func toggleDoubleTap(atX x: Double, y: Double, contentWidth: Double, contentHeight: Double,
                                         canvasWidth: Double, canvasHeight: Double) -> Bool {
        guard !isZoomed else {
            scale = Self.minScale
            offsetX = 0
            offsetY = 0
            return false
        }
        let ns = Self.doubleTapScale
        let cx = x - canvasWidth / 2
        let cy = y - canvasHeight / 2
        let contentX = (cx - offsetX) / scale
        let contentY = (cy - offsetY) / scale
        offsetX = cx - contentX * ns
        offsetY = cy - contentY * ns
        scale = ns
        clamp(contentWidth: contentWidth, contentHeight: contentHeight, canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        return true
    }

    public mutating func reset() {
        scale = Self.minScale
        offsetX = 0
        offsetY = 0
    }
}

public enum PhotoSwipeDirection: Equatable, Sendable {
    case previous, next
}

/// Photo-to-photo swipes (user guide p.37–38: swipe left/right for the next/previous
/// photo; when zoomed the swipe pans the photo first, then changes photo at its edge).
public enum PhotoSwipe {
    /// Distance a swipe must cover on the 240-wide canvas (or how far iOS predicts it
    /// will go) to change photo. Inferred: 40 px, a sixth of the canvas.
    public static let threshold: Double = 40
    /// Predicted distance (a flick) that counts even when the finger stops short.
    public static let flickThreshold: Double = 60
    /// Overflow past a zoomed photo's edge that changes photo.
    public static let edgeThreshold: Double = 40

    public static func direction(dx: Double, predictedDX: Double) -> PhotoSwipeDirection? {
        let d: Double
        if abs(dx) >= threshold {
            d = dx
        } else if abs(predictedDX) >= flickThreshold {
            d = predictedDX
        } else {
            return nil
        }
        return d < 0 ? .next : .previous
    }

    public static func edgeSwitch(overflowX: Double) -> PhotoSwipeDirection? {
        guard abs(overflowX) >= edgeThreshold else { return nil }
        return overflowX < 0 ? .next : .previous
    }
}
