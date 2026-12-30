import NanoOnWatchCore
import Observation
import SwiftUI

// Genius, Genius Mixes, Genres, Composers, Compilations and the Now Playing track list
// (docs/NANO7-PHONE-SKIN.md, "Music 補齊"). The data rules live in Core
// `PlayerMusicBrowse`, `PlayerGenius`, `PlayerGeniusMix`.

private func s(_ key: UInt32, _ en: String) -> String { Nano7Assets.shared.string(key, en) }

// MARK: - Saved Genius playlists

/// Saved Genius playlists (guide p.23 "Tap Save"), kept on this iPhone only.
@MainActor
@Observable
final class Nano7GeniusStore {
    static let shared = Nano7GeniusStore()
    private static let key = "nano7.music.savedGenius"
    private(set) var saved: [PlayerSavedGenius] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let list = try? JSONDecoder().decode([PlayerSavedGenius].self, from: data) {
            saved = list
        }
    }

    func save(seed: MusicEntry, songs: [MusicEntry]) -> PlayerSavedGenius {
        let new = PlayerSavedGenius(seed: seed, songs: songs)
        saved = PlayerSavedGenius.saving(new, into: saved)
        persist()
        return new
    }

    func delete(id: String) {
        saved.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: Self.key) }
    }
}

// MARK: - Shared pieces

/// A bar button label (white bold 14, dark shadow), as the radio's Edit / Refresh.
private func barLabel(_ text: String) -> some View {
    Text(text).nano7Text(bold: true, size: 14, color: .white, shadow: Color(white: 0, opacity: 0.45)).lineLimit(1)
}

/// A message screen over the light background: firmware picture, bold title, grey text,
/// optional bar button. Used for `Genius_Error_Screen_*` and the Genius Mixes intro; the
/// spacing is inferred (no capture of these screens), matching the radio's empty lists.
struct Nano7MessageScreen: View {
    let icon: Int
    let title: String
    var message: String?
    var button: (label: String, action: () -> Void)?

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                LinearGradient(colors: [.white, Color(white: 212.0 / 255.0)], startPoint: .top, endPoint: .bottom)
                VStack(spacing: 10) {
                    N7Image(index: icon)
                    Text(title)
                        .nano7Text(bold: true, size: 17, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                    if let message {
                        Text(message)
                            .nano7Text(bold: false, size: 14, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                            .multilineTextAlignment(.center)
                            .frame(width: 210)
                    }
                    if let button {
                        Button(action: button.action) { barLabel(button.label) }
                            .buttonStyle(Nano7BarButtonStyle())
                            .padding(.top, 6)
                    }
                }
                .frame(width: 240)
                .offset(y: max(8, geo.size.height / 2 - 150))
            }
            .frame(width: 240, height: geo.size.height)
        }
    }
}

/// The Genius "daisy" while a playlist is made (`Touch_NowPlaying_Screen_Overlay_GeniusDaisy`,
/// `Genius_Loading_Screen`): the firmware's translucent box `n7_1228` with a white spinner
/// (the spinner is the system one: no daisy bitmap was found).
struct Nano7GeniusLoading: View {
    /// Optional progress line under the spinner (e.g. "2/5" during a batch import).
    var detail: String? = nil
    var label = "Genius"
    var body: some View {
        ZStack {
            N7Image(index: 1228)
            if let detail {
                VStack(spacing: 2) {
                    ProgressView().progressViewStyle(.circular).tint(.white).controlSize(.large)
                    Text(detail)
                        .nano7Text(bold: true, size: 13, color: .white)
                        .lineLimit(1)
                }
            } else {
                ProgressView().progressViewStyle(.circular).tint(.white).controlSize(.large)
            }
        }
        .accessibilityLabel(label)
    }
}

// MARK: - Genius playlist

