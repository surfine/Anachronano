import Foundation

public enum WallpaperID: String, CaseIterable, Identifiable, Codable, Sendable {
    case black
    case brushedSlate
    case sakura
    case denim
    case greenTriangles
    case redTriangles
    case waterDroplets
    case zenGarden
    case carbon
    case darkLinen
    case purpleGrid
    case stone
    case pinkQuilt
    case redQuilt
    case blueDots
    case pinkDots
    case orangeDots
    case silverSolid
    case graphiteSolid
    case blueSolid
    case greenSolid
    case orangeSolid
    case pinkSolid
    case redSolid
    case mountains
    case blueWaves

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .black: "Black"
        case .brushedSlate: "Slate"
        case .sakura: "Sakura"
        case .denim: "Denim"
        case .greenTriangles: "Lime Mosaic"
        case .redTriangles: "Ruby Mosaic"
        case .waterDroplets: "Raindrops"
        case .zenGarden: "Zen"
        case .carbon: "Carbon"
        case .darkLinen: "Charcoal"
        case .purpleGrid: "Plum"
        case .stone: "Basalt"
        case .pinkQuilt: "Rose Quilt"
        case .redQuilt: "Crimson Quilt"
        case .blueDots: "Blue Dots"
        case .pinkDots: "Pink Dots"
        case .orangeDots: "Orange Dots"
        case .silverSolid: "Silver"
        case .graphiteSolid: "Graphite"
        case .blueSolid: "Blue"
        case .greenSolid: "Green"
        case .orangeSolid: "Orange"
        case .pinkSolid: "Pink"
        case .redSolid: "Red"
        case .mountains: "Mountains"
        case .blueWaves: "Waves"
        }
    }

    public var fullAsset: String {
        switch self {
        case .black: "n6_0438"
        case .brushedSlate: "n6_0439"
        case .sakura: "n6_0441"
        case .denim: "n6_0442"
        case .greenTriangles: "n6_0443"
        case .redTriangles: "n6_0444"
        case .waterDroplets: "n6_0445"
        case .zenGarden: "n6_0446"
        case .carbon: "n6_0447"
        case .darkLinen: "n6_0448"
        case .purpleGrid: "n6_0452"
        case .stone: "n6_0453"
        case .pinkQuilt: "n6_0455"
        case .redQuilt: "n6_0456"
        case .blueDots: "n6_0458"
        case .pinkDots: "n6_0459"
        case .orangeDots: "n6_0460"
        case .silverSolid: "n6_0477"
        case .graphiteSolid: "n6_0479"
        case .blueSolid: "n6_0482"
        case .greenSolid: "n6_0484"
        case .orangeSolid: "n6_0486"
        case .pinkSolid: "n6_0488"
        case .redSolid: "n6_0490"
        case .mountains: "n6_0492"
        case .blueWaves: "n6_0494"
        }
    }
}
