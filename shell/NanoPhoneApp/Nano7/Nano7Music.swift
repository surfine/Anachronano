import NanoOnWatchCore
import AVFoundation
import CoreMotion
import MediaPlayer
import NaturalLanguage
import SwiftUI
import Translation

enum Nano7MusicRoute: Hashable {
    case category(Nano7MusicCategory)
    case entry(MusicEntry)
    case nowPlaying
    /// A genre's artists, a composer's albums.
    case groups(title: String, groups: [PlayerMusicBrowse.Group])
    /// A list of songs (a genre's artist, a composer, a compilation).
    case songs(title: String, songs: [MusicEntry])
    /// A Genius playlist made from Now Playing (outcome known) or from the seed picker.
    case genius(seed: MusicEntry, outcome: PlayerGenius.Outcome?)
    case savedGenius(id: String)
    /// "Try Another Song": Songs, where a tap makes a Genius playlist instead of playing.
    case geniusSeedPicker
    /// The Music menu's Podcasts row (0x0dad0ac5, icons 1221/1222) opens the same
    /// Podcasts list inside the Music stack; these are its episodes and Now Playing.
    case podcastEpisodes(String)
    case podcastPlayer
    /// Playlists › Add: the categories to add from (`Nano7MusicPlaylistEdit.swift`).
    case playlistAdd
}

/// The Music app: its menu, the lists below it and Now Playing, in a nano-style
/// stack (pushes slide in from the right, swipe right goes back: `Nano7Screen`).
struct Nano7MusicApp: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    let canvasHeight: Double

    var body: some View {
        ZStack(alignment: .topLeading) {
            Nano7Stack(router: router, stack: router.musicStack, canvasHeight: canvasHeight) {
                screen(for: nil)
            } screen: { route in
                screen(for: route)
            }
            .transformEnvironment(\.nano7MetalVeiled) { [covered = hintText != nil] in $0 = $0 || covered }
            if let hint = hintText {
                Nano7MusicHint(text: hint)
                    .frame(width: 240, alignment: .center)
                    .offset(y: canvasHeight - 42)
                    .allowsHitTesting(false)
                    .zIndex(100)
            }
            // Ticket H: the two states that stop playback get a nano 7 style
            // prompt (subscription expired, no music access). Cloud-only and
            // offline keep the lists and use the one-line hint above.
            let state = accounts.current.accountState
            if state == .subscriptionExpired || state == .noAccess {
                Nano7AccountStateScreen(state: state)
                    .frame(width: 240, height: canvasHeight, alignment: .topLeading)
                    .background(Color.white)
                    .zIndex(200)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.white)
        .task {
            // The device account asks for access the first time Music opens; the
            // in-app account signs in from Settings › Music Account.
            if accounts.current.kind == .device, accounts.current.access == .needsAuthorization {
                await accounts.current.authorize()
            }
            // Start building (or reading the cache of) the library index in the
            // background; the menu is already on screen while this runs.
            accounts.library.activate()
            #if DEBUG
            // -nano7DemoPlay 2 [-nano7DemoRepeat 1] [-nano7DemoShuffle YES]: play the
            // library's songs from that index, for Now Playing screenshots.
            let d = UserDefaults.standard
            if let i = d.object(forKey: "nano7DemoPlay").flatMap({ Int("\($0)") }) {
                let songs = await accounts.library.songs()
                for _ in 0..<d.integer(forKey: "nano7DemoRepeat") { playback.cycleRepeat() }
                if d.bool(forKey: "nano7DemoShuffle") { playback.toggleShuffle() }
                playback.play(songs, startAt: min(i, max(0, songs.count - 1)))
                if let t = d.object(forKey: "nano7DemoSeek").flatMap({ Double("\($0)") }) {
                    try? await Task.sleep(for: .milliseconds(300))
                    playback.seek(to: t)
                }
            }
            #endif
        }
        // Library changes: edits (revision), imported files and access changes
        // re-run the background pipeline, which compares signatures and patches
        // incrementally instead of rebuilding.
        .task(id: accounts.current.revision) { accounts.library.refresh() }
        .task(id: accounts.current.access) { accounts.library.refresh() }
        .task(id: imported.library) { accounts.library.refresh() }
    }

    /// One line at the bottom: a backend notice wins, then the imported-songs
    /// hint. No persistent account-state hint: the nano has no such banner, so
    /// cloud-only and offline states are not announced (faithful to firmware).
    private var hintText: String? {
        if let notice = accounts.notice { return notice.text }
        return imported.hint
    }

    @ViewBuilder
    private func screen(for route: Nano7MusicRoute?) -> some View {
        Group {
            switch route {
            case nil:
                Nano7MusicMenu(router: router, playback: playback, accounts: accounts, imported: imported,
                               canvasHeight: canvasHeight)
            case .category(.geniusMixes):
                Nano7GeniusMixesScreen(router: router, playback: playback, accounts: accounts, imported: imported,
                                       canvasHeight: canvasHeight)
            case .category(.podcasts):
                Nano7PodcastListScreen(playback: playback, model: .shared,
                                       open: { router.push(Nano7MusicRoute.podcastEpisodes($0)) },
                                       addPodcast: { router.sheet = .podcastSearch })
            case .category(.audiobooks):
                Nano7AudiobookListScreen(playback: playback, model: .shared,
                                         open: { router.push(Nano7MusicRoute.podcastEpisodes($0)) },
                                         openPlayer: { router.push(Nano7MusicRoute.podcastPlayer) })
            case let .podcastEpisodes(id):
                Nano7PodcastEpisodesScreen(playback: playback, model: .shared, subscriptionID: id) {
                    router.push(Nano7MusicRoute.podcastPlayer)
                }
            case .podcastPlayer:
                Nano7PodcastNowPlayingScreen(playback: playback, canvasHeight: canvasHeight)
            case .playlistAdd:
                Nano7PlaylistAddScreen(router: router, playback: playback, accounts: accounts)
            case .category(.playlists):
                Nano7PlaylistsScreen(router: router, playback: playback, accounts: accounts, imported: imported)
            case let .entry(e) where e.kind == .playlist:
                Nano7PlaylistDetailScreen(router: router, playback: playback, accounts: accounts, imported: imported,
                                          playlist: e)
            case let .category(c) where [.genres, .composers, .compilations].contains(c):
                Nano7BrowseCategory(router: router, playback: playback, accounts: accounts, imported: imported, category: c)
            case let .category(c):
                Nano7EntryList(router: router, playback: playback, accounts: accounts, imported: imported,
                               title: Nano7Assets.shared.string(c.titleKey, c.englishTitle), source: .category(c))
            case let .groups(title, groups):
                Nano7GroupScreen(router: router, playback: playback, title: title, groups: groups)
            case let .songs(title, songs):
                Nano7EntryList(router: router, playback: playback, accounts: accounts, imported: imported,
                               title: title, source: .songs(songs))
            case let .genius(seed, outcome):
                Nano7GeniusPlaylistScreen(router: router, playback: playback, accounts: accounts, imported: imported,
                                          seed: seed, outcome: outcome)
            case let .savedGenius(id):
                if let g = Nano7GeniusStore.shared.saved.first(where: { $0.id == id }) {
                    Nano7GeniusPlaylistScreen(router: router, playback: playback, accounts: accounts, imported: imported,
                                              seed: g.seed, outcome: .playlist(g.songs), savedID: id)
                }
            case .geniusSeedPicker:
                Nano7EntryList(router: router, playback: playback, accounts: accounts, imported: imported,
                               title: Nano7Assets.shared.string(0x0dad_0ace, "Songs"), source: .category(.songs),
                               picksGeniusSeed: true)
            case let .entry(e):
                Nano7EntryList(router: router, playback: playback, accounts: accounts, imported: imported,
                               title: e.title, source: .children(e))
            case .nowPlaying:
                Nano7NowPlaying(playback: playback, accounts: accounts, imported: imported, canvasHeight: canvasHeight)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .background(Color.white)
    }
}

// MARK: - Menu and lists

struct Nano7MusicMenu: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    let canvasHeight: Double
    /// True once the background index says the account library (and the imported
    /// files) has no songs. While the index loads the menu shows at once; counting
    /// never fetches or sorts on the main thread (ticket H).
    private var isEmpty: Bool {
        if !imported.library.songs.isEmpty { return false }
        let library = accounts.library
        guard library.hasPublished else { return false }
        return library.songCount == 0 && accounts.current.access == .ready
    }
    @State private var scroll = ScrollPosition(edge: .top)

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                // Guide: "Go to the top of a list: Tap the status bar at the top of the screen."
                Nano7TitleBar(title: Nano7Assets.shared.string(0x0dad_0ac4, "Music"), playback: playback)
                    .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
                if isEmpty, playback.musicNowPlaying == nil {
                    Nano7NoMusic(height: canvasHeight - PlayerListMetrics.titleBarHeight)
                } else {
                    menu
                }
            }
            if imported.isImporting {
                Nano7GeniusLoading(detail: progressText, label: "Importing")
                    .frame(width: 240, height: canvasHeight)
                    .allowsHitTesting(false)
            }
        }
    }

    private var progressText: String? {
        guard let p = imported.importProgress, p.total > 0 else { return nil }
        return "\(min(p.completed, p.total))/\(p.total)"
    }

    private var menu: some View {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Nano7MusicCategory.menu(hasNowPlaying: playback.musicNowPlaying != nil,
                                                    hasBooks: !PlayerPodcastModel.shared.library.books.isEmpty), id: \.self) { c in
                        Nano7Row(icon: c.iconIndex, title: Nano7Assets.shared.string(c.titleKey, c.englishTitle),
                                 subtitle: c == .nowPlaying ? playback.musicNowPlaying?.title : nil,
                                 chevron: c != .nowPlaying) {
                            router.push(c == .nowPlaying ? .nowPlaying : .category(c))
                        }
                    }
                }
            }
            .scrollPosition($scroll)
            .scrollIndicators(.automatic)
    }
}