/// `MediaLists_GeniusPlaylist_Screen`: the seed first, then the similar songs. A bar above
/// the list has Refresh and Save (a saved one: Refresh and Delete). Tapping a song plays
/// the playlist from it.
struct Nano7GeniusPlaylistScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    @State var seed: MusicEntry
    @State var outcome: PlayerGenius.Outcome?
    /// Set when showing a saved playlist.
    @State var savedID: String?
    @State private var variation: UInt64 = 0
    @State private var loading = false
    @State private var store = Nano7GeniusStore.shared

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: savedID == nil ? s(Nano7StringKey.geniusPlaylist, "Genius Playlist") : seed.title,
                          playback: playback)
            ZStack {
                switch outcome {
                case let .playlist(songs)?:
                    list(songs)
                case .unavailableForSong?:
                    Nano7MessageScreen(icon: 1198, title: s(Nano7StringKey.geniusUnavailable, "Genius Unavailable"),
                                       message: s(Nano7StringKey.geniusUnavailableForSong, "Genius is unavailable for the selected song"),
                                       button: (s(Nano7StringKey.tryAnotherSong, "Try Another Song"), { router.push(.geniusSeedPicker) }))
                case .unavailable?:
                    // The firmware's line under it says to turn Genius on in iTunes; not true here, so left out.
                    Nano7MessageScreen(icon: 1198, title: s(Nano7StringKey.geniusUnavailable, "Genius Unavailable"))
                case nil:
                    Color.white
                }
                if loading || outcome == nil { Nano7GeniusLoading() }
            }
        }
        .task {
            if outcome == nil { await make() }
        }
    }

    private func make() async {
        loading = true
        let r = await PlayerMusicLibrary.genius(seed: seed, accounts: accounts, variation: variation)
        seed = r.seed
        outcome = r.outcome
        loading = false
    }

    private func list(_ songs: [MusicEntry]) -> some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                toolbar(songs)
                ForEach(Array(songs.enumerated()), id: \.offset) { i, e in
                    Nano7Row(icon: nil, title: e.title,
                             subtitle: e.artist.isEmpty ? s(Nano7StringKey.unknownArtist, "Unknown Artist") : e.artist,
                             chevron: false) {
                        playback.play(songs, startAt: i)
                        router.push(.nowPlaying)
                    }
                }
            }
        }
    }

    /// Refresh (0x0dad0caf) on the left; Save (0x0dad0cb9) or, for a saved playlist,
    /// Delete (0x0dad0cba) on the right. Bar `n7_0179` as the radio's lists (inferred).
    private func toolbar(_ songs: [MusicEntry]) -> some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 179, width: 240, height: 48)
            HStack(spacing: 0) {
                // Firmware bar buttons (`n7_0148`, Save `n7_0150`), 90 wide as the radio's
                // Refresh (guide p.30); the Genius playlist bar itself has no figure (inferred).
                Nano7BitmapButton(title: s(Nano7StringKey.refresh, "Refresh"), width: 90) {
                    variation &+= 1
                    Task {
                        await make()
                        // Guide p.23: a refreshed saved playlist replaces the old one.
                        if savedID != nil, case let .playlist(new)? = outcome {
                            savedID = store.save(seed: seed, songs: new).id
                        }
                    }
                }
                Spacer()
                if let id = savedID {
                    Nano7BitmapButton(title: s(0x0dad_0cba, "Delete"), width: 90) {
                        store.delete(id: id)
                        router.back()
                    }
                } else {
                    Nano7BitmapButton(title: s(Nano7StringKey.save, "Save"), look: .done, width: 90) {
                        savedID = store.save(seed: seed, songs: songs).id
                    }
                }
            }
            .frame(width: 230)
            .offset(x: 5, y: 6)
        }
        .frame(width: 240, height: 48, alignment: .topLeading)
    }
}

// MARK: - Genius Mixes

