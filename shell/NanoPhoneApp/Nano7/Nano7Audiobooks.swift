import NanoOnWatchCore
import SwiftUI

// Audiobooks (Home icon `n7_328`, and a row of the Music menu). The OS has
// `MediaList_MediaBrowser_Audiobooks_Screen`, `MediaLists_AudiobookTracks_Screen` for a
// book in several files and `MediaLists_AudiobookChapters_Screen`; playing shares the
// podcast overlay. The books are the ones imported on the iPhone (`AudiobookShelf`).

struct Nano7AudiobooksApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let model: PlayerPodcastModel
    let canvasHeight: Double

    var body: some View {
        Nano7Stack(router: router, stack: router.bookStack, canvasHeight: canvasHeight) {
            Nano7AudiobookListScreen(playback: playback, model: model, open: { router.pushBook(.episodes($0)) },
                                     openPlayer: { router.pushBook(.episodePlayer) })
        } screen: { route in
            switch route {
            case let .episodes(id):
                Nano7PodcastEpisodesScreen(playback: playback, model: model, subscriptionID: id) { router.pushBook(.episodePlayer) }
            case .episodePlayer:
                Nano7PodcastNowPlayingScreen(playback: playback, canvasHeight: canvasHeight)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.white)
    }
}

/// `MediaLists_Audiobooks_Screen_WithAuthorName`: cover, title, author.
struct Nano7AudiobookListScreen: View {
    let playback: PlayerPlayback
    let model: PlayerPodcastModel
    let open: (String) -> Void
    let openPlayer: () -> Void

    var body: some View {
        let a = Nano7Assets.shared
        VStack(spacing: 0) {
            Nano7TitleBar(title: a.string(0x0dad_0ad1, "Audiobooks"), playback: playback)
            if model.library.books.isEmpty {
                Nano7NoMusic(height: nil, icon: 1185, title: a.string(0x0dad_0cc6, "No Audiobooks"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(model.library.books) { book in
                            Nano7AudiobookRow(book: book) {
                                // A book in one file plays; one in several shows them.
                                if book.episodes.count == 1, let whole = book.episodes.first {
                                    if playback.podcast.episode?.id != whole.id || playback.source != .podcast {
                                        playback.playPodcast(whole, in: book.id)
                                    }
                                    openPlayer()
                                } else {
                                    open(book.id)
                                }
                            }
                        }
                    }
                }
            }
        }
        .background(Color.white)
    }
}

private struct Nano7AudiobookRow: View {
    let book: PodcastSubscription
    let action: () -> Void
    @Environment(Nano7Router.self) private var router

    var body: some View {
        Button { router.tapRow(action) } label: { EmptyView() }
            .buttonStyle(Style(book: book))
            .accessibilityLabel(book.title)
            .accessibilityValue(book.author)
    }

    /// The show row's measurements (guide p. 20) with the author in place of the count.
    private struct Style: ButtonStyle {
        let book: PodcastSubscription
        @Environment(\.nano7SwipeActive) private var swiping

        func makeBody(configuration: Configuration) -> some View {
            let on = Nano7TapGate.showsSelection(isPressed: configuration.isPressed, swiping: swiping)
            ZStack(alignment: .topLeading) {
                if on { Nano7SelectionFill().frame(height: 59).offset(y: -1) } else { Color.white }
                AsyncImage(url: book.artworkURL) { $0.resizable().scaledToFill() } placeholder: { N7Image(index: 1175) }
                    .frame(width: 57, height: 57)
                    .clipped()
                Nano7MarqueeText(text: book.title, bold: true, size: 20, color: on ? .white : .black, width: 142, trigger: 0, clips: true)
                    .offset(x: 67, y: 9 + Nano7TextMetrics.capTopToBoxTop(size: 20))
                Nano7MarqueeText(text: book.author, bold: false, size: 17, color: on ? .white : Color(white: 0.5), width: 142, trigger: 0, clips: true)
                    .offset(x: 67, y: 33.5 + Nano7TextMetrics.capTopToBoxTop(size: 17))
                N7Image(index: on ? 4 : 3).offset(x: 221, y: 22)
                if !on {
                    Rectangle().fill(Color(white: PlayerListMetrics.separatorGray)).frame(width: 240, height: 1).offset(y: 57)
                }
            }
            .frame(width: 240, height: 58, alignment: .topLeading)
            .contentShape(.rect)
        }
    }
}

/// The chapters behind Now Playing: the track list's rows, a tap goes to the chapter.
struct Nano7ChapterListBack: View {
    let podcast: PlayerPodcastPlayer
    let height: Double
    let listHeight: Double

    var body: some View {
        let chapters = podcast.chapters
        let current = PodcastTransport.chapterIndex(at: podcast.elapsed, in: chapters)
        let playing = podcast.nowPlaying?.isPlaying == true
        ZStack(alignment: .topLeading) {
            N7Image(index: 1378, width: 240, height: max(345, height))
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 17)
                    ForEach(Array(chapters.enumerated()), id: \.offset) { i, c in
                        Button { podcast.seek(to: c.start) } label: { row(c, i, current: i == current, playing: playing) }
                            .buttonStyle(.plain)
                    }
                }
            }
            .frame(width: 240, height: max(0, listHeight))
        }
        .frame(width: 240, height: max(0, height), alignment: .topLeading)
        .clipped()
    }

    private func row(_ c: PodcastChapter, _ i: Int, current: Bool, playing: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 6) {
                Group {
                    if current {
                        N7Image(index: playing ? 1232 : 1231, width: 14, height: 18)
                    } else {
                        Text("\(i + 1)").nano7Text(bold: true, size: 13, color: Color(white: 0.6))
                    }
                }
                .frame(width: 24, alignment: .trailing)
                Text(c.title).nano7Text(bold: true, size: 14, color: .white).lineLimit(1)
                Spacer(minLength: 4)
                Text(PlayerTrackTime.elapsed(c.start)).nano7Text(bold: true, size: 13, color: Color(white: 0.6))
            }
            .padding(.trailing, 10)
            .frame(width: 240, height: 37)
            N7Image(index: 1379, width: 240, height: 2).offset(y: 35)
        }
        .frame(width: 240, height: 37)
        .contentShape(.rect)
    }
}

extension PlayerPlayback {
    /// What the podcast player holds is a book.
    var playsBook: Bool {
        source == .podcast && podcast.subscriptionID.flatMap { podcast.model.library.subscription($0) }?.isBook == true
    }
}