/// One list: a library category (Songs, Artists, Albums, Playlists from the
/// background index) or an item's children / a given song list.
///
/// Ticket H: every row sits in a LazyVStack; the A–Z index uses the sections
/// precomputed in the index (O(1) jump, no per-drag title mapping); a tap plays by
/// the row's index instead of firstIndex(of:) over 50,000 songs.
struct Nano7EntryList: View {
    enum Source: Hashable {
        case category(Nano7MusicCategory)
        case children(MusicEntry)
        case songs([MusicEntry])
    }

    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    let title: String
    let source: Source
    /// "Try Another Song": a tapped song seeds a Genius playlist.
    var picksGeniusSeed = false
    @State private var genius = Nano7GeniusStore.shared
    /// Playlists › Add is open: a song tap adds it, "Add All Songs" adds the list.
    @State private var playlistEdit = Nano7PlaylistEditStore.shared
    /// Loaded rows for an item's children (an artist's albums, a playlist's songs).
    @State private var childrenEntries: [MusicEntry]?
    @State private var childrenSongs: [MusicEntry] = []
    @State private var childrenSongPosition: [String: Int] = [:]
    @State private var scroll = ScrollPosition(edge: .top)
    @State private var indexLetter: String?

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: title, playback: playback)
                .onTapGesture { withAnimation { scroll.scrollTo(edge: .top) } }
            switch source {
            case let .category(c):
                categoryContent(c)
            case let .songs(list):
                if list.isEmpty {
                    Nano7NoMusic(height: nil)
                } else {
                    listView(rows: list, sections: [], isSongs: true, showShuffle: true, indexEnabled: false,
                             savedGenius: false, songsForPlayback: list, songPosition: nil)
                }
            case let .children(e):
                childrenContent(e)
            }
        }
        .task { accounts.library.activate() }
        .task(id: accounts.current.revision) { await loadChildren() }
        .task(id: imported.library) { await loadChildren() }
    }

    // MARK: Category lists from the background index

    @ViewBuilder
    private func categoryContent(_ c: Nano7MusicCategory) -> some View {
        let library = accounts.library
        if library.isWaitingForFirstData {
            loading
        } else {
            switch c {
            case .songs:
                let rows = library.songs
                if rows.isEmpty { Nano7NoMusic(height: nil) }
                else {
                    listView(rows: rows, sections: library.songSections, isSongs: true,
                             showShuffle: true, indexEnabled: PlayerSectionIndex.shows(rowCount: rows.count),
                             savedGenius: false, songsForPlayback: rows, songPosition: nil)
                }
            case .artists:
                let rows = library.artists
                if rows.isEmpty { Nano7NoMusic(height: nil) }
                else {
                    listView(rows: rows, sections: library.artistSections, isSongs: false,
                             showShuffle: false, indexEnabled: PlayerSectionIndex.shows(rowCount: rows.count),
                             savedGenius: false, songsForPlayback: [], songPosition: nil)
                }
            case .albums:
                let rows = library.albums
                if rows.isEmpty { Nano7NoMusic(height: nil) }
                else {
                    listView(rows: rows, sections: library.albumSections, isSongs: false,
                             showShuffle: false, indexEnabled: PlayerSectionIndex.shows(rowCount: rows.count),
                             savedGenius: false, songsForPlayback: [], songPosition: nil)
                }
            case .playlists:
                let rows = library.playlists
                if rows.isEmpty && genius.saved.isEmpty { Nano7NoMusic(height: nil) }
                else {
                    listView(rows: rows, sections: [], isSongs: false, showShuffle: false,
                             indexEnabled: false, savedGenius: true, songsForPlayback: [], songPosition: nil)
                }
            default:
                Nano7NoMusic(height: nil)
            }
        }
    }

    private var loading: some View {
        ZStack {
            Color.white
            Nano7GeniusLoading(label: "Loading")
        }
    }

    // MARK: Children (playlist / album / artist)

    @ViewBuilder
    private func childrenContent(_ e: MusicEntry) -> some View {
        if let entries = childrenEntries {
            if entries.isEmpty {
                Nano7NoMusic(height: nil)
            } else {
                listView(rows: entries, sections: [], isSongs: false, showShuffle: false, indexEnabled: false,
                         savedGenius: false, songsForPlayback: childrenSongs, songPosition: childrenSongPosition)
            }
        } else {
            loading
        }
    }

    private func loadChildren() async {
        guard case let .children(e) = source else { return }
        let backend = accounts.current
        let ready = backend.access == .ready
        let list: [MusicEntry]
        if ImportedPlaylist.isImportedID(e.id) {
            list = imported.library.entries(inPlaylist: e.id)
        } else if e.id.hasPrefix("file-artist:") {
            list = PlayerLibraryMerge.importedSongs(artist: e.title, in: imported.library)
        } else {
            var loaded = ready ? ((try? await backend.children(of: e)) ?? []) : []
            if e.kind == .artist {
                loaded += PlayerLibraryMerge.importedSongs(artist: e.title, in: imported.library)
            }
            list = loaded
        }
        // The songs-only list and positions are computed once here, not in body.
        var songs: [MusicEntry] = []
        var positions: [String: Int] = [:]
        if list.contains(where: { $0.kind == .song }) {
            for item in list where item.kind == .song {
                guard positions[item.id] == nil else { continue }
                positions[item.id] = songs.count
                songs.append(item)
            }
        }
        childrenSongs = songs
        childrenSongPosition = positions
        childrenEntries = list
    }

    // MARK: Rows

    private func subtitle(_ e: MusicEntry) -> String? {
        switch e.kind {
        case .song: e.artist.isEmpty ? Nano7Assets.shared.string(Nano7StringKey.unknownArtist, "Unknown Artist") : e.artist
        case .album: e.artist.isEmpty ? nil : e.artist
        case .artist, .playlist: nil
        }
    }

    @ViewBuilder
    private func listView(rows: [MusicEntry], sections: [LibraryIndexSection], isSongs: Bool,
                          showShuffle: Bool, indexEnabled: Bool, savedGenius: Bool,
                          songsForPlayback: [MusicEntry], songPosition: [String: Int]?) -> some View {
        let inset: CGFloat = indexEnabled ? Nano7IndexBar.width - 4 : 0
        let adding = playlistEdit.isAdding(router)
        ScrollView {
            LazyVStack(spacing: 0) {
                if adding && !songsForPlayback.isEmpty {
                    // 0x0dad0cbb "Add All Songs" in the Shuffle row's place (placement inferred).
                    Nano7Row(icon: nil, title: Nano7Assets.shared.string(0x0dad_0cbb, "Add All Songs"),
                             chevron: false, trailingInset: inset) {
                        playlistEdit.add(songsForPlayback)
                    }
                }
                if savedGenius {
                    // Saved Genius playlists (TSilverMediaListCntlr_GeniusPlaylists), named
                    // after their seed song (guide p.23); placed first (inferred).
                    ForEach(genius.saved) { g in
                        Nano7Row(icon: nil, title: g.seed.title, subtitle: g.seed.artist, chevron: true) {
                            router.push(.savedGenius(id: g.id))
                        }
                    }
                }
                if showShuffle && songsForPlayback.count > 1 && !picksGeniusSeed && !adding {
                    // Guide figure (Songs): "Shuffle" then the grey shuffle glyph
                    // (ipod_glyphs.ttf U+F7F4) right after the word.
                    Nano7Row(icon: nil, title: Nano7Assets.shared.string(Nano7StringKey.shuffle, "Shuffle"),
                             titleGlyph: "\u{F7F4}", chevron: false, trailingInset: inset) {
                        playback.playShuffled(songsForPlayback)
                        router.push(.nowPlaying)
                    }
                }
                ForEach(rows.indices, id: \.self) { i in
                    let e = rows[i]
                    Nano7Row(icon: nil, title: e.title, subtitle: subtitle(e), chevron: e.kind != .song,
                             trailingInset: inset) {
                        if e.kind == .song && adding {
                            playlistEdit.add([e])
                        } else if e.kind == .song && picksGeniusSeed {
                            router.push(.genius(seed: e, outcome: nil))
                        } else if e.kind == .song {
                            let at = songPosition?[e.id] ?? i
                            playback.play(songsForPlayback, startAt: min(at, max(0, songsForPlayback.count - 1)))
                            router.push(.nowPlaying)
                        } else {
                            router.push(.entry(e))
                        }
                    }
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition($scroll)
        .scrollIndicators(indexEnabled ? .hidden : .automatic)
        .overlay(alignment: .trailing) {
            if indexEnabled {
                GeometryReader { g in
                    Nano7IndexBar(height: g.size.height - 8, active: $indexLetter) { letter in
                        if let row = PlayerList.row(for: letter, sections: sections, rowCount: rows.count) {
                            scroll.scrollTo(id: row, anchor: .top)
                        }
                    }
                    .offset(x: g.size.width - Nano7IndexBar.width, y: 4)
                }
            }
        }
        .overlay {
            if let indexLetter { Nano7IndexLetter(letter: indexLetter) }
        }
        #if DEBUG
        .onAppear {
            // `-nano7IndexLetter M`: the list jumped to M with the finger still on the index.
            if indexEnabled, let l = UserDefaults.standard.string(forKey: "nano7IndexLetter"),
               let row = PlayerList.row(for: l, sections: sections, rowCount: rows.count) {
                indexLetter = l
                DispatchQueue.main.async { scroll.scrollTo(id: row, anchor: .top) }
            }
        }
        #endif
    }
}

/// A 58-pixel row: optional 29-pixel icon, bold 19 title, optional regular 16 grey
/// subtitle, firmware chevron `n7_0003`. Highlighted in the iOS 5 selection blue
/// while pressed.
struct Nano7Row: View {
    let icon: (normal: Int, highlighted: Int)?
    let title: String
    var subtitle: String?
    var trailingImage: Int?
    var titleGlyph: String?
    var chevron: Bool
    /// Room kept free on the right for an index list.
    var trailingInset: CGFloat
    /// The song exists only in the cloud (Sync Library on, not downloaded): a
    /// small grey cloud mark after the title (ticket H; no firmware bitmap was
    /// found for it, inferred from iOS 5 Music's list).
    let action: () -> Void

    init(icon: (normal: Int, highlighted: Int)?, title: String, subtitle: String? = nil, trailingImage: Int? = nil,
         titleGlyph: String? = nil, chevron: Bool, trailingInset: CGFloat = 0,
         action: @escaping () -> Void) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.trailingImage = trailingImage
        self.titleGlyph = titleGlyph
        self.chevron = chevron
        self.trailingInset = trailingInset
        self.action = action
    }

    @Environment(Nano7Router.self) private var router
    /// A light right-to-left swipe scrolls the title (Core `PlayerMarquee`); that touch
    /// neither selects nor opens the row.
    @State private var marquee = 0
    @State private var swiping = false

    var body: some View {
        Button {
            if swiping { swiping = false; return }
            router.tapRow(action)
        } label: {
            EmptyView()
        }
        .buttonStyle(Nano7RowStyle(icon: icon, title: title, subtitle: subtitle, trailingImage: trailingImage,
                                   titleGlyph: titleGlyph, chevron: chevron, trailingInset: trailingInset,
                                   marquee: marquee, suppressed: swiping))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(subtitle.map { $0.isEmpty ? title : "\(title), \($0)" } ?? title))
        .gesture(Nano7LightSwipe {
            swiping = true
        } ended: {
            marquee += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { swiping = false }
        })
    }
}