/// `MediaLists_GeniusMixes_Screen`: one page per mix, swipe left or right; dots at the
/// bottom count the mixes; ▶ (`n7_1225`) over the 2×2 artwork plays the mix in a new
/// random order (guide p.23). Page layout is inferred from the OS layout names
/// (`NameText`, `ArtistsText`, `AlbumArt_UL/UR/LL/LR`).
struct Nano7GeniusMixesScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    let canvasHeight: Double
    @State private var mixes: [PlayerGeniusMix]?
    @State private var page: Int? = 0

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: s(0x0dad_0ad2, "Genius Mixes"), playback: playback)
            if let mixes {
                if mixes.isEmpty {
                    Nano7MessageScreen(icon: 1198, title: s(Nano7StringKey.geniusMixesUnavailable, "Genius Mixes Unavailable"))
                } else {
                    pages(mixes)
                }
            } else {
                // Computing the mixes in the background: the nano loading box over
                // the dark Genius Mixes backdrop (ticket H).
                ZStack {
                    Color.black
                    Nano7GeniusLoading(label: "Genius")
                }
            }
        }
        .task { accounts.library.activate() }
        .task(id: accounts.library.generation) {
            let value = await accounts.library.mixes()
            if !Task.isCancelled { mixes = value }
        }
        .task(id: accounts.current.revision) {
            let value = await accounts.library.mixes()
            if !Task.isCancelled { mixes = value }
        }
    }

    private func pages(_ mixes: [PlayerGeniusMix]) -> some View {
        ZStack(alignment: .bottom) {
            N7Image(index: 1378, width: 240, height: canvasHeight - PlayerListMetrics.titleBarHeight)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(Array(mixes.enumerated()), id: \.element.id) { i, m in
                        mixPage(m).frame(width: 240).id(i)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $page)
            .scrollIndicators(.hidden)
            // Guide: "the dots at the bottom of the screen show how many Genius Mixes".
            HStack(spacing: 8) {
                ForEach(mixes.indices, id: \.self) { i in
                    N7Image(index: i == (page ?? 0) ? 1302 : 1303)
                }
            }
            .padding(.bottom, 12)
        }
    }

    private func mixPage(_ m: PlayerGeniusMix) -> some View {
        VStack(spacing: 6) {
            ZStack {
                let tiles = m.artworkSongs
                Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                    GridRow { tile(tiles[safe: 0]); tile(tiles[safe: 1]) }
                    GridRow { tile(tiles[safe: 2]); tile(tiles[safe: 3]) }
                }
                Button {
                    playback.playShuffled(m.songs)
                    router.push(.nowPlaying)
                } label: { N7Image(index: 1225) }
                    .buttonStyle(Nano7IconPressStyle())
                    .accessibilityLabel(s(0x0dad_0cbf, "Double-tap to play this Genius Mix"))
            }
            .frame(width: 200, height: 200)
            .padding(.top, 12)
            Text(m.name)
                .nano7Text(bold: true, size: 16, color: .white, shadow: .black)
                .lineLimit(1)
            Text(s(Nano7StringKey.basedOnMusicBy, "Based on music by:"))
                .nano7Text(bold: false, size: 13, color: Color(white: 0.7))
            Text(PlayerGeniusMix.artistLine(m.artists, separator: s(Nano7StringKey.listSeparator, ", "),
                                           others: s(Nano7StringKey.andOthers, " & others")))
                .nano7Text(bold: false, size: 13, color: Color(white: 0.7))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(width: 220)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func tile(_ e: MusicEntry?) -> some View {
        // Fetched on demand and cached (ticket H).
        Nano7ArtworkImage(url: e?.artworkURL(side: 200)) {
            N7Image(index: 1262, width: 100, height: 100)
        }
        .frame(width: 100, height: 100)
        .clipped()
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

// MARK: - Genres, Composers, Compilations

/// The Genres, Composers and Compilations lists, read from the background index
/// (ticket H): rows are LazyVStack entries carrying only the group's title and
/// subtitle; a group's songs are resolved when it opens; the A–Z index uses the
/// precomputed sections (O(1) jump per letter). An empty library shows No Music;
/// no compilations shows "No Compilations" with n7_1191
/// (NoContent_Screen_NoCompilations).
struct Nano7BrowseCategory: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    let category: Nano7MusicCategory
    @State private var scroll = ScrollPosition(edge: .top)
    @State private var indexLetter: String?

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: s(category.titleKey, category.englishTitle), playback: playback)
                .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
            let library = accounts.library
            if library.isWaitingForFirstData {
                ZStack {
                    Color.white
                    Nano7GeniusLoading(label: "Loading")
                }
            } else if library.songCount == 0 {
                Nano7NoMusic(height: nil)
            } else {
                let groups: [PlayerIndexedGroup] = switch category {
                case .genres: library.genres
                case .composers: library.composers
                default: library.compilations
                }
                let sections: [LibraryIndexSection] = switch category {
                case .genres: library.genreSections
                case .composers: library.composerSections
                default: library.compilationSections
                }
                if groups.isEmpty {
                    if category == .compilations {
                        Nano7NoMusic(height: nil, icon: 1191, title: s(Nano7StringKey.noCompilations, "No Compilations"))
                    } else {
                        Nano7NoMusic(height: nil)
                    }
                } else {
                    groupList(groups, sections: sections)
                }
            }
        }
        .task { accounts.library.activate() }
    }

    @ViewBuilder
    private func groupList(_ groups: [PlayerIndexedGroup], sections: [LibraryIndexSection]) -> some View {
        let index = PlayerSectionIndex.shows(rowCount: groups.count)
        let inset: CGFloat = index ? Nano7IndexBar.width - 4 : 0
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(groups.indices, id: \.self) { i in
                    let g = groups[i]
                    Nano7Row(icon: nil, title: g.title,
                             subtitle: category == .compilations ? g.subtitle : nil,
                             chevron: true, trailingInset: inset) {
                        open(g)
                    }
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition($scroll)
        .scrollIndicators(index ? .hidden : .automatic)
        .overlay(alignment: .trailing) {
            if index {
                GeometryReader { geo in
                    Nano7IndexBar(height: geo.size.height - 8, active: $indexLetter) { letter in
                        if let row = PlayerList.row(for: letter, sections: sections, rowCount: groups.count) {
                            scroll.scrollTo(id: row, anchor: .top)
                        }
                    }
                    .offset(x: geo.size.width - Nano7IndexBar.width, y: 4)
                }
            }
        }
        .overlay {
            if let indexLetter { Nano7IndexLetter(letter: indexLetter) }
        }
    }

    private func open(_ g: PlayerIndexedGroup) {
        let library = accounts.library
        let group = library.index.browseGroup(g)
        switch category {
        case .genres:
            router.push(.groups(title: g.title, groups: PlayerMusicBrowse.artists(in: group, unknownArtist: s(Nano7StringKey.unknownArtist, "Unknown Artist"))))
        case .composers:
            switch PlayerMusicBrowse.drill(composer: group, variousArtists: s(Nano7StringKey.variousArtists, "Various Artists")) {
            case let .songs(list): router.push(.songs(title: g.title, songs: list))
            case let .albums(list): router.push(.groups(title: g.title, groups: list))
            }
        default:
            router.push(.songs(title: g.title, songs: library.index.entries(in: g)))
        }
    }
}

