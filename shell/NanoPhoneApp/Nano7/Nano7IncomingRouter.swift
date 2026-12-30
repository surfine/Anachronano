import Foundation
import NanoOnWatchCore

// MARK: - Showing a screen

extension Nano7Router {
    /// Opens the nano screen a deep link names, the way a tap on the Home icon would.
    func show(_ link: PlayerDeepLink, playback: PlayerPlayback) {
        homeEditing = false
        sheet = nil
        switch link {
        case .home:
            goHome()
        case .nowPlaying:
            open(.music)
            if playback.musicNowPlaying != nil { musicStack = [.nowPlaying] }
        case .songs:
            open(.music)
            musicStack = [.category(.songs)]
        case .playlists:
            open(.music)
            musicStack = [.category(.playlists)]
        case .videos:
            open(.videos)
        case .photos:
            open(.photos)
        case .receivedPhotos:
            open(.photos)
            photoStack = [.grid(albumID: ReceivedPhotoLibrary.albumID)]
        case .podcasts:
            open(.podcasts)
        case let .podcast(feedID):
            open(.podcasts)
            podcastStack = [.episodes(feedID)]
        case .podcastNowPlaying:
            open(.podcasts)
            if playback.source == .podcast, playback.nowPlaying != nil { podcastStack = [.episodePlayer] }
        case .radio:
            open(.radio)
        case .fitness:
            open(.fitness)
        case .stopwatch:
            open(.clock)
            clockStack = [.stopwatch]
        case .timer:
            open(.clock)
            clockStack = [.stopwatch, .timer]
        }
    }
}