private struct Nano7RowStyle: ButtonStyle {
    let icon: (normal: Int, highlighted: Int)?
    let title: String
    let subtitle: String?
    let trailingImage: Int?
    let titleGlyph: String?
    let chevron: Bool
    let trailingInset: CGFloat
    let marquee: Int
    let suppressed: Bool
    @Environment(\.nano7SwipeActive) private var swiping

    private func isPressed(_ configuration: Configuration) -> Bool {
        #if DEBUG
        // `-nano7PressedRow "Songs"`: that row drawn held down, for screenshots.
        if UserDefaults.standard.string(forKey: "nano7PressedRow") == title { return true }
        #endif
        return configuration.isPressed
    }

    func makeBody(configuration: Configuration) -> some View {
        let on = Nano7TapGate.showsSelection(isPressed: isPressed(configuration) && !suppressed, swiping: swiping)
        let textX: CGFloat = icon == nil ? 10 : 46
        let textWidth = 240 - textX - (chevron || trailingImage != nil ? 30 : 8) - trailingInset
        ZStack(alignment: .topLeading) {
            if on {
                // Measured selection (emulator): it covers the row and its bottom line.
                Nano7SelectionFill().frame(height: PlayerListMetrics.rowHeight + 1).offset(y: -1)
            } else {
                Color.white
            }
            if let icon {
                N7Image(index: on ? icon.highlighted : icon.normal).offset(x: 8, y: 14)
            }
            if let subtitle, titleGlyph == nil {
                // Two-line row, measured on the guide's Songs figure (MA1624 p.18, 376 px =
                // 240): title bold 20 (ink widths "A Heartbreak" 126, "All of the People"
                // 159, "Alone In My Home" 176 = Helvetica Bold 20), cap top 12 below the
                // row's line; subtitle regular 18 ("Panama Wedding" 141, "Angus & Julia
                // Stone" 163, "Jack White" 88 = Helvetica 18), cap top 34 below the line.
                Nano7MarqueeText(text: title, bold: true, size: 20, color: on ? .white : .black,
                                 width: textWidth, trigger: marquee)
                    .lineLimit(1)
                    .frame(width: textWidth, alignment: .leading)
                    .offset(x: textX, y: 11 + Nano7TextMetrics.capTopToBoxTop(size: 20))
                Text(subtitle)
                    .nano7Text(bold: false, size: 18, color: on ? .white : Color(white: 0.5))
                    .lineLimit(1)
                    .frame(width: textWidth, alignment: .leading)
                    .offset(x: textX, y: 33 + Nano7TextMetrics.capTopToBoxTop(size: 18))
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if let titleGlyph {
                        HStack(spacing: 8) {
                            Text(title).nano7Text(bold: true, size: 19, color: on ? .white : .black)
                            Text(titleGlyph).font(Nano7Assets.shared.glyphFont(size: 22))
                                .foregroundStyle(on ? .white : Color(white: 0.55))
                        }
                    } else {
                        Nano7MarqueeText(text: title, bold: true, size: subtitle == nil ? 19 : 18, color: on ? .white : .black,
                                         width: textWidth, trigger: marquee)
                    }
                    if let subtitle {
                        Text(subtitle)
                            .nano7Text(bold: false, size: 15, color: on ? .white : Color(white: 0.5))
                    }
                }
                .lineLimit(1)
                .frame(width: textWidth, height: 57, alignment: .leading)
                .offset(x: textX)
            }
            if let trailingImage {
                N7Image(index: trailingImage, width: 29, height: 30).offset(x: 200 - trailingInset, y: 14)
            }
            if chevron {
                // `n7_0004` is the white chevron the emulator showed on a selected row.
                N7Image(index: on ? 4 : 3).offset(x: 221 - trailingInset, y: 22)
            }
            if !on {
                Rectangle().fill(Color(white: PlayerListMetrics.separatorGray)).frame(width: 240, height: 1).offset(y: 57)
            }
        }
        .frame(width: 240, height: PlayerListMetrics.rowHeight, alignment: .topLeading)
        .contentShape(.rect)
    }
}

