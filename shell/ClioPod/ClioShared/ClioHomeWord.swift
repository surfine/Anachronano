import Foundation

/// The words on the ClioPod home screen: every entry point in the app.
enum ClioHomeWord: String, CaseIterable, Identifiable {
    case radio, music, podcasts, audiobooks, videos, photos, memos, clock, fitness, settings

    var id: String { rawValue }
    var title: String {
        switch self {
        case .radio: String(localized: "radio")
        case .music: String(localized: "music")
        case .podcasts: String(localized: "podcasts")
        case .audiobooks: String(localized: "audiobooks")
        case .videos: String(localized: "videos")
        case .photos: String(localized: "photos")
        case .memos: String(localized: "memos")
        case .clock: String(localized: "clock")
        case .fitness: String(localized: "fitness")
        case .settings: String(localized: "settings")
        }
    }
    var route: ClioRoute {
        switch self {
        case .radio: .radio
        case .music: .library
        case .podcasts: .podcasts
        case .audiobooks: .audiobooks
        case .videos: .videos
        case .photos: .photos
        case .memos: .memos
        case .clock: .clock
        case .fitness: .fitness
        case .settings: .settings
        }
    }
    var matchedID: String { "clio-word-\(rawValue)" }
}