/// A list of groups (genres, artists of a genre, a composer's albums); a row opens its songs.
struct Nano7GroupList: View {
    let groups: [PlayerMusicBrowse.Group]
    var showsSubtitle = true
    let open: (PlayerMusicBrowse.Group) -> Void
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(groups) { g in
                    Nano7Row(icon: nil, title: g.title, subtitle: showsSubtitle ? g.subtitle : nil, chevron: true) { open(g) }
                }
            }
        }
        .scrollPosition($scroll)
    }
}

/// The groups pushed from a genre or composer.
struct Nano7GroupScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let title: String
    let groups: [PlayerMusicBrowse.Group]

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: title, playback: playback)
            Nano7GroupList(groups: groups) { router.push(.songs(title: $0.title, songs: $0.songs)) }
        }
    }
}

// MARK: - Now Playing track list (backside)

/// `Touch_NowPlaying_Screen_AlbumList`: the back of Now Playing after the flip. Header
/// band `n7_1375` stays (the song text is drawn over it by Now Playing), body `n7_1378`,
/// rows split by `n7_1379`. Each row: track number, title, length; the playing song has
/// the blue ▶ (`n7_1232`, ❚❚ `n7_1231` when paused) instead of its number. Tap a row to
/// play the album from it. Row height and text sizes are inferred (no capture).
struct Nano7TrackListBack: View {
    let playback: PlayerPlayback
    let tracks: [MusicEntry]
    /// To the bottom of the screen (the bottom panel covers the rest).
    let height: Double
    /// The part above the bottom panel, where the list scrolls.
    let listHeight: Double
    static let rowHeight = 37.0