/// "No Music" over the light background, as on the 1.1.2 emulator. The second
/// line there ("You can sync music from iTunes") is left out: it is not true here.
struct Nano7NoMusic: View {
    /// Area below the title bar (404 on the 432 screen); nil fills what is offered.
    let height: Double?
    /// The same `NoContent_Screen_*` layout serves other lists: "No Compilations" uses
    /// `n7_1191` and 0x0dad0cd2.
    var icon = 1186
    var title: String?

    var body: some View {
        GeometryReader { geo in
            let h = height ?? geo.size.height
            ZStack(alignment: .topLeading) {
                // 255 under the title bar to 212 at the bottom (emulator capture).
                LinearGradient(colors: [.white, Color(white: 212.0 / 255.0)], startPoint: .top, endPoint: .bottom)
                // `n7_1186` at (34, 114) on the 432 screen: centred 31.5 above the area's middle.
                Nano7MetalIcon(index: icon)
                    .offset(x: 34, y: h / 2 - 31.5 - 84)
                Text(title ?? Nano7Assets.shared.string(Nano7StringKey.noMusic, "No Music"))
                    .nano7Text(bold: true, size: 17, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                    .fixedSize()
                    .frame(width: 240)
                    .offset(y: h - 57 + Nano7TextMetrics.capTopToBoxTop(size: 17))
            }
            .frame(width: 240, height: h, alignment: .topLeading)
        }
    }
}

// MARK: - Now Playing

/// Now Playing, laid out from the guide's figure (MA1624 p. 18) with the firmware's own
/// bitmaps (`PlayerNowPlayingLayout`): header band `n7_1337` with artist / song / album,
/// 240×240 artwork, tap to show the overlay (`n7_1354`) with "3 of 14", the track
/// position (`n7_1346`–`1351`, knob `n7_1353`) and repeat / Genius / shuffle / track
/// list (`n7_1339`–`1345`); bottom panel `n7_1355` with ⏮ ⏯ ⏭ and the volume slider.
/// Firmware layout names: `Touch_NowPlaying_Screen_Default` / `_Overlay` /
/// `_AlbumList` (the track list on the back, `Nano7TrackListBack`).
struct Nano7NowPlaying: View {
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    let canvasHeight: Double
    @Environment(Nano7Router.self) private var router
    @State private var showsControls = true
    /// Genius is being made (the "daisy" over Now Playing).
    @State private var geniusLoading = false
    /// 0 = front (artwork), 1 = back (track list).
    @State private var backProgress = 0.0
    @State private var albumTracks: [MusicEntry] = []
    @State private var scrub: Double?
    @State private var scrubber: PlayerScrubber?
    @State private var marquee = 0
    /// 使用者要求的擴充：nano 6 歌詞頁移植 (Core `PlayerLyricsPage`). The song's lyrics,
    /// nil when it has none (then there is no lyrics page), and how far the page has
    /// slid in (0 off to the right, 1 shown).
    @State private var lyrics: String?
    @State private var lyricsProgress = 0.0
    // 使用者要求的擴充（非韌體；無韌體依據）：歌詞翻譯。Apple Translation 的
    // TranslationSession（iOS 18+，SDK 確認），目標語言跟系統語言；歌詞已是系統
    // 語言或框架不支援時不提供。點一下歌詞頁切換原文／譯文，不加按鈕。
    @State private var translatedLyrics: String?
    @State private var showsTranslatedLyrics = false
    @State private var canTranslateLyrics = false
    @State private var lyricsTranslationConfiguration: TranslationSession.Configuration?

    private typealias L = PlayerNowPlayingLayout
    private var bottom: Double { canvasHeight - 432 }

