import NanoOnWatchCore
import SwiftUI

// Routes for Videos, Podcasts and Photos (one case per firmware screen) and the shared
// placeholder list. The screens themselves live in Nano7VideoScreens.swift, the Podcast
// screens and Nano7PhotosUI.swift (docs/NANO7-PHONE-SKIN.md「影片、Podcast、照片：基礎層」).
// Plug-in points: the route enums below (one case per firmware screen), the models
// (`ImportedVideoStore`, `AppleMusicVideoSource`, `PlayerVideoPlayer`, `PlayerPodcastModel`,
// `PlayerPodcastPlayer`, `PlayerPhotoLibrary`) and `PlayerPlayback`'s `.video`/`.podcast`
// sources. Keep the routes; replace the views.

// MARK: - Routes (firmware screens)

enum Nano7VideoRoute: Hashable {
    /// `MediaLists_Movies_Screen_WithTime`, `MediaLists_TVShows_Screen_WithEpisodeCount`, `MusicVideos_Artists`.
    case category(VideoKind)
    /// `MediaLists_TVSeasons`: a show's seasons.
    case show(String)
    /// `TVEpisodes_Plain`: one season's episodes (`number` nil = the unnumbered season).
    case season(show: String, number: Int?)
    /// `MusicVideos_Songs_WithAlbumAndArtwork`.
    case musicVideoArtist(String)
    /// Apple Music music videos of the device account (no firmware screen: the nano listed them under Music Videos).
    case appleMusic
    /// `NowPlaying_Video_Screen_Overlay` (landscape).
    case player
    /// `NowPlaying_Video_Screen_ChapterList`.
    case chapterList
}

enum Nano7PodcastRoute: Hashable {
    /// `MediaLists_PodcastEpisodes_Screen_Plain`.
    case episodes(String)
    /// `Touch_NowPlaying_Screen_Overlay_Podcasts`.
    case episodePlayer
}

enum Nano7PhotoRoute: Hashable {
    /// `Touch_Photo_Albums_Screen`: the albums with their photo counts.
    case albums
    /// `Touch_ThumbnailGrid_Screen`; nil album = All Photos.
    case grid(albumID: String?)
    /// `Touch_FullScreen_Screen_*`, with the slideshow.
    case photo(albumID: String?, index: Int)
}


// MARK: - Shared placeholder list

/// Title bar plus rows, or the firmware's No Content screen (`NoContent_Screen_*`).
struct Nano7PlaceholderList<Rows: View>: View {
    let title: String
    let playback: PlayerPlayback
    /// Empty-screen bitmap and text; nil shows the rows.
    let empty: (icon: Int, text: String)?
    @ViewBuilder let rows: () -> Rows
    var emptyAction: (() -> Void)?

    init(title: String, playback: PlayerPlayback, empty: (icon: Int, text: String)?, @ViewBuilder rows: @escaping () -> Rows,
         emptyAction: (() -> Void)? = nil) {
        self.title = title
        self.playback = playback
        self.empty = empty
        self.rows = rows
        self.emptyAction = emptyAction
    }

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: title, playback: playback)
            if let empty {
                Nano7NoMusic(height: nil, icon: empty.icon, title: empty.text)
                    .contentShape(.rect)
                    .onTapGesture { emptyAction?() }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(empty.text))
                    .accessibilityAddTraits(emptyAction != nil ? .isButton : [])
                    .accessibilityAction { emptyAction?() }
            } else {
                ScrollView { LazyVStack(spacing: 0) { rows() } }
            }
        }
        .background(Color.white)
    }
}
