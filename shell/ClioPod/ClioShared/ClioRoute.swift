import Foundation

enum ClioRoute: String, CaseIterable, Identifiable {
    case home, radio, library, podcasts, audiobooks, videos, photos, memos, clock, fitness, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .home: "cliopod"
        case .library: String(localized: "music")
        case .radio: String(localized: "radio")
        case .podcasts: String(localized: "podcasts")
        case .audiobooks: String(localized: "audiobooks")
        case .videos: String(localized: "videos")
        case .clock: String(localized: "clock")
        case .fitness: String(localized: "fitness")
        case .photos: String(localized: "photos")
        case .memos: String(localized: "memos")
        case .settings: String(localized: "settings")
        }
    }
    /// The big stack word used on the home screen and for matchedGeometryEffect.
    var wordID: String {
        switch self {
        case .home: "home"
        case .library: "music"
        default: rawValue
        }
    }
}