    var body: some View {
        let n = playback.musicNowPlaying
        let back = backProgress > 0.5
        ZStack(alignment: .topLeading) {
            Color.black
            // Front: artwork; back: the album's track list, slid in from the right
            // (`Touch_NowPlaying_Frontside/Backside_Transitions`).
            Nano7SlideCard(progress: backProgress) {
                artwork(n)
                    .frame(width: L.artworkSize, height: L.artworkSize)
                    .clipped()
            } back: {
                Nano7TrackListBack(playback: playback, tracks: albumTracks,
                                   height: canvasHeight - L.artworkTop, listHeight: canvasHeight - L.bottomPanelHeight - L.artworkTop)
            }
            .offset(y: L.artworkTop)
            // The header's shadow falls on the artwork (rows 87…103 of `n7_1337`).
            N7Image(index: L.headerImage).nano7Metal(.header, height: 104)
                .allowsHitTesting(false)
            Color.clear
                .frame(width: 240, height: back ? L.textBandHeight : max(0, canvasHeight - L.bottomPanelHeight - L.textBandTop))
                .contentShape(.rect)
                .offset(y: L.textBandTop)
                .onTapGesture {
                    // On the back, tapping the song text returns to the artwork (inferred).
                    if back { flip() } else {
                        withAnimation(.nano7(showsControls ? Nano7Transitions.nowPlayingControlsHide : Nano7Transitions.nowPlayingControlsShow)) { showsControls.toggle() }
                    }
                }
                // Guide: "Swipe lightly across the name" to see all of it (the text band).
                .simultaneousGesture(
                    DragGesture(minimumDistance: PlayerMarquee.minSwipe)
                        .onEnded { v in
                            guard v.startLocation.y < L.textBandHeight,
                                  PlayerMarquee.isLightSwipe(dx: v.translation.width, dy: v.translation.height) else { return }
                            marquee += 1
                        }
                )
            songText(n)
            if showsControls, !back, let n {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: scrub != nil || !n.isPlaying)) { context in
                    overlay(n, at: context.date)
                }
                    .transformEnvironment(\.nano7MetalVeiled) { [covered = lyricsProgress > 0] in $0 = $0 || covered }
                    .offset(y: L.artworkTop)
                    .transition(.opacity)
            }
            if let lyrics, lyricsProgress > 0 {
                lyricsPage(lyrics)
                    .offset(x: 240 * (1 - lyricsProgress), y: L.artworkTop)
            }
            N7Image(index: L.bottomPanelImage).nano7Metal(.controls, height: L.bottomPanelHeight)
                .offset(y: canvasHeight - L.bottomPanelHeight)
                .allowsHitTesting(false)
            transport(n)
            Nano7VolumeSlider()
                .frame(width: 240, height: 45)
                .offset(y: canvasHeight - L.volumeCenterFromBottom - 22.5)
            Nano7DarkStatusBar(playback: playback)
            if geniusLoading {
                Nano7GeniusLoading()
                    .frame(width: 240, height: canvasHeight)
            }
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
        .transformEnvironment(\.nano7MetalVeiled) { [geniusLoading] in $0 = $0 || geniusLoading }
        // 使用者要求的擴充：nano 6 歌詞頁移植. nano 6 reaches its lyrics page by swiping
        // left past the controls; here a left swipe over the artwork does (no nano 7
        // firmware evidence for the gesture). The scrubber row keeps its own drag.
        .simultaneousGesture(
            DragGesture(minimumDistance: 20, coordinateSpace: .local)
                .onEnded { v in
                    let y = v.startLocation.y
                    guard lyrics != nil, lyricsProgress == 0, !back, !Nano7ControlDrag.isActive,
                          y > L.artworkTop, y < canvasHeight - L.bottomPanelHeight,
                          !(showsControls && abs(y - L.scrubberCenterY) < 25),
                          PlayerLyricsPage.isOpenSwipe(dx: v.translation.width, dy: v.translation.height) else { return }
                    setLyricsShown(true)
                }
        )
        .task(id: playback.currentSong?.id) { loadLyrics() }
        .onChange(of: n?.title) { if back { Task { await loadAlbumTracks() } } }
        #if DEBUG
        .task {
            // `-nano7DemoGenius YES` / `-nano7DemoTrackList YES`: press Genius or the
            // track-list button once Now Playing has a song, for screenshots.
            let d = UserDefaults.standard
            guard d.bool(forKey: "nano7DemoGenius") || d.bool(forKey: "nano7DemoTrackList") else { return }
            for _ in 0..<20 where playback.currentSong == nil { try? await Task.sleep(for: .milliseconds(200)) }
            if d.bool(forKey: "nano7DemoGenius") { startGenius() } else { flip() }
        }
        .task {
            // `-nano7DemoLyrics YES`: open the lyrics page (if the song has lyrics).
            guard UserDefaults.standard.bool(forKey: "nano7DemoLyrics") else { return }
            for _ in 0..<60 where lyrics == nil { try? await Task.sleep(for: .milliseconds(200)) }
            if lyrics != nil { setLyricsShown(true) }
        }
        #endif
    }

    // MARK: 使用者要求的擴充：nano 6 歌詞頁移植

    /// Lyrics from the device library (MediaPlayer) or the imported file's tags; the
    /// second account has none (`SongDetailsLoader`).
    private func loadLyrics() {
        let text = playback.currentSong.flatMap { SongDetailsLoader.details(songID: $0.id)?.lyrics }
        lyrics = PlayerLyricsPage.content(text)
        if lyrics == nil { lyricsProgress = 0 }
        if router.opensLyrics, lyrics != nil {
            router.opensLyrics = false
            router.showsLyrics = true
            showsControls = false
            lyricsProgress = 1
        }
        resetLyricsTranslation()
        if let lyrics {
            Task { await checkLyricsTranslation(lyrics) }
        }
    }

    /// 使用者要求的擴充（非韌體）：the system's language, the translation target.
    private static var systemLanguage: Locale.Language { Locale.current.language }

    private static var systemLanguageCode: String {
        Self.systemLanguage.languageCode?.identifier
            ?? Locale.current.identifier.split(separator: "-").first.map(String.init) ?? "en"
    }

    private func resetLyricsTranslation() {
        translatedLyrics = nil
        showsTranslatedLyrics = false
        canTranslateLyrics = false
        lyricsTranslationConfiguration = nil
    }

    /// Offers a translation only when the lyrics are not already in the system language
    /// and Apple's Translation framework supports the pair (LanguageAvailability).
    private func checkLyricsTranslation(_ text: String) async {
        guard let detected = NLLanguageRecognizer.dominantLanguage(for: text) else { return }
        let base = detected.rawValue.split(separator: "-").first.map(String.init) ?? detected.rawValue
        guard base != Self.systemLanguageCode else { return }
        let availability = LanguageAvailability()
        guard let status = try? await availability.status(for: text, to: Self.systemLanguage),
              status != .unsupported else { return }
        canTranslateLyrics = true
    }

    private func toggleLyricsTranslation() {
        guard canTranslateLyrics else { return }
        if translatedLyrics != nil {
            showsTranslatedLyrics.toggle()
        } else if lyricsTranslationConfiguration == nil {
            // The first translation shows the system's language download prompt when
            // the language pack is missing (TranslationSession.prepareTranslation).
            lyricsTranslationConfiguration = TranslationSession.Configuration(source: nil, target: Self.systemLanguage)
        }
    }

    /// nano 6 `NowPlaying_ExtraInfo_Transitions`: x ±240, linear, 270 ms.
    private func setLyricsShown(_ shown: Bool) {
        router.showsLyrics = shown
        // nano 6 shows the lyrics page in place of the controls page, so the controls
        // are put away first; under 75% black they would show through the lyrics.
        withAnimation(.linear(duration: PlayerLyricsPage.slideSeconds)) {
            if shown { showsControls = false }
            lyricsProgress = shown ? 1 : 0
        }
    }