    var body: some View {
        let current = playback.currentSong
        let playing = playback.musicNowPlaying?.isPlaying == true
        ZStack(alignment: .topLeading) {
            N7Image(index: 1378, width: 240, height: max(345, height))
            Nano7RatingRow(title: current?.title ?? "", artist: current?.artist ?? "")
            ScrollView {
                // Not lazy: a lazy stack first laid out mid-flip (turned edge-on) kept no rows.
                VStack(spacing: 0) {
                    ForEach(Array(tracks.enumerated()), id: \.offset) { i, t in
                        let isCurrent = current.map { $0.title == t.title && $0.artist == t.artist } ?? false
                        Button {
                            playback.play(tracks, startAt: i)
                        } label: {
                            row(t, number: t.trackNumber ?? i + 1, current: isCurrent, playing: playing)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(width: 240, height: max(0, listHeight - Nano7RatingRow.height))
            .offset(y: Nano7RatingRow.height)
        }
        .frame(width: 240, height: max(0, height), alignment: .topLeading)
        .clipped()
    }

    private func row(_ t: MusicEntry, number: Int, current: Bool, playing: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 6) {
                Group {
                    if current {
                        N7Image(index: playing ? 1232 : 1231, width: 14, height: 18)
                    } else {
                        Text("\(number)").nano7Text(bold: true, size: 13, color: Color(white: 0.6))
                    }
                }
                .frame(width: 24, alignment: .trailing)
                Text(t.title).nano7Text(bold: true, size: 14, color: .white).lineLimit(1)
                Spacer(minLength: 4)
                Text(PlayerTrackTime.elapsed(Double(t.durationMs ?? 0) / 1000))
                    .nano7Text(bold: true, size: 13, color: Color(white: 0.6))
            }
            .padding(.trailing, 10)
            .frame(width: 240, height: Self.rowHeight)
            N7Image(index: 1379, width: 240, height: 2).offset(y: Self.rowHeight - 2)
        }
        .frame(width: 240, height: Self.rowHeight)
        .contentShape(.rect)
    }
}

/// The playing song's stars, over its album's track list (`TStarRatingView`; guide p. 22:
/// "tap or drag across the rating dots at the top of the screen"): `n7_1377` for a star,
/// `n7_1376` for a place without one. The spacing is inferred: the guide has no figure.
struct Nano7RatingRow: View {
    let title: String
    let artist: String
    static let height = 52.0
    private static let pitch = 36.0
    private static let left = (240 - 5 * pitch) / 2

    var body: some View {
        let store = StarStore.shared
        let stars = store.stars(title: title, artist: artist)
        ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { i in
                    N7Image(index: i <= stars ? 1377 : 1376).frame(width: Self.pitch, height: 36)
                }
            }
            .offset(x: Self.left, y: 12)
            N7Image(index: 1379, width: 240, height: 2).offset(y: Self.height - 2)
        }
        .frame(width: 240, height: Self.height, alignment: .topLeading)
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    Nano7ControlDrag.isActive = true
                    // Left of the first star clears the rating.
                    set(min(5, max(0, Int(((v.location.x - Self.left) / Self.pitch).rounded(.up)))))
                }
                .onEnded { _ in Nano7ControlDrag.isActive = false }
        )
        .accessibilityElement()
        .accessibilityLabel(Nano7Assets.shared.string(0x0dad_0b10, "rating"))
        .accessibilityValue(Nano7Assets.shared.string(0x0dad_0ce0 + UInt32(stars), "\(stars)"))
        .accessibilityAdjustableAction { set(max(0, min(5, stars + ($0 == .increment ? 1 : -1)))) }
    }

    private func set(_ stars: Int) {
        guard !title.isEmpty, StarStore.shared.stars(title: title, artist: artist) != stars else { return }
        StarStore.shared.set(stars, title: title, artist: artist)
    }
}
