import MusicKit
import NanoOnWatchCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Library (the word `music`): the next level is another word stack — songs,
/// albums, artists, playlists, genres, composers. Choosing one makes it the
/// title and lists it with 22 pt rows and 44 pt square covers (6 pt corners).
/// The light follows the selected album's cover.
struct ClioLibraryView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.clioStackNamespace) private var stackNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.clioSlot) private var slot
    /// Apple TV: the remote's focus among the shared rows.
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    @State private var pager = ClioPager()
    /// Which page this is when pages stand side by side; nil draws all three
    /// levels in one place, as an upright iPhone does.
    var level: Level? = nil

    /// The words, one list, or one album's (artist's, playlist's) songs.
    enum Level { case words, list, tracks }

    private var trail: ClioLibraryTrail { runtime.libraryTrail }
    private var category: Int? {
        get { trail.category }
        nonmutating set { trail.category = newValue }
    }
    private var drill: Drill? {
        get { trail.drill }
        nonmutating set { trail.drill = newValue }
    }
    private var selectedAlbumID: String? {
        get { trail.selectedAlbumID }
        nonmutating set { trail.selectedAlbumID = newValue }
    }
    private var lightPalette: ClioLightPalette {
        get { trail.lightPalette }
        nonmutating set { trail.lightPalette = newValue }
    }
    private var lightSourceID: String {
        get { trail.lightSourceID }
        nonmutating set { trail.lightSourceID = newValue }
    }
    private var returnRow: String? {
        get { trail.returnRow }
        nonmutating set { trail.returnRow = newValue }
    }
    private var showBooklet: Bool {
        get { trail.showBooklet }
        nonmutating set { trail.showBooklet = newValue }
    }
    private var workPage: ClioWorkPage? {
        get { trail.workPage }
        nonmutating set { trail.workPage = newValue }
    }
    private var showSearch: Bool {
        get { trail.showSearch }
        nonmutating set { trail.showSearch = newValue }
    }
    private var lastSearchQuery: String? {
        get { trail.lastSearchQuery }
        nonmutating set { trail.lastSearchQuery = newValue }
    }
    private var categoryBeforeJump: Int? {
        get { trail.categoryBeforeJump }
        nonmutating set { trail.categoryBeforeJump = newValue }
    }

    struct Drill: Identifiable {
        var id: String
        var title: String
        var songs: [MusicEntry]
        var loading: Bool
        var albumSeed: String?
        /// Set for an album: its rows show the track number, and the artist
        /// only where it differs (the title above already names the album).
        var albumArtist: String? = nil
        /// The album, playlist or artist the list came from: quickplay keeps it.
        var source: MusicEntry? = nil
        /// Opened from a name in Now Playing: going back returns there.
        var returnsToNowPlaying = false
        /// Opened from Search: going back returns to Search with the previous query.
        var returnsToSearch = false
        /// Shown beside a list before anything in it was picked.
        var isPreview = false
        /// Not an album, artist or playlist: a list ClioPod made.
        var list: List? = nil

        enum List {
            /// Songs that go with one, and how often they were chosen anew.
            case similar(seed: MusicEntry, variation: UInt64)
            case mix
        }

        var isSimilar: Bool { if case .similar = list { true } else { false } }

        /// An album of classical music (at least half its songs): its page is
        /// set in the serif face. Playlists and artists stay in the sans face.
        var isClassical: Bool {
            albumArtist != nil && !songs.isEmpty && songs.filter(\.isClassical).count * 2 >= songs.count
        }
    }

    private var library: MusicLibraryModel { runtime.accounts.library }
    /// The lists that have something in them. The first six are always there.
    private var shown: [Int] {
        var list = Array(0..<6)
        if !library.compilations.isEmpty { list.append(6) }
        if !StarStore.shared.ratings.isEmpty || !StarStore.shared.old.isEmpty { list.append(7) }
        if !trail.mixes.isEmpty { list.append(8) }
        return list
    }

    private var categoryTitle: String {
        category.map(titleFor) ?? String(localized: "music")
    }

    private var lightKey: String {
        let revision = (runtime.accounts.current as? DeviceMusicBackend)?.artworkRevision ?? 0
        return "\(category ?? -1)|\(selectedAlbumID ?? "none")|\(drill?.id ?? "none")|\(revision)"
    }

    var body: some View {
        Group {
            if let level {
                spreadPage(level)
            } else {
                compactBody
            }
        }
        .onAppear {
            guard isRootPage else { return }
            trail.openFromSearch = { entry, query in
                categoryBeforeJump = category
                lastSearchQuery = query
                showSearch = false
                open(entry, albumSeed: entry.kind == .album ? entry.id : nil, returnsToSearch: true)
            }
        }
        .task {
            let backend = runtime.accounts.current
            if backend.kind == .device && backend.access == .needsAuthorization {
                await backend.authorize()
            }
        }
        // Fetch again when access changes (the first fetch can run before the
        // user answers the prompt) and after library edits.
        .task(id: runtime.accounts.current.access) { if isRootPage { library.refresh() } }
        .task(id: runtime.accounts.current.revision) { if isRootPage { library.refresh() } }
        .task(id: lightKey) { if isRootPage { await refreshLight() } }
        .task(id: runtime.libraryJump?.id) { if isRootPage { await openJump() } }
        .task(id: library.generation) {
            guard isRootPage, library.hasPublished else { return }
            trail.mixes = await library.mixes()
        }
        .task(id: runtime.libraryDrill?.id) {
            guard isRootPage, let new = runtime.libraryDrill else { return }
            runtime.libraryDrill = nil
            categoryBeforeJump = category
            navigate(forward: true) { drill = new }
        }
        .task(id: runtime.libraryEntry?.id) {
            guard isRootPage, let entry = runtime.libraryEntry else { return }
            runtime.libraryEntry = nil
            open(entry, albumSeed: entry.kind == .album ? entry.id : nil)
        }
        #if DEBUG
        .task {
            guard isRootPage else { return }
            if ClioDebug.searchQuery != nil { showSearch = true }
            if let delay = ClioDebug.searchAfter {
                try? await Task.sleep(for: .seconds(delay))
                showSearch = true
            }
            if category == nil, let c = ClioDebug.libraryCategory {
                openCategory(c)
                _ = await library.readyIndex()
                if c == 1, selectedAlbumID == nil { selectedAlbumID = library.albums.first?.id }
            }
        }
        #endif
        .onChange(of: category) { _, newValue in
            if newValue == 1, selectedAlbumID == nil {
                selectedAlbumID = library.albums.first?.id
            }
        }
    }

    /// Work done once for the library, not once for each page of it.
    private var isRootPage: Bool { level == nil || level == .words }

    // MARK: Side by side

    /// One level of the library as a page of its own. The lit row on the page
    /// before it is its title.
    @ViewBuilder
    private func spreadPage(_ level: Level) -> some View {
        let shownList = category ?? 1
        let anchors = level == .list ? indexAnchors(for: shownList) : []
        let title: String = switch level {
        case .words: String(localized: "music")
        case .list: titleFor(shownList)
        case .tracks: drill?.title ?? ""
        }
        let classical = level == .tracks && (drill?.isClassical ?? false)
        ZStack {
            ClioLight(palette: lightPalette, sourceID: lightSourceID)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ClioScreenTitle(title: title, classical: classical)
                            .padding(.bottom, ClioLayout.titleGap)
                        switch level {
                        case .words:
                            #if DEBUG
                            spreadWords.overlay { Rectangle().strokeBorder(Color.purple, lineWidth: 3) }
                            #else
                            spreadWords
                            #endif
                        case .list: categoryList(shownList)
                        case .tracks:
                            if let drill {
                                VStack(alignment: .leading, spacing: ClioLayout.titleGap) {
                                    albumHead(drill)
                                    drillContent(drill)
                                }
                                .id(drill.id)
                                .transition(.opacity)
                            }
                        }
                    }
                    .padding(.top, slot?.short == true ? 0 : ClioLayout.titleBelowBar)
                    .padding(.leading, ClioLayout.leading)
                    .padding(.trailing, anchors.isEmpty ? ClioLayout.leading : 30)
                    .padding(.bottom, ClioLayout.sectionGap)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    #if DEBUG
                    .clioProbe("libcontent-\(level)")
                    #endif
                }
                .modifier(ClioStartsAt(proxy: proxy) { start(on: level) })
                .environment(\.clioPlacedList, ClioPlacedList(name: place(level), places: runtime.places))
                .id("\(level)|\(level == .list ? shownList : 0)")
                .scrollIndicators(.hidden)
                .clioPageBar(title: title, classical: classical)
                #if !os(tvOS)
                .overlay(alignment: .trailing) {
                    if !anchors.isEmpty {
                        ClioAlphabetIndexBar(anchors: anchors) { proxy.scrollTo($0, anchor: .top) }
                    }
                }
                #endif
            }
        }
        #if os(iOS)
        .toolbar {
            if level == .words {
                ToolbarItem(placement: .primaryAction) { searchButton }
            }
        }
        #endif
        // Something is always beside the lit row: until one is picked, the
        // first album, artist or list.
        .task(id: "\(category ?? -1)|\(library.songs.count)|\(library.albums.count)") {
            guard level == .list else { return }
            if category == nil {
                category = 1
                trail.categoryIsPreview = true
            }
            if drill == nil { preview() }
        }
    }

    /// An album's cover with play and shuffle beside it, over its songs.
    @ViewBuilder
    private func albumHead(_ drill: Drill) -> some View {
        if drill.albumArtist != nil, let entry = drill.source, !drill.songs.isEmpty {
            let seed = ClioArtwork.seed(title: entry.title, artist: entry.artist)
            #if os(macOS)
            // A Mac column is 250–330 pt wide: a smaller cover leaves room for
            // Play and shuffle beside it.
            let side: CGFloat = slot?.short == true ? 60 : 64
            let headGap: CGFloat = 12
            #else
            let side: CGFloat = slot?.short == true ? 72 : 120
            let headGap: CGFloat = 16
            #endif
            HStack(alignment: .bottom, spacing: headGap) {
                Group {
                    if let real = cover(for: entry, seed: seed) { real } else {
                        ClioCoverView(seed: seed, cornerRadius: ClioLayout.coverSmallRadius)
                    }
                }
                .frame(width: side, height: side)
                .accessibilityHidden(true)
                ClioFilledButton(title: String(localized: "Play"), systemName: "play.fill", focusID: "lib:play") {
                    runtime.play(drill.songs, startAt: 0)
                    ClioQuickplay.shared.played(.music(entry))
                }
                ClioFilledButton(title: String(localized: "shuffle"), systemName: "shuffle", focusID: "lib:shuffle") {
                    runtime.play(drill.songs, startAt: Int.random(in: drill.songs.indices))
                    if !runtime.shuffleOn { runtime.toggleShuffle() }
                    ClioQuickplay.shared.played(.music(entry))
                }
                Spacer(minLength: 0)
                #if !PUBLIC_EDITION
                Button { showBooklet = true } label: {
                    Image(systemName: "book")
                        .font(.system(size: 19, weight: .medium))
                        .clioOnLight(.focus)
                        // The system's focus plate is light: the glyph on it is ink.
                        .environment(\.clioOnFocusPlate, tvFocusedID == "lib:booklet")
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .clioPressFadeStyle()
                .modifier(ClioTVRowFocus(id: "lib:booklet", binding: tvRowFocus))
                .accessibilityLabel(Text(String(localized: "Booklet")))
                #endif
            }
        }
    }

    /// The words on Home's lines, then QuickPlay in as many rows as it needs.
    private var spreadWords: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown, id: \.self) { index in
                ClioSpreadWord(title: titleFor(index), lit: (category ?? 1) == index,
                               height: slot?.rowHeight ?? 58,
                               focusID: "cat:\(index)") {
                    openCategory(index)
                }
            }
            #if os(tvOS)
            // The remote has no ⌘F or toolbar: Search is the last word on the page.
            ClioSpreadWord(title: String(localized: "search"), lit: false,
                           height: slot?.rowHeight ?? 58,
                           focusID: "search:row") {
                showSearch = true
            }
            #endif
            #if !PUBLIC_EDITION
            if slot?.onTable != true {
                ClioQuickplayGrid(runtime: runtime)
                    .padding(.top, slot?.short == true ? 12 : ClioLayout.sectionGap)
                    .id("clio-quickplay")
                    #if DEBUG
                    .clioProbe("qp-grid")
                    #endif
            }
            #endif
        }
    }

    /// The page beside a list nobody has touched yet.
    private func preview() {
        switch category ?? 1 {
        case 0:
            let song = library.songs.first { $0.id == runtime.playback.currentSong?.id } ?? library.songs.first
            if let song { showAlbum(of: song, preview: true) }
        case 1: library.albums.first.map { open($0, albumSeed: $0.id, preview: true) }
        case 2: library.artists.first.map { open($0, preview: true) }
        case 3: ClioPlaylists.shown(library).first.map { open($0, preview: true) }
        case 4: library.genres.first.map { open(group: $0, preview: true) }
        case 5: library.composers.first.map { open(group: $0, preview: true) }
        case 6: library.compilations.first.map { open(group: $0, preview: true) }
        case 8: trail.mixes.first.map { open(mix: $0, preview: true) }
        default: break
        }
    }

    /// A song's page is its album.
    private func showAlbum(of song: MusicEntry, preview: Bool = false) {
        guard level != nil else { return }
        trail.litSongID = song.id
        guard !song.album.isEmpty, let album = library.albums.first(where: {
            $0.title == song.album && ($0.artist.isEmpty || $0.artist == song.artist)
        }) ?? library.albums.first(where: { $0.title == song.album }) else { return }
        if drill?.source?.id != album.id { open(album, albumSeed: album.id, preview: true) }
    }

    private func isLit(_ id: String) -> Bool { level == .list && drill?.id == id }

    /// The lit row on a tracks page: on the Mac and TV the row the pointer or
    /// remote focused; the phone keeps its list-only light.
    private func trackLit(_ song: MusicEntry) -> Bool {
        #if os(iOS)
        level == .list && trail.litSongID == song.id
        #else
        trail.litSongID == song.id
        #endif
    }

    private var compactBody: some View {
        let anchors = indexAnchors(for: drill == nil ? category : nil)
        return ZStack {
            ClioLight(palette: lightPalette, sourceID: lightSourceID)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        titleBlock
                            .padding(.top, ClioLayout.titleBelowBar)
                        // An album opened from search has no list under it.
                        if let drill {
                            drillContent(drill)
                                .padding(.top, ClioLayout.titleGap)
                        } else if let category {
                            categoryList(category)
                                .padding(.top, ClioLayout.titleGap)
                        } else {
                            categoryStack
                                .padding(.top, ClioLayout.titleGap)
                        }
                    }
                    .padding(.leading, ClioLayout.leading)
                    .padding(.trailing, anchors.isEmpty ? ClioLayout.leading : 30)
                    .padding(.bottom, ClioLayout.contentBottom)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .modifier(ClioStartsAt(proxy: proxy) {
                    start(on: drill != nil ? .tracks : category != nil ? .list : .words)
                })
                .environment(\.clioPlacedList,
                             ClioPlacedList(name: place(drill == nil ? .list : .tracks), places: runtime.places))
                .clioPageBar(title: drill?.title ?? categoryTitle, classical: drill?.isClassical ?? false,
                             cover: headerCover)
                #if !os(tvOS)
                .overlay(alignment: .trailing) {
                    if !anchors.isEmpty {
                        ClioAlphabetIndexBar(anchors: anchors) { targetID in
                            proxy.scrollTo(targetID, anchor: .top)
                        }
                    }
                }
                #endif
            }
        }
        .id(pageKey)
        .zIndex(Double(depth))
        .transition(pager.transition(reduceMotion: reduceMotion))
        .clioPager(pager, reduceMotion: reduceMotion)
        .clioLocalBack(enabled: depth > 0 && !ClioPageChange.shared.zooms, action: goBack)
        .clioHidesBack(depth > 0)
        .transformEnvironment(\.clioHeaderBack) { if depth > 0 { $0 = goBack } }
        #if os(iOS)
        .toolbar {
            if depth > 0, !ClioPageChange.shared.zooms {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        goBack()
                    } label: {
                        Label(String(localized: "Back"), systemImage: "chevron.left")
                    }
                }
            }
            #if !PUBLIC_EDITION
            if drill?.albumArtist != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showBooklet = true
                    } label: {
                        Label(String(localized: "Booklet"), systemImage: "book")
                    }
                }
            }
            #endif
            if depth == 0 {
                ToolbarItem(placement: .primaryAction) { searchButton }
            }
        }
        #endif
    }

    /// The music page's top-right corner; ⌘F on a keyboard.
    private var searchButton: some View {
        Button {
            showSearch = true
        } label: {
            Label(String(localized: "search"), systemImage: "magnifyingglass")
        }
        // Off while search is open, so ⌘F there reaches the search page.
        #if !os(tvOS)
        .keyboardShortcut(showSearch ? nil : KeyboardShortcut("f", modifiers: .command))
        #endif
    }

    /// The list a page shows, for `ClioPlaces`.
    private func place(_ page: Level) -> String {
        page == .tracks ? "tracks|\(drill?.id ?? "")" : "\(page)|\(category ?? 1)"
    }

    /// Where a list built anew starts: the row just left, or lit beside its
    /// songs, in the middle; else the row that was at its top. By row, not by
    /// offset: a lazy list only guesses the height of rows it has not drawn,
    /// so an offset lands somewhere else.
    private func start(on page: Level) -> ((ScrollViewProxy) -> Void)? {
        #if DEBUG && os(tvOS)
        // QA screenshot hook (`-clioMTQuickplay YES` on the Apple TV): the
        // QuickPlay covers stand below the eight category words, off screen;
        // scroll them into view without a remote.
        if page == .words, UserDefaults.standard.bool(forKey: "clioMTQuickplay") {
            return { proxy in
                Task { @MainActor in
                    for delay in [1200, 1200, 1500] {
                        try? await Task.sleep(for: .milliseconds(delay))
                        withAnimation(nil) { proxy.scrollTo("clio-quickplay", anchor: .bottom) }
                    }
                }
            }
        }
        #endif
        guard page != .words else { return nil }
        let top = runtime.places.take(place(page))
        let lit = level == .list && drill?.isPreview == false ? drill?.id : nil
        if page == .list, let row = returnRow ?? lit {
            // Coming back, once: a second time would shift the row by the few
            // points the bar has changed since.
            var left = returnRow == nil ? Int.max : 1
            returnRow = nil
            let anchor = ClioZoom.shared.returnAnchor ?? .center
            return {
                guard left > 0 else { return }
                left -= 1
                $0.scrollTo(row, anchor: anchor)
            }
        }
        return top?.scroll
    }

    private var pageKey: String { drill?.id ?? category.map(String.init) ?? "library" }
    private var depth: Int { drill != nil ? 2 : category != nil ? 1 : 0 }
    /// Moves to another page. A new page starts at the top; going back
    /// returns to the rows that were on screen. A preview is filled in beside
    /// the list and takes the reader nowhere.
    private func navigate(forward: Bool, preview: Bool = false, _ change: @escaping () -> Void) {
        if !preview { runtime.places.forget() }
        if level != nil {
            // Beside each other, the next page is already there: only its
            // content changes, and the row moves if it is off screen.
            withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.curve(0.30)) { change() }
            if forward { runtime.spread.reveal(trail.chosenDepth, reduceMotion: reduceMotion) }
            return
        }
        ClioTurnstile.shared.turn(forward: forward) { change() }
    }

    /// An album's page has its cover for a header.
    private var headerCover: AnyView? {
        guard ClioPageChange.shared.zooms, let drill, drill.albumArtist != nil, let entry = drill.source else { return nil }
        let seed = ClioArtwork.seed(title: entry.title, artist: entry.artist)
        return cover(for: entry, seed: seed) ?? AnyView(ClioCoverView(seed: seed, cornerRadius: 0))
    }

    @ViewBuilder
    private var titleBlock: some View {
        if let drill {
            ClioScreenTitle(title: drill.title, classical: drill.isClassical, underHeader: true)
                .clioMatched(id: "clio-album-\(drill.id)",
                             namespace: stackNamespace, reduceMotion: reduceMotion)
        } else {
            ClioScreenTitle(title: categoryTitle)
                .clioMatched(id: category == nil ? "clio-word-music" : "clio-cat-\(category ?? 0)",
                             namespace: stackNamespace, reduceMotion: reduceMotion)
        }
    }

    private var categoryStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(shown, id: \.self) { index in
                let title = titleFor(index)
                ClioStackWordText(word: ClioStackWord(id: "\(index)", title: title),
                                  selected: false, focused: false) {
                    openCategory(index)
                }
                .clioMatched(id: "clio-cat-\(index)",
                             namespace: stackNamespace, reduceMotion: reduceMotion)
                .clioRise(index: index)
            }
        }
    }

    private func titleFor(_ index: Int) -> String {
        switch index {
        case 0: String(localized: "songs")
        case 1: String(localized: "albums")
        case 2: String(localized: "artists")
        case 3: String(localized: "playlists")
        case 4: String(localized: "genres")
        case 5: String(localized: "composers")
        case 6: String(localized: "compilations")
        case 7: String(localized: "rated")
        default: String(localized: "mixes")
        }
    }

    // MARK: Category lists

    @ViewBuilder
    private func categoryList(_ index: Int) -> some View {
        switch index {
        case 0:
            songList(library.songs)
        case 1:
            albumList
        case 2:
            entryList(library.artists, showCover: true) { entry in open(entry) }
        case 3:
            entryList(ClioPlaylists.shown(library), showCover: true) { entry in open(entry) }
        case 4:
            groupList(library.genres)
        case 5:
            groupList(library.composers)
        case 6:
            groupList(library.compilations)
        case 7:
            ClioRatedList(runtime: runtime, lit: level == .list ? trail.litSongID : nil) { showAlbum(of: $0) }
        default:
            ForEach(Array(trail.mixes.enumerated()), id: \.element.id) { index, mix in
                ClioListRow(title: mix.genreName, subtitle: mix.artists.prefix(3).joined(separator: ", "),
                            focusID: "row:\(index)",
                            onSelect: { open(mix: mix, preview: true) }) { open(mix: mix) }
                    .clioLitRow(isLit(mix.id))
                    .clioPlaced(mix.id)
                    .clioRise(index: index)
            }
        }
    }

    @ViewBuilder
    private var albumList: some View {
        if library.albums.isEmpty {
            emptyText(String(localized: "Nothing here yet"))
        } else if library.albums.count >= 20 {
            let sections = Self.cachedSections(tag: "albums", items: library.albums, title: \.title)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections) { section in
                    sectionHeader(section.letter)
                        .id("sec:\(section.letter)")
                    ForEach(section.items) { wrapped in
                        let entry = wrapped.item
                        let seed = ClioArtwork.seed(title: entry.title, artist: entry.artist)
                        ClioListRow(title: entry.title,
                                    subtitle: entry.artist.isEmpty ? nil : entry.artist,
                                    coverSeed: seed, cover: cover(for: entry, seed: seed),
                                    focusID: "row:\(wrapped.index)",
                                    onSelect: {
                                        selectedAlbumID = entry.id
                                        open(entry, albumSeed: seed, preview: true)
                                    }) {
                            selectedAlbumID = entry.id
                            open(entry, albumSeed: seed)
                        }
                        .clioLitRow(isLit(entry.id))
                        .clioPlaced(entry.id)
                        .clioMatched(id: "clio-album-\(entry.id)",
                                     namespace: stackNamespace, reduceMotion: reduceMotion)
                    }
                }
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(library.albums.enumerated()), id: \.element.id) { index, entry in
                    let seed = ClioArtwork.seed(title: entry.title, artist: entry.artist)
                    ClioListRow(title: entry.title,
                                subtitle: entry.artist.isEmpty ? nil : entry.artist,
                                coverSeed: seed, cover: cover(for: entry, seed: seed),
                                focusID: "row:\(index)",
                                onSelect: {
                                    selectedAlbumID = entry.id
                                    open(entry, albumSeed: seed, preview: true)
                                }) {
                        selectedAlbumID = entry.id
                        open(entry, albumSeed: seed)
                    }
                    .clioLitRow(isLit(entry.id))
                    .clioPlaced(entry.id)
                    .clioMatched(id: "clio-album-\(entry.id)",
                                 namespace: stackNamespace, reduceMotion: reduceMotion)
                    .clioRise(index: index)
                }
            }
        }
    }

    @ViewBuilder
    private func songList(_ songs: [MusicEntry]) -> some View {
        if songs.count > 1 {
            ClioFilledButton(title: String(localized: "shuffle"), systemName: "shuffle", focusID: "lib:songs") { runtime.playShuffled(songs) }
        }
        if songs.isEmpty {
            emptyText(String(localized: "No songs yet"))
        } else if songs.count >= 20 {
            let sections = Self.cachedSections(tag: "songs", items: songs, title: \.title)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections) { section in
                    sectionHeader(section.letter)
                        .id("sec:\(section.letter)")
                    ForEach(section.items) { wrapped in
                        let song = wrapped.item
                        ClioListRow(title: song.title,
                                    subtitle: [song.artist, song.album].filter { !$0.isEmpty }.joined(separator: "  "),
                                    classical: song.isClassical,
                                    focusID: "row:\(wrapped.index)",
                                    onSelect: { showAlbum(of: song) }) {
                            runtime.play(sections.flatMap { $0.items.map(\.item) }, startAt: wrapped.index)
                            ClioQuickplay.shared.played(.music(song))
                            showAlbum(of: song)
                        }
                        .clioLitRow(level == .list && trail.litSongID == song.id)
                        .clioPlaced(song.id)
                        .contextMenu { ClioSongMenuItems(entry: song, runtime: runtime) }
                    }
                }
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                    ClioListRow(title: song.title,
                                subtitle: [song.artist, song.album].filter { !$0.isEmpty }.joined(separator: "  "),
                                classical: song.isClassical,
                                focusID: "row:\(index)",
                                onSelect: { showAlbum(of: song) }) {
                        runtime.play(songs, startAt: index)
                        ClioQuickplay.shared.played(.music(song))
                        showAlbum(of: song)
                    }
                    .clioLitRow(level == .list && trail.litSongID == song.id)
                    .clioPlaced(song.id)
                    .contextMenu { ClioSongMenuItems(entry: song, runtime: runtime) }
                    .clioRise(index: index)
                }
            }
        }
    }

    @ViewBuilder
    private func entryList(_ entries: [MusicEntry], showCover: Bool,
                           action: @escaping (MusicEntry) -> Void) -> some View {
        if entries.isEmpty {
            emptyText(String(localized: "Nothing here yet"))
        } else if entries.count >= 20 {
            let sections = Self.cachedSections(tag: "entries", items: entries, title: \.title)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections) { section in
                    sectionHeader(section.letter)
                        .id("sec:\(section.letter)")
                    ForEach(section.items) { wrapped in
                        let entry = wrapped.item
                        let seed = ClioArtwork.seed(title: entry.title, artist: entry.artist)
                        ClioListRow(title: entry.title,
                                    coverSeed: showCover ? seed : nil,
                                    cover: showCover ? cover(for: entry, seed: seed) : nil,
                                    focusID: "row:\(wrapped.index)",
                                    onSelect: { open(entry, preview: true) }) {
                            action(entry)
                        }
                        .clioLitRow(isLit(entry.id))
                        .clioPlaced(entry.id)
                        .contextMenu { ClioSongMenuItems(entry: entry, runtime: runtime) }
                    }
                }
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    let seed = ClioArtwork.seed(title: entry.title, artist: entry.artist)
                    ClioListRow(title: entry.title,
                                coverSeed: showCover ? seed : nil,
                                cover: showCover ? cover(for: entry, seed: seed) : nil,
                                focusID: "row:\(index)",
                                onSelect: { open(entry, preview: true) }) {
                        action(entry)
                    }
                    .clioLitRow(isLit(entry.id))
                    .clioPlaced(entry.id)
                    .contextMenu { ClioSongMenuItems(entry: entry, runtime: runtime) }
                    .clioRise(index: index)
                }
            }
        }
    }

    @ViewBuilder
    private func groupList(_ groups: [PlayerIndexedGroup]) -> some View {
        if groups.isEmpty {
            emptyText(String(localized: "Nothing here yet"))
        } else if groups.count >= 20 {
            let sections = Self.cachedSections(tag: "groups", items: groups, title: \.title)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(sections) { section in
                    sectionHeader(section.letter)
                        .id("sec:\(section.letter)")
                    ForEach(section.items) { wrapped in
                        let group = wrapped.item
                        ClioListRow(title: group.title,
                                    subtitle: group.isUnknown ? nil : String(localized: "\(group.songCount) songs"),
                                    focusID: "row:\(wrapped.index)",
                                    onSelect: { open(group: group, preview: true) }) {
                            open(group: group)
                        }
                        .clioLitRow(isLit(group.id))
                        .clioPlaced(group.id)
                    }
                }
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    ClioListRow(title: group.title,
                                subtitle: group.isUnknown ? nil : String(localized: "\(group.songCount) songs"),
                                focusID: "row:\(index)",
                                onSelect: { open(group: group, preview: true) }) {
                        open(group: group)
                    }
                    .clioLitRow(isLit(group.id))
                    .clioPlaced(group.id)
                    .clioRise(index: index)
                }
            }
        }
    }

    private struct IndexedItem<T: Identifiable>: Identifiable {
        let index: Int
        let item: T
        var id: T.ID { item.id }
    }

    private typealias LetterSection<T> = AlphabetIndex.Section<T>

    @MainActor private static var sectionCache: [String: Any] = [:]

    /// Changes when any row does: the sections hold the entries themselves.
    @MainActor
    private static func cachedSections<T: Identifiable>(tag: String, items: [T], title: (T) -> String) -> [LetterSection<IndexedItem<T>>] {
        var hasher = Hasher()
        for item in items {
            hasher.combine(item.id)
            hasher.combine(title(item))
        }
        let key = "\(tag)|\(items.count)|\(hasher.finalize())"
        if let hit = sectionCache[key] as? [LetterSection<IndexedItem<T>>] { return hit }
        // Numbered down the sections, in the order the list shows and plays.
        var index = 0
        let built = AlphabetIndex.sections(items, title: title).map { section in
            LetterSection(letter: section.letter, items: section.items.map { item in
                defer { index += 1 }
                return IndexedItem(index: index, item: item)
            })
        }
        if sectionCache.count > 12 { sectionCache.removeAll() }
        sectionCache[key] = built
        return built
    }

    private func sectionHeader(_ letter: String) -> some View {
        Text(letter)
            .font(ClioType.note13())
            .fontWeight(.semibold)
            .clioOnLight(.glow)
            .padding(.top, 14)
            .padding(.bottom, 2)
            .clioPlaced("sec:\(letter)")
            .accessibilityAddTraits(.isHeader)
    }

    /// What an empty list says: still fetching, access off, or truly empty.
    @ViewBuilder
    private func emptyText(_ text: String) -> some View {
        let backend = runtime.accounts.current
        if backend.access == .denied {
            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "Music access is off."))
                    .font(ClioType.row22())
                    .clioOnLight(.secondary)
                ClioFilledButton(title: String(localized: "open settings")) {
                    #if os(iOS)
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                    #elseif os(macOS)
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
                        NSWorkspace.shared.open(url)
                    }
                    #endif
                }
            }
            .padding(.top, 12)
        } else if library.isRefreshing || backend.access == .authorizing
                    || backend.access == .needsAuthorization || !library.hasPublished {
            Text(String(localized: "Loading…"))
                .font(ClioType.body17())
                .clioOnLight(.glow)
                .padding(.top, 12)
        } else {
            Text(text)
                .font(ClioType.row22())
                .clioOnLight(.glow)
                .padding(.top, 12)
        }
    }

    /// The real cover from the music library when there is one.
    private func cover(for entry: MusicEntry, seed: String) -> AnyView? {
        guard let backend = runtime.accounts.current as? DeviceMusicBackend,
              let artwork = backend.artwork(for: entry) else { return nil }
        return AnyView(ClioArtworkCover(artwork: artwork, seed: seed))
    }

    @ViewBuilder
    private func drillContent(_ drill: Drill) -> some View {
        if drill.loading {
            Text(String(localized: "Loading…"))
                .font(ClioType.body17())
                .clioOnLight(.glow)
                .padding(.top, 12)
        } else if drill.songs.isEmpty {
            emptyText(drill.isSimilar ? String(localized: "Your library has too few songs like this one.")
                                      : String(localized: "No songs yet"))
        } else {
            // A classical work's movements are one group: the work's name
            // plays it from the first movement, and nothing else plays
            // between or after them.
            let sections = ClassicalGrouping.sections(drill.songs, info: { $0.classicalInfo })
            LazyVStack(alignment: .leading, spacing: 0) {
                if level == nil || drill.albumArtist == nil { ClioDrillActions(drill: drill, runtime: runtime) }
                ForEach(sections) { section in
                    if let work = section.info {
                        workGroup(work, section: section, drill: drill)
                    } else {
                        ForEach(placed(section)) { row in
                            songRow(row.song, index: row.id.place, drill: drill)
                                .clioPlaced(row.id)
                        }
                    }
                }
            }
        }
    }

    /// A song and its place in the opened list. A playlist can hold a song
    /// twice, and a lazy list leaves a row blank when two share an ID.
    private struct PlacedSong: Identifiable {
        nonisolated struct ID: Hashable, Sendable { let place: Int, song: String }
        let id: ID
        let song: MusicEntry
    }

    private func placed(_ section: ClassicalSection<MusicEntry>) -> [PlacedSong] {
        section.items.enumerated().map { PlacedSong(id: .init(place: section.id + $0, song: $1.id), song: $1) }
    }

    private func songRow(_ song: MusicEntry, index: Int, drill: Drill) -> some View {
        let subtitle: String? = if let albumArtist = drill.albumArtist {
            song.artist == albumArtist ? nil : song.artist
        } else {
            [song.artist, song.album].filter { !$0.isEmpty }.joined(separator: "  ")
        }
        return ClioListRow(title: song.title,
                           subtitle: subtitle,
                           leading: drill.albumArtist != nil ? song.trackNumber.map(String.init) : nil,
                           classical: drill.isClassical || song.isClassical,
                           focusID: "track:\(song.id)",
                           onSelect: { trail.litSongID = song.id }) {
            runtime.play(drill.songs, startAt: index)
            ClioQuickplay.shared.played(.music(drill.source ?? song))
        }
        .clioLitRow(trackLit(song))
        .contextMenu { ClioSongMenuItems(entry: song, runtime: runtime) }
        .clioRise(index: index)
    }

    /// A mix comes in a new order every time it is opened.
    private func open(mix: PlayerGeniusMix, preview: Bool = false) {
        navigate(forward: true, preview: preview) {
            drill = Drill(id: mix.id, title: mix.genreName, songs: mix.songs.shuffled(), loading: false, albumSeed: nil,
                          isPreview: preview, list: .mix)
        }
    }

    /// The work, its composer, its movements (I, II, III…), and a way to the
    /// same work in other recordings.
    @ViewBuilder
    private func workGroup(_ work: ClassicalInfo, section: ClassicalSection<MusicEntry>, drill: Drill) -> some View {
        // On a composer's own page the composer is known; who plays tells two
        // recordings of one work apart.
        let artist = section.items[0].artist
        ClioListRow(title: work.work,
                    subtitle: work.composer == drill.title && !artist.isEmpty ? artist : work.composer,
                    trailing: String(localized: "\(section.items.count) movements"),
                    classical: true) {
            runtime.playWork(section.items)
            ClioQuickplay.shared.played(.music(drill.source ?? section.items[0]))
        }
        .accessibilityHint(Text(String(localized: "Plays the work from the first movement")))
        .clioRise(index: section.id)
        ForEach(placed(section)) { row in
            let song = row.song
            let c = song.classicalInfo
            ClioListRow(title: c?.movementName ?? song.title,
                        leading: c?.movementNumber.map { ClioClassicalText.roman($0) },
                        classical: true) {
                runtime.play(drill.songs, startAt: row.id.place)
                ClioQuickplay.shared.played(.music(drill.source ?? song))
            }
            .padding(.leading, 16)
            .clioPlaced(row.id)
            .clioRise(index: row.id.place + 1)
        }
        ClioFilledButton(title: String(localized: "other recordings")) {
            workPage = ClioWorkPage(work: work, album: drill.title)
        }
        .padding(.leading, 16)
        .padding(.bottom, 8)
    }

    // MARK: A–Z quick index

    /// The index's `(letter, header ID)` pairs, for a category with enough rows.
    private func indexAnchors(for categoryIndex: Int?) -> [(letter: String, targetID: String)] {
        guard let categoryIndex else { return [] }
        let found: [String]
        switch categoryIndex {
        case 0: found = letters(tag: "songs", library.songs, title: \.title)
        case 1: found = letters(tag: "albums", library.albums, title: \.title)
        case 2: found = letters(tag: "entries", library.artists, title: \.title)
        case 3: found = letters(tag: "entries", ClioPlaylists.shown(library), title: \.title)
        case 4: found = letters(tag: "groups", library.genres, title: \.title)
        case 5: found = letters(tag: "groups", library.composers, title: \.title)
        case 6: found = letters(tag: "groups", library.compilations, title: \.title)
        default: found = []
        }
        return found.count >= 4 ? found.map { ($0, "sec:\($0)") } : []
    }

    private func letters<T: Identifiable>(tag: String, _ items: [T], title: (T) -> String) -> [String] {
        items.count >= 20 ? Self.cachedSections(tag: tag, items: items, title: title).map(\.letter) : []
    }

    // MARK: Actions

    private func openCategory(_ index: Int) {
        navigate(forward: true) {
            category = index
            trail.categoryIsPreview = false
            if level != nil { drill = nil }
            if index == 1, selectedAlbumID == nil {
                selectedAlbumID = library.albums.first?.id
            }
        }
    }

    private func open(_ entry: MusicEntry, albumSeed: String? = nil, returnsToSearch: Bool = false,
                      preview: Bool = false) {
        // Library albums and artists are already indexed in memory: open them
        // instantly instead of calling MusicKit's `.with([.tracks/.albums])`,
        // which can hang on networks where iTunesCloud bag refresh stalls.
        if level == nil { ClioZoom.shared.opensCover = entry.kind == .album }
        if entry.isLibrary && (entry.kind == .artist || entry.kind == .album) {
            let localSongs: [MusicEntry]
            if entry.kind == .artist {
                localSongs = library.songs
                    .filter { $0.artist.compare(entry.title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
                    .sorted { ($0.album, $0.discNumber ?? 1, $0.trackNumber ?? 0) < ($1.album, $1.discNumber ?? 1, $1.trackNumber ?? 0) }
            } else {
                localSongs = library.songs
                    .filter {
                        $0.album.compare(entry.title, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
                            && (entry.artist.isEmpty || $0.artist.compare(entry.artist, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame)
                    }
                    .sorted { ($0.discNumber ?? 1, $0.trackNumber ?? 0, $0.title) < ($1.discNumber ?? 1, $1.trackNumber ?? 0, $1.title) }
            }
            if !localSongs.isEmpty {
                navigate(forward: true, preview: preview) {
                    drill = Drill(id: entry.id, title: entry.title, songs: localSongs, loading: false, albumSeed: albumSeed,
                                  albumArtist: entry.kind == .album ? entry.artist : nil, source: entry,
                                  returnsToSearch: returnsToSearch, isPreview: preview)
                    if albumSeed != nil { selectedAlbumID = entry.id }
                    if !returnsToSearch, category == nil, entry.kind == .album { category = 1 }
                }
                return
            }
        }
        navigate(forward: true, preview: preview) {
            drill = Drill(id: entry.id, title: entry.title, songs: [], loading: true, albumSeed: albumSeed,
                          albumArtist: entry.kind == .album ? entry.artist : nil, source: entry,
                          returnsToSearch: returnsToSearch, isPreview: preview)
            if albumSeed != nil { selectedAlbumID = entry.id }
            // The two-column layout lists albums before any category is
            // picked; name it, so folding to one column keeps this album.
            if !returnsToSearch, category == nil, entry.kind == .album { category = 1 }
        }
        Task {
            await ClioTurnstile.shared.settled()
            let backend = runtime.accounts.current
            var list = (try? await backend.children(of: entry)) ?? []
            if entry.kind == .artist {
                var songs: [MusicEntry] = []
                // An artist's albums can come back twice (the same album under
                // two library IDs): keep each track once across them.
                var seen = Set<String>()
                for album in list.prefix(12) {
                    guard drill?.id == entry.id else { return }
                    let batch = ((try? await backend.children(of: album)) ?? []).filter { $0.kind == .song }
                    var added = false
                    for song in batch {
                        let key = [song.title, song.artist, song.album, String(song.trackNumber ?? 0),
                                   String((song.durationMs ?? 0) / 1000)].joined(separator: "\u{1F}")
                        if seen.insert(key).inserted {
                            songs.append(song)
                            added = true
                        }
                    }
                    if added, drill?.id == entry.id {
                        drill?.songs = songs
                        drill?.loading = false
                    }
                }
                if drill?.id == entry.id {
                    drill?.songs = songs
                    drill?.loading = false
                }
                return
            }
            let songs = ClioPlaylists.songs(list.filter { $0.kind == .song }, of: entry)
            if drill?.id == entry.id {
                drill?.songs = songs
                drill?.loading = false
            }
        }
    }

    /// A composer or performer tapped in Now Playing: their songs in the
    /// library, or a search for the name when the library has none.
    private func openJump() async {
        guard let jump = runtime.libraryJump else { return }
        runtime.libraryJump = nil
        _ = await library.readyIndex()
        let songs = library.songs.filter { song in
            let field = jump.composer ? (song.composer ?? "") : song.artist
            return field.compare(jump.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        // Album by album, in track order, so each recording's movements stay together.
        .sorted { ($0.album, $0.trackNumber ?? 0) < ($1.album, $1.trackNumber ?? 0) }
        guard !songs.isEmpty else {
            trail.searchQuery = jump.name
            showSearch = true
            return
        }
        categoryBeforeJump = category
        // The same row as if it had been picked there, so it is lit beside the songs.
        func isNamed(_ title: String) -> Bool {
            title.compare(jump.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        let row = jump.composer ? library.composers.first { isNamed($0.title) }?.id
            : library.artists.first { isNamed($0.title) }?.id
        navigate(forward: true) {
            // A drill sits under a category: composers, or artists.
            category = jump.composer ? 5 : 2
            drill = Drill(id: row ?? "name:\(jump.composer ? "c" : "p"):\(jump.name)", title: jump.name,
                          songs: songs, loading: false, albumSeed: nil, returnsToNowPlaying: true)
        }
    }

    private func open(group: PlayerIndexedGroup, preview: Bool = false) {
        let songs = library.songs
        let list = group.songIndices.compactMap { songs.indices.contains($0) ? songs[$0] : nil }
        navigate(forward: true, preview: preview) {
            drill = Drill(id: group.id, title: group.title, songs: list, loading: false, albumSeed: nil, isPreview: preview)
        }
    }

    private func goBack() {
        if drill?.returnsToSearch == true {
            let previousQuery = lastSearchQuery
            navigate(forward: false) {
                drill = nil
                category = categoryBeforeJump
            }
            trail.searchQuery = previousQuery ?? ""
            showSearch = true
        } else if drill?.returnsToNowPlaying == true {
            navigate(forward: false) {
                drill = nil
                category = categoryBeforeJump
            }
            runtime.showNowPlaying = true
        } else if drill != nil {
            returnRow = drill?.id
            navigate(forward: false) { drill = nil }
        } else if category != nil {
            navigate(forward: false) {
                category = nil
                selectedAlbumID = nil
            }
        } else {
            withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) {
                runtime.route = .home
            }
        }
    }

    private func refreshLight() async {
        guard let id = selectedAlbumID,
              let album = library.albums.first(where: { $0.id == id }) else {
            lightPalette = ClioLightName.dawn.palette
            lightSourceID = ClioLightName.dawn.rawValue
            return
        }
        let seed = ClioArtwork.seed(title: album.title, artist: album.artist)
        let key = "album:\(album.id)"
        let artwork = (runtime.accounts.current as? DeviceMusicBackend)?.artwork(for: album)
        let palette = artwork.flatMap { ClioLightSampler.palette(artwork: $0, cacheKey: "artwork:" + album.id) }
            ?? ClioLightSampler.palette(seed: seed, cacheKey: key)
        guard !Task.isCancelled else { return }
        lightPalette = palette
        lightSourceID = key
    }
}

/// The booklet of an album opened in the library.
struct ClioAlbumBooklet: View {
    let drill: ClioLibraryView.Drill
    let runtime: ClioRuntime

    var body: some View {
        let artwork = drill.source.flatMap { (runtime.accounts.current as? DeviceMusicBackend)?.artwork(for: $0) }
        let ink: ClioPlatformColor = {
            if let cg = artwork?.primaryTextColor {
                #if canImport(UIKit)
                return UIColor(cgColor: cg)
                #else
                if let color = NSColor(cgColor: cg) { return color }
                #endif
            }
            return ClioPlatformColor(red: 0.95, green: 0.92, blue: 0.85, alpha: 1)
        }()
        ClioBookletView(
            albumTitle: drill.title,
            artistName: drill.albumArtist ?? drill.songs.first?.artist ?? "",
            songs: drill.songs,
            lyricsBySongID: lyrics,
            colophon: ClioBookletColophon(),
            catalogAlbumID: drill.source?.catalogID ?? drill.source?.id,
            currentSongID: runtime.playback.currentSong?.id,
            paperColor: artwork?.backgroundColor.map { Color(cgColor: $0) }
                ?? ClioColor.color(runtime.libraryTrail.lightPalette.stops[2]),
            inkColor: Color(clioPlatform: ink),
            inkUIColor: ink
        )
    }

    private var lyrics: [String: String] {
        var found: [String: String] = [:]
        for song in drill.songs {
            #if DEBUG
            if runtime.accounts.isDemo, let raw = ClioDemoData.lyrics(for: song.title) {
                found[song.id] = ClioDemoData.timed(raw).lines.map(\.text).joined(separator: "\n")
                continue
            }
            #endif
            if let text = SongDetailsLoader.details(songID: song.id)?.lyrics, !text.isEmpty {
                found[song.id] = text
            }
        }
        return found
    }
}

/// The work page to show, and the album it was opened from.
struct ClioWorkPage: Identifiable {
    var id: String { (work.composer ?? "") + "|" + work.work }
    var work: ClassicalInfo
    var album: String?
}

/// Right-edge A–Z / # quick index scrubber (like iOS Contacts and App Library).
/// Supports English (ignoring leading articles "The "/"A "/"An ") and Chinese
/// Pinyin initials, with haptic feedback and a floating frosted-glass badge
/// while scrubbing.
struct ClioAlphabetIndexBar: View {
    let anchors: [(letter: String, targetID: String)]
    let onSelect: (String) -> Void

    @State private var activeLetter: String?
    @State private var scrubbing = false
    @State private var railHeight: CGFloat = 1

    private static let allLetters = (65...90).map { String(UnicodeScalar($0)) } + ["#"]

    private var anchorMap: [String: String] {
        Dictionary(anchors.map { ($0.letter, $0.targetID) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        GeometryReader { geo in
            let avail = max(180, geo.size.height - 20)
            let count = CGFloat(Self.allLetters.count)
            let rowHeight = min(14.0, max(8.5, (avail - 12) / count))
            let compact = rowHeight < 11.5

            ZStack(alignment: .trailing) {
                VStack(spacing: compact ? 0.5 : 1.5) {
                    ForEach(Self.allLetters, id: \.self) { letter in
                        let hasItems = anchorMap[letter] != nil
                        let isActive = activeLetter == letter && scrubbing
                        Text(letter)
                            .font(.system(size: isActive ? (compact ? 10 : 12) : (compact ? 8.5 : 10),
                                          weight: isActive ? .bold : .semibold))
                            .foregroundStyle(.white.opacity(isActive ? 1.0 : (hasItems ? 0.72 : 0.28)))
                            .frame(width: 22, height: rowHeight)
                    }
                }
                .padding(.vertical, 6)
                .background {
                    if scrubbing {
                        Capsule()
                            .fill(.black.opacity(0.28))
                            .glassEffect(.regular, in: .capsule)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { railHeight = max(1, $0) }
                .contentShape(Rectangle().inset(by: -8))
                #if !os(tvOS)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            scrubbing = true
                            let letterCount = Self.allLetters.count
                            let fraction = min(1, max(0, value.location.y / railHeight))
                            let idx = min(letterCount - 1, max(0, Int((fraction * CGFloat(letterCount)).rounded(.down))))
                            let letter = Self.allLetters[idx]
                            if letter != activeLetter {
                                activeLetter = letter
                                if let target = nearestTarget(forIndex: idx) {
                                    onSelect(target)
                                }
                            }
                        }
                        .onEnded { _ in
                            withAnimation(.easeOut(duration: 0.18)) {
                                scrubbing = false
                                activeLetter = nil
                            }
                        }
                )
                #endif
                .padding(.trailing, 3)

                if scrubbing, let letter = activeLetter {
                    Text(letter)
                        .font(ClioType.display(letter, size: 32))
                        .foregroundStyle(.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(.black.opacity(0.45)))
                        .glassEffect(.regular, in: .circle)
                        .padding(.trailing, 42)
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
        #if !os(tvOS)
        .sensoryFeedback(.selection, trigger: activeLetter)
        #endif
        .accessibilityHidden(true)
    }

    private func nearestTarget(forIndex idx: Int) -> String? {
        let map = anchorMap
        if let exact = map[Self.allLetters[idx]] { return exact }
        // Search downward first, then upward, so scrubbing always lands smoothly.
        for offset in 1..<Self.allLetters.count {
            if idx + offset < Self.allLetters.count, let t = map[Self.allLetters[idx + offset]] { return t }
            if idx - offset >= 0, let t = map[Self.allLetters[idx - offset]] { return t }
        }
        return anchors.first?.targetID
    }
}