    /// nano 6 `NowPlaying_Screen_ExtraInfo` as the watch draws it (black at 75% over
    /// the artwork, white centred text, scrolls), sized to the nano 7 area between the
    /// header and the bottom panel, in the nano 7 Helvetica (regular 15, inferred).
    /// A right swipe slides it away; while the page is shown the swipe-back to the
    /// previous screen is held off (`Nano7ControlDrag`, as for the scrubber), so that
    /// swipe only closes the page, as on nano 6.
    private func lyricsPage(_ text: String) -> some View {
        // 使用者要求的擴充（非韌體；無韌體依據）：歌詞翻譯 by Apple Translation.
        let shown = showsTranslatedLyrics ? (translatedLyrics ?? text) : text
        return ScrollView {
            Text(shown)
                .nano7Text(bold: false, size: 15, color: .white)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
        .frame(width: 240, height: max(0, canvasHeight - L.bottomPanelHeight - L.artworkTop))
        .background(Color.black.opacity(0.75))
        .contentShape(.rect)
        // 點一下歌詞頁切換原文／譯文（不加新按鈕）。
        .onTapGesture { toggleLyricsTranslation() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(shown))
        .accessibilityHint(Text(canTranslateLyrics
                                 ? (Nano7Assets.shared.language == "zh_TW" ? "點一下切換原文與翻譯" : "Double-tap to switch between the original and the translation")
                                 : ""))
        .accessibilityAddTraits(canTranslateLyrics ? .isButton : [])
        .accessibilityAction { toggleLyricsTranslation() }
        .translationTask(lyricsTranslationConfiguration) { @Sendable session in
            do {
                let source = text
                // First use of a language pair: the system's download prompt.
                try await session.prepareTranslation()
                let response = try await session.translate(source)
                await MainActor.run {
                    translatedLyrics = response.targetText
                    showsTranslatedLyrics = true
                    lyricsTranslationConfiguration = nil
                }
            } catch {
                await MainActor.run { lyricsTranslationConfiguration = nil }
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 20)
                .onEnded { v in
                    if PlayerLyricsPage.isCloseSwipe(dx: v.translation.width, dy: v.translation.height) {
                        setLyricsShown(false)
                    }
                }
        )
        .onAppear { Nano7ControlDrag.isActive = true }
        .onDisappear { Nano7ControlDrag.isActive = false }
    }

    /// Now Playing's Genius button (guide p.18: "Create a Genius playlist: play a song,
    /// tap the Now Playing screen, then tap ⚛"): the daisy, then the playlist or an error.
    private func startGenius() {
        guard let seed = playback.currentSong, !geniusLoading else { return }
        geniusLoading = true
        Task {
            let r = await PlayerMusicLibrary.genius(seed: seed, accounts: accounts)
            geniusLoading = false
            router.push(.genius(seed: r.seed, outcome: r.outcome))
        }
    }

    /// The track-list button: show the album's songs, or the artwork again.
    private func flip() {
        let toBack = backProgress < 0.5
        Task {
            if toBack { await loadAlbumTracks() }
            withAnimation(.nano7(Nano7Transitions.trackListSlide.timing)) { backProgress = toBack ? 1 : 0 }
        }
    }

    /// The playing song's album from the library; a song outside the library lists
    /// alone. Runs off the main thread: the index holds up to 50,000 songs.
    private func loadAlbumTracks() async {
        guard let song = playback.currentSong else { albumTracks = []; return }
        let library = await accounts.library.songs()
        let tracks = await Task.detached(priority: .userInitiated) {
            PlayerMusicBrowse.albumTracks(album: song.album, artist: song.artist, in: library)
        }.value
        albumTracks = tracks.isEmpty ? [song] : tracks
    }

    /// Artist (grey), song (white), album (grey), baselines 17 px apart (figure). Bold 16:
    /// on the guide's p.18 figure "Silver Wilkinson" is 122 px of ink, "Bibio" 39, "You"
    /// 28 (Helvetica Bold 16: 124, 40, 29; 14 would be 108, 35, 25).
    private func songText(_ n: NowPlayingInfo?) -> some View {
        VStack(spacing: 0) {
            Nano7MarqueeText(text: n?.artist ?? "", bold: true, size: 16, color: Color(white: 0.75), width: 228,
                             alignment: .center, trigger: marquee)
                .frame(height: 17)
            Nano7MarqueeText(text: n?.title ?? "", bold: true, size: 16, color: .white, width: 228,
                             alignment: .center, trigger: marquee)
                .frame(height: 17)
            Nano7MarqueeText(text: n?.album ?? "", bold: true, size: 16, color: Color(white: 0.75), width: 228,
                             alignment: .center, trigger: marquee)
                .frame(height: 17)
        }
        .lineLimit(1)
        .frame(width: 240, height: L.textBandHeight)
        .offset(y: L.textBandTop)
        .allowsHitTesting(false)
    }

    /// 使用者要求的擴充（非韌體；無韌體依據）：Apple Music 回報的音質變體才顯示，
    /// 拿不到資料（匯入檔案、離線、查不到目錄）時不顯示。
    private func audioQualityLabels(_ n: NowPlayingInfo?) -> [String] {
        var variants = n?.audioVariants
        #if DEBUG
        // Screenshot fixture only: `-nano7DemoAudioVariants lossless,dolby-atmos`.
        if let demo = UserDefaults.standard.string(forKey: "nano7DemoAudioVariants") {
            variants = demo.split(separator: ",").compactMap { PlayerAudioVariant(rawValue: String($0)) }
        }
        #endif
        guard let variants else { return [] }
        let zh = Nano7Assets.shared.language == "zh_TW"
        var labels: [String] = []
        if variants.contains(where: { $0 == .lossless || $0 == .hiResLossless }) {
            labels.append(zh ? "無損" : "Lossless")
        }
        if variants.contains(.dolbyAtmos) {
            labels.append(zh ? "杜比全景聲" : "Dolby Atmos")
        }
        return labels
    }

    @ViewBuilder
    private func artwork(_ n: NowPlayingInfo?) -> some View {
        if let image = playback.localArtwork {
            Image(uiImage: image).resizable().scaledToFill()
        } else {
            // Fetched on demand and cached in memory and on disk (ticket H).
            Nano7ArtworkImage(url: n?.artworkURL) { placeholder }
        }
    }

    /// The firmware's no-artwork picture (`n7_1262`, 240x240).
    private var placeholder: some View {
        N7Image(index: 1262, width: 240, height: 240)
    }

    private func overlay(_ n: NowPlayingInfo, at date: Date) -> some View {
        let t = scrub ?? playback.elapsedForDisplay(at: date)
        let fraction = n.duration > 0 ? t / n.duration : 0
        let top = L.artworkTop
        let a = Nano7Assets.shared
        return ZStack(alignment: .topLeading) {
            N7Image(index: L.overlayImage, width: 240, height: L.overlayHeight).nano7Metal(.overlay, height: L.overlayHeight)
            if let k = playback.trackNumber {
                // Guide p.18 figure: "3 / 14", "00:46", "-03:11" are 36, 37, 39 px of ink =
                // Helvetica Bold 14 (35, 36, 40); the remaining time's advance ends at x 226 (ink 223 for "-03:11", 226 for p.20's "-53:05").
                Text(String(format: a.string(0x0dad_0cd6, "%d of %d"), k.index, k.count))
                    .nano7Text(bold: true, size: 14, color: Color(white: 0.8))
                    .fixedSize()
                    .frame(width: 240, height: 16)
                    .offset(y: L.trackCountCenterY - top - 8)
            }
            // 使用者要求的擴充（非韌體；無韌體依據）：無損／杜比全景聲標示。只在控制列顯示時
            // 出現，置中在經過時間與剩餘時間之間的空白（同一列），用專輯行的灰色、粗體 9。
            // 三行文字區只比三行字高 9 px，上下各 4.5 px，放不下這行字，所以不放在那裡。
            let quality = audioQualityLabels(n)
            if !quality.isEmpty {
                Text(quality.joined(separator: " · "))
                    .nano7Text(bold: true, size: 9, color: Color(white: 0.75))
                    .lineLimit(1)
                    .fixedSize()
                    .frame(width: 240, height: 16)
                    .offset(y: L.timeCenterY - top - 8)
                    .allowsHitTesting(false)
            }
            Text(PlayerTrackTime.elapsed(t))
                .nano7Text(bold: true, size: 14, color: .white)
                .fixedSize()
                .frame(height: 16)
                .offset(x: 10, y: L.timeCenterY - top - 8)
            Text(PlayerTrackTime.remaining(elapsed: t, duration: n.duration))
                .nano7Text(bold: true, size: 14, color: .white)
                .fixedSize()
                .frame(width: 216, height: 16, alignment: .trailing)
                .offset(x: 10, y: L.timeCenterY - top - 8)
            scrubber(n, fraction: fraction)
                .offset(y: L.scrubberCenterY - top - 22.5)
            secondRow
                .offset(y: L.secondRowCenterY - top - 22)
        }
        .frame(width: 240, height: L.overlayHeight, alignment: .topLeading)
    }

    private func scrubber(_ n: NowPlayingInfo, fraction: Double) -> some View {
        Nano7SliderTrack(fraction: fraction, knob: scrubber == nil ? 1352 : 1353)
            .accessibilityElement()
            .accessibilityLabel(Nano7Assets.shared.string(0x0dad_0b16, "Track position"))
            .accessibilityValue(PlayerTrackTime.elapsed(scrub ?? playback.elapsedForDisplay(at: .now)))
            // Guide: drag the playhead; slide the finger down for finer steps (Core `PlayerScrubber`).
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard n.duration > 0 else { return }
                        Nano7ControlDrag.isActive = true
                        if scrubber == nil {
                            scrubber = PlayerScrubber(value: playback.elapsedForDisplay(at: .now), duration: n.duration,
                                                     trackWidth: PlayerSliderGeometry().width - 14,
                                                     startX: v.startLocation.x)
                        }
                        scrub = scrubber?.move(x: v.location.x, below: v.location.y - 45)
                    }
                    .onEnded { _ in
                        Nano7ControlDrag.isActive = false
                        if let s = scrub { playback.seek(to: s) }
                        scrub = nil
                        scrubber = nil
                    }
            )
    }

    /// Repeat, Genius, shuffle, track list (guide: "Tap the screen to show these controls").
    private var secondRow: some View {
        let a = Nano7Assets.shared
        let x = L.secondRowX
        let rep = playback.repeatMode
        return ZStack(alignment: .topLeading) {
            Button { playback.cycleRepeat() } label: { Nano7MetalIcon(index: rep.imageIndex) }
                .accessibilityLabel(a.string(rep.accessibilityKey, rep.accessibilityEnglish))
                .offset(x: x[0])
            Button { startGenius() } label: { Nano7MetalIcon(index: 1342) }
                .accessibilityLabel(a.string(0x0dad_0cf9, "Double-tap to create a Genius playlist"))
                .offset(x: x[1])
            Button { playback.toggleShuffle() } label: { Nano7MetalIcon(index: PlayerShuffleButton.imageIndex(on: playback.shuffle)) }
                .accessibilityLabel(a.string(PlayerShuffleButton.accessibilityKey(on: playback.shuffle),
                                             playback.shuffle ? "Shuffle, On" : "Shuffle, Off"))
                .offset(x: x[2])
            // Track list: slides in the backside `Touch_NowPlaying_Screen_AlbumList`.
            Button { flip() } label: { Nano7MetalIcon(index: 1345) }
                .accessibilityLabel(a.string(0x0dad_0cf0, "Track Listing"))
                .offset(x: x[3])
        }
        .buttonStyle(.plain)
        .frame(width: 240, height: 44, alignment: .topLeading)
    }

    private func transport(_ n: NowPlayingInfo?) -> some View {
        let a = Nano7Assets.shared
        let y = canvasHeight - L.transportCenterFromBottom
        let cx = L.transportCenterX
        return ZStack(alignment: .topLeading) {
            // Guide: tap ⏮ to start over, twice for the previous song; touch and hold
            // ⏮ / ⏭ to rewind / fast-forward (Core `PlayerPreviousButton`, `PlayerScan`).
            Nano7ScanButton(direction: .backward, playback: playback,
                            accessibilityLabel: a.string(0x0dad_0ce6, "Previous track")) {
                playback.previous()
            } label: { Nano7MetalIcon(index: 1317).frame(width: 79, height: 70) }
                .offset(x: cx[0] - 39.5, y: y - 35)
            Button { playback.togglePlayPause() } label: {
                Nano7MetalIcon(index: n?.isPlaying == true ? 1320 : 1319).frame(width: 81, height: 70)
            }
            .accessibilityLabel(n?.isPlaying == true ? a.string(0x0dad_0cec, "Pause") : a.string(0x0dad_0ceb, "Play"))
            .buttonStyle(Nano7IconPressStyle())
            .offset(x: cx[1] - 40.5, y: y - 35)
            Nano7ScanButton(direction: .forward, playback: playback,
                            accessibilityLabel: a.string(0x0dad_0ce8, "Next track")) {
                playback.skipForward()
            } label: { Nano7MetalIcon(index: 1318).frame(width: 78, height: 70) }
                .offset(x: cx[2] - 39, y: y - 35)
        }
        .frame(width: 240, height: canvasHeight, alignment: .topLeading)
    }
}

/// Now Playing's front (artwork) and back (track list). The OS slides the back in from
/// the right over the still front and out to the right again
/// (`Touch_NowPlaying_Backside_Transitions`, Core `Nano7Transitions.trackListSlide`).
struct Nano7SlideCard<Front: View, Back: View>: View, Animatable {
    /// 0 = front, 1 = back.
    var progress: Double
    let distance = Nano7Transitions.trackListSlide.distance
    // Stored views, not closures: a closure-holding view was not redrawn when the
    // track list arrived.
    let frontView: Front
    let backView: Back

    init(progress: Double, @ViewBuilder front: () -> Front, @ViewBuilder back: () -> Back) {
        self.progress = progress
        frontView = front()
        backView = back()
    }

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        if progress <= 0 {
            frontView
        } else if progress >= 1 {
            backView
        } else {
            ZStack(alignment: .topLeading) {
                frontView
                backView.offset(x: distance * (1 - progress))
            }
            .frame(width: 240, alignment: .topLeading)
            .clipped()
        }
    }
}

/// A firmware slider track: empty `n7_1346`/`1348`/`1347`, filled `n7_1349`/`1351`,
/// knob centred on the end of the fill. 240 wide, 45 tall, track centred.
struct Nano7SliderTrack: View {
    let fraction: Double
    let knob: Int
    /// The track's span; the video player's 432-wide overlay uses its own (Core `PlayerSliderGeometry`).
    var geometry: PlayerSliderGeometry = PlayerSliderGeometry()
    var containerWidth: Double = 240

    var body: some View {
        let g = geometry
        let kx = g.knobX(fraction)
        ZStack(alignment: .topLeading) {
            N7Image(index: 1346).offset(x: g.minX, y: 17.5)
            N7Image(index: 1348, width: g.width - 14, height: 10).offset(x: g.minX + 7, y: 17.5)
            N7Image(index: 1347).offset(x: g.maxX - 7, y: 17.5)
            N7Image(index: 1349).offset(x: g.minX, y: 17.5)
            N7Image(index: 1351, width: max(0, kx - g.minX - 7), height: 10).offset(x: g.minX + 7, y: 17.5)
            Nano7MetalLayer(part: .track(fill: kx - g.minX), size: CGSize(width: g.width, height: 10))
                .offset(x: g.minX, y: 17.5)
            Nano7MetalKnob(firmwareIndex: knob).offset(x: kx - 22.5)
        }
        .frame(width: containerWidth, height: 45, alignment: .topLeading)
        .contentShape(.rect)
    }
}

/// Now Playing's transport buttons darken while pressed (not measured: the emulator had
/// no music to play).
struct Nano7IconPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.brightness(configuration.isPressed ? -0.25 : 0)
    }
}

/// Now Playing's volume slider (guide figure: under the song controls). On a device an
/// unseen `MPVolumeView` lies over the drawn slider and takes the touches, so it moves the
/// system volume and follows the side buttons while the knob keeps its live reflection.
/// The simulator has no system volume, so it draws the same slider at the session's
/// output volume.
struct Nano7VolumeSlider: View {
    #if !targetEnvironment(simulator)
    @State private var volume = Double(AVAudioSession.sharedInstance().outputVolume)
    @State private var dragging = false
    @State private var mirrored = true
    #endif

    var body: some View {
        #if targetEnvironment(simulator)
        Nano7SimulatorVolume()
        #else
        ZStack(alignment: .topLeading) {
            if mirrored {
                Nano7SliderTrack(fraction: volume, knob: dragging ? 1353 : 1352)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            Nano7SystemVolume(volume: $volume, dragging: $dragging, mirrored: $mirrored)
                .frame(width: PlayerSliderGeometry().width, height: 45)
                .offset(x: PlayerSliderGeometry().minX)
                .frame(width: 240, height: 45, alignment: .leading)
                .accessibilityLabel(Nano7Assets.shared.string(0x0dad_0b17, "Volume control"))
        }
        .frame(width: 240, height: 45, alignment: .topLeading)
        #endif
    }
}

#if targetEnvironment(simulator)
/// The simulator has no system volume slider. The drawn bar still follows `outputVolume`.
private struct Nano7SimulatorVolume: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            Nano7SliderTrack(fraction: Double(AVAudioSession.sharedInstance().outputVolume), knob: 1352)
        }
        .accessibilityLabel(Nano7Assets.shared.string(0x0dad_0b17, "Volume control"))
    }
}
#endif

#if !targetEnvironment(simulator)
private struct Nano7SystemVolume: UIViewRepresentable {
    @Binding var volume: Double
    @Binding var dragging: Bool
    @Binding var mirrored: Bool

    func makeUIView(context: Context) -> Nano7VolumeView {
        let v = Nano7VolumeView(frame: .zero)
        v.onChange = { value, down in
            if volume != value { volume = value }
            if dragging != down { dragging = down }
        }
        v.onUnmirrored = { mirrored = false }
        v.dress()
        return v
    }

    func updateUIView(_ view: Nano7VolumeView, context: Context) {}
}

private final class Nano7VolumeView: MPVolumeView {
    var onChange: ((Double, Bool) -> Void)?
    var onUnmirrored: (() -> Void)?
    private weak var slider: UISlider?
    private var observers: [NSKeyValueObservation] = []
    private var down = false
    private var dressed = false

    private static func find(_ v: UIView) -> UISlider? {
        for s in v.subviews {
            if let s = s as? UISlider ?? find(s) { return s }
        }
        return nil
    }

    func dress() {
        guard !dressed else { return }
        guard let s = Self.find(self) else { return }
        dressed = true
        slider = s
        let clear = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { _ in }
        setMinimumVolumeSliderImage(clear, for: .normal)
        setMaximumVolumeSliderImage(clear, for: .normal)
        // As wide as the track's two caps, so the thumb travels the same span as the drawn knob.
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 14, height: 40)).image { _ in }
        setVolumeThumbImage(thumb, for: .normal)
        setVolumeThumbImage(thumb, for: .highlighted)
        s.addTarget(self, action: #selector(pressed), for: .touchDown)
        s.addTarget(self, action: #selector(changed), for: .valueChanged)
        s.addTarget(self, action: #selector(released), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        observers = [
            s.observe(\.value, options: [.new]) { @Sendable [weak self] _, _ in
                Task { @MainActor in self?.report() }
            },
            AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.initial, .new]) { @Sendable [weak self] _, _ in
                Task { @MainActor in
                    self?.report(session: true)
                    // The slider follows the session a moment later.
                    try? await Task.sleep(for: .milliseconds(150))
                    self?.report()
                }
            },
        ]
    }

    override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect {
        guard dressed else { return super.volumeSliderRect(forBounds: bounds) }
        return bounds
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        dress()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { released(); return }
        dress()
        guard !dressed else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.dressed else { return }
            self.dress()
            if !self.dressed { self.showSystemSlider() }
        }
    }

    /// No slider to follow: the system view draws the firmware's track and knob itself.
    private func showSystemSlider() {
        dressed = true
        onUnmirrored?()
        #if DEBUG
        Nano7FrameCounter.shared.layout["volumeFallback"] = 1
        #endif
        let a = Nano7Assets.shared
        if let l = a.image(1349), let m = a.image(1351), let r = a.image(1350) {
            setMinimumVolumeSliderImage(Self.track(l, m, r), for: .normal)
        }
        if let l = a.image(1346), let m = a.image(1348), let r = a.image(1347) {
            setMaximumVolumeSliderImage(Self.track(l, m, r), for: .normal)
        }
        // Vector knob rendered for the canvas scale (~1.7) × the screen's 3×, so it is not
        // the 45-px bitmap blown up five times (Nano7MetalKnob).
        if let knob = Nano7MetalKnob.image(.volume, scale: 6) { setVolumeThumbImage(knob, for: .normal) }
        // While dragging: the halo knob 1353 (inferred from the two firmware states, not seen on a device).
        if let knob = Nano7MetalKnob.image(.scrubber, scale: 6) { setVolumeThumbImage(knob, for: .highlighted) }
    }

    @objc private func pressed() {
        down = true
        Nano7ControlDrag.isActive = true
        report()
    }

    @objc private func changed() { report() }

    @objc private func released() {
        guard down else { return }
        down = false
        Nano7ControlDrag.isActive = false
        report()
    }

    private func report(session: Bool = false) {
        guard let s = slider else { return }
        let span = max(0.001, s.maximumValue - s.minimumValue)
        var v = Double((s.value - s.minimumValue) / span)
        // Before it is on screen the slider may still read 0.
        if !down, session || window == nil { v = Double(AVAudioSession.sharedInstance().outputVolume) }
        #if DEBUG
        Nano7FrameCounter.shared.layout["volumeShown"] = v
        Nano7FrameCounter.shared.layout["volumeSlider"] = Double(s.value)
        #endif
        onChange?(v, down)
    }

    /// Left cap, 1-px middle, right cap → one resizable 15×10 track image.
    private static func track(_ l: UIImage, _ m: UIImage, _ r: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let img = UIGraphicsImageRenderer(size: CGSize(width: 15, height: 10), format: format).image { _ in
            l.draw(at: .zero)
            m.draw(in: CGRect(x: 7, y: 0, width: 1, height: 10))
            r.draw(at: CGPoint(x: 8, y: 0))
        }
        return img.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 7, bottom: 0, right: 7), resizingMode: .stretch)
    }
}
#endif

// MARK: - Shake to Shuffle

/// Settings › Music › Shake to Shuffle (on by default, guide). Firmware:
/// `HandleShakeShuffleSongsSelected`, `accelgesture.shake`, `Resources/Sounds/shake.wav`.
/// The accelerometer runs only while the app is active, the setting is on and the
/// screen is lit (guide: "When the screen is on"), at 30 Hz, and stops otherwise.
struct Nano7ShakeToShuffle: ViewModifier {
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    @AppStorage(PlayerMusicSettings.shakeToShuffleKey) private var enabled = PlayerMusicSettings.shakeToShuffleDefault
    @Environment(\.scenePhase) private var scenePhase
    @State private var monitor = ShakeMonitor()

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase == .active && enabled, initial: true) { _, on in
                if on {
                    monitor.start { shake() }
                } else {
                    monitor.stop()
                }
            }
            .onDisappear { monitor.stop() }
            #if DEBUG
            // `-nano7ShakeAfter 3`: one simulated shake 3 s after launch (the simulator
            // has no accelerometer; its Device › Shake is a UIKit event, not Core Motion).
            .task {
                let after = UserDefaults.standard.double(forKey: "nano7ShakeAfter")
                guard after > 0, enabled else { return }
                try? await Task.sleep(for: .seconds(after))
                shake()
            }
            #endif
    }

    private func shake() {
        #if NANO_QEMU
        // The real firmware is on the body's screen: the replica stays quiet.
        if BodyFirmware.shared.isOn(FaceSwitch.shared.face) { return }
        #endif
        Nano7ShakeSound.play()
        Task {
            // Nothing loaded: Shuffle All starts at once from the background index
            // with a lazy random order (no 50,000-song queue is built).
            await playback.shakeToShuffle {
                await accounts.library.songs()
            }
        }
    }
}

/// The firmware's shake sound (`NanoAssets7/Sounds/shake.wav`, not in git).
@MainActor
private enum Nano7ShakeSound {
    private static var player: AVAudioPlayer?

    static func play() {
        guard let url = Bundle.main.url(forResource: "NanoAssets7", withExtension: nil)?
            .appending(path: "Sounds/shake.wav") else { return }
        player = try? AVAudioPlayer(contentsOf: url)
        player?.play()
    }
}

extension View {
    func nano7ShakeToShuffle(playback: PlayerPlayback, accounts: MusicAccountModel, imported: ImportedSongStore) -> some View {
        modifier(Nano7ShakeToShuffle(playback: playback, accounts: accounts, imported: imported))
    }
}
