import NanoOnWatchCore
import struct NanoOnWatchCore.MusicTrack
import SwiftUI

// Looks and measures: the user guide's 1:1 pictures, p.19–26 (docs/NANO6-SCREENS.md).

public struct MusicMenuView: View {
    @Bindable var store: PlayerOSStore
    @Environment(NanoServices.self) private var services: NanoServices?

    private var zh: Bool { store.settings.language == .zhTW }

    public var body: some View {
        Nano6ListPage(store: store, title: zh ? "音樂" : "Music") {
            ForEach(MusicCategoryRow.all(store), id: \.category) { item in
                NanoListRow(title: item.title, sign: .icon(item.icon)) { store.push(.musicList(item.category)) }
            }
            // 使用者要求的擴充，非韌體: what the iPhone is playing.
            NanoListRow(title: zh ? "iPhone 播放中" : "iPhone Now Playing", sign: .icon(1014)) {
                store.push(.iphoneRemote)
            }
        }
        // The first visit to Music asks for Apple Music access (browse-only lists).
        .task { await services?.loadAppleMusicIfAllowed() }
    }
}

struct MusicCategoryRow {
    let category: MusicCategory
    let title: String
    let icon: Int

    @MainActor static func all(_ store: PlayerOSStore) -> [MusicCategoryRow] {
        func row(_ c: MusicCategory, _ app: PlayerAppID, _ icon: Int) -> MusicCategoryRow {
            MusicCategoryRow(category: c, title: store.appTitle(app), icon: icon)
        }
        var rows = [row(.geniusMixes, .geniusMixes, 1002), row(.playlists, .playlists, 1006),
                    row(.artists, .artists, 1012), row(.albums, .albums, 1010)]
        if store.settings.groupCompilations, !store.catalog.compilations.isEmpty {
            rows.append(MusicCategoryRow(category: .compilations,
                                         title: store.settings.language == .zhTW ? "合輯" : "Compilations", icon: 1022))
        }
        rows += [row(.songs, .songs, 1014), row(.genres, .genres, 1018), row(.composers, .composers, 1020),
                 row(.podcasts, .podcasts, 1024), row(.audiobooks, .audiobooks, 1016)]
        if !store.catalog.iTunesU.isEmpty { rows.append(row(.itunesU, .itunesU, 1026)) }
        return rows
    }
}

/// A top-level music category (`TMusicPlaylistsCntlr`, `TMusicArtistsCntlr`, …).
public struct MusicListView: View {
    @Bindable var store: PlayerOSStore
    let category: MusicCategory
    @Binding var page: Int

    private var zh: Bool { store.settings.language == .zhTW }

    private var title: String {
        switch category {
        case .playlists: store.appTitle(.playlists)
        case .artists: store.appTitle(.artists)
        case .albums: store.appTitle(.albums)
        case .songs: store.appTitle(.songs)
        case .genres: store.appTitle(.genres)
        case .composers: store.appTitle(.composers)
        case .podcasts: store.appTitle(.podcasts)
        case .audiobooks: store.appTitle(.audiobooks)
        case .itunesU: store.appTitle(.itunesU)
        case .geniusMixes: store.appTitle(.geniusMixes)
        case .compilations: zh ? "合輯" : "Compilations"
        }
    }

    /// The firmware's own empty-list strings (0x0dad0d0f, 0x0dad0d12, 0x0dad0d18,
    /// 0x0dad0d1b, 0x0dad0e27, 0x0dad0abd) and the big sign that goes with each.
    private var empty: (text: String, sign: String) {
        switch category {
        case .podcasts: (zh ? "沒有 Podcast" : "No Podcasts", "n6_0991")
        case .audiobooks: (zh ? "沒有有聲書" : "No Audiobooks", "n6_0988")
        case .itunesU: (zh ? "沒有 iTunes U" : "No iTunes U", "n6_0992")
        case .playlists: (zh ? "無播放列表" : "No Playlists", "n6_1224")
        case .compilations: (zh ? "沒有合輯" : "No Compilations", "n6_0989")
        default: (zh ? "沒有音樂" : "No Music", "n6_0989")
        }
    }

    public var body: some View {
        switch category {
        case .songs: MusicTracksView(store: store, scope: .allSongs)
        case .geniusMixes: GeniusMixesView(store: store, page: $page)
        case .playlists: PlaylistsView(store: store)
        default:
            let groups = category == .artists && store.settings.groupCompilations
                ? store.catalog.artistsWithoutCompilations : store.catalog.groups(for: category)
            NanoIndexedList(store: store, title: title, rows: groups.map(\.title),
                            emptyText: empty.text, emptySign: empty.sign, hasHeader: store.playlistDraft != nil) {
                PlaylistDoneBar(store: store)
            } row: { i, indexed in
                row(groups[i], chevron: !indexed)
            }
        }
    }

    private func row(_ g: LibraryGroup, chevron: Bool) -> some View {
        let first = store.catalog.track(id: g.trackIDs.first ?? "")
        var sign: Nano6RowSign?
        var subtitle: String?
        var dot = false
        switch category {
        case .albums, .compilations:
            sign = .track(first, placeholder: "n6_0978")
            subtitle = g.subtitle
        case .podcasts, .itunesU:
            sign = .track(first, placeholder: category == .podcasts ? "n6_0016" : "n6_0017")
            // 0x0dad0cd1, 0x0dad0cd2
            subtitle = zh ? "\(g.trackIDs.count) 個節目片段" : g.trackIDs.count == 1 ? "1 Episode" : "\(g.trackIDs.count) Episodes"
            dot = g.trackIDs.contains { store.catalog.track(id: $0)?.playCount == 0 }
        case .audiobooks:
            sign = .track(first, placeholder: "n6_0014")
            subtitle = g.subtitle
        default: break
        }
        return NanoListRow(title: g.title, subtitle: subtitle, sign: sign, isDimmed: !g.isPlayable,
                           showsUnplayedDot: dot, showsChevron: chevron) { open(g) }
    }

    private func open(_ g: LibraryGroup) {
        switch category {
        case .artists: store.push(.musicAlbums(.artist(g.id)))
        case .genres: store.push(.musicAlbums(.genre(g.id)))
        case .albums, .compilations: store.push(.musicTracks(.album(g.id)))
        case .composers: store.push(.musicTracks(.composer(g.id)))
        case .playlists: store.push(.musicTracks(.playlist(g.id)))
        case .podcasts: store.push(.musicTracks(.collection(.podcast, g.id)))
        case .audiobooks: store.push(.musicTracks(.collection(.audiobook, g.id)))
        case .itunesU: store.push(.musicTracks(.collection(.iTunesU, g.id)))
        case .songs, .geniusMixes: break
        }
    }
}

/// The albums of an artist or a genre.
public struct MusicAlbumsView: View {
    @Bindable var store: PlayerOSStore
    let scope: MusicAlbumScope

    public var body: some View {
        let albums = store.catalog.albums(in: scope)
        NanoIndexedList(
            store: store, title: store.catalog.title(of: scope), rows: albums.map(\.title),
            emptyText: store.settings.language == .zhTW ? "沒有音樂" : "No Music", hasHeader: store.playlistDraft != nil
        ) {
            PlaylistDoneBar(store: store)
        } row: { i, indexed in
            let a = albums[i]
            NanoListRow(title: a.title, subtitle: a.subtitle,
                        sign: .track(store.catalog.track(id: a.trackIDs.first ?? ""), placeholder: "n6_0978"),
                        isDimmed: !a.isPlayable, showsChevron: !indexed) {
                store.push(.musicTracks(.album(a.id)))
            }
        }
    }
}

/// A list of songs or episodes; a tap plays the list from that item, or picks it while
/// songs are being added to a playlist.
public struct MusicTracksView: View {
    @Bindable var store: PlayerOSStore
    let scope: MusicTrackScope
    @State private var isEditing = false
    @State private var variation: UInt64 = 0
    @Environment(NanoServices.self) private var services: NanoServices?

    /// The playlist, when it was made on this watch.
    private var ownPlaylist: String? {
        if case let .playlist(id) = scope, WatchPlaylists.isMadeHere(id) { return id }
        return nil
    }

    public var body: some View {
        if isEditing, let id = ownPlaylist {
            PlaylistEditView(store: store, playlistID: id) { isEditing = false }
        } else {
            list
        }
    }

    private var list: some View {
        // Read the settings once: `language` per row went through the store 2000 times.
        let language = store.settings.language
        let zh = language == .zhTW
        let tracks = store.catalog.tracks(in: scope)
        let adding = store.playlistDraft
        // "Shuffle" leads the Songs list (user guide p.21, string 0x0dad0cab); while adding,
        // "Add All Songs" does (0x0dad0d25).
        let leadRow = (scope == .allSongs || adding != nil) && !tracks.isEmpty
        let titles = (leadRow ? [" "] : []) + tracks.map { $0.displayTitle(language) }
        let playingID = store.playback.isPlaying ? store.playback.currentTrack?.id : nil
        return NanoIndexedList(
            store: store, title: store.catalog.title(of: scope), rows: titles,
            indexed: scope == .allSongs,
            emptyText: zh ? "沒有音樂" : "No Music",
            hasHeader: adding != nil || ownPlaylist != nil
        ) {
            if adding != nil {
                PlaylistDoneBar(store: store)
            } else if let id = ownPlaylist {
                Nano6ButtonBar {
                    if WatchPlaylists.isGenius(id) {
                        Nano6Button(title: zh ? "重新整理" : "Refresh", width: 112) { refreshGenius(id) }
                    } else {
                        Nano6Button(title: zh ? "新增" : "Add", width: 112) { store.beginAddingToPlaylist(id) }
                    }
                    Nano6Button(title: zh ? "編輯" : "Edit", width: 112) { isEditing = true }
                }
            }
        } row: { row, _ in
            if leadRow && row == 0 {
                if adding != nil {
                    NanoListRow(title: zh ? "加入所有歌曲" : "Add All Songs", showsChevron: false) {
                        store.addToDraft(tracks.filter(\.isPlayable).map(\.id))
                    }
                } else {
                    NanoListRow(title: zh ? "隨機播放" : "Shuffle", trailing: "n6_1155", showsChevron: false) {
                        store.shuffleAllSongs()
                    }
                }
            } else {
                let i = leadRow ? row - 1 : row
                let track = tracks[i]
                NanoListRow(
                    title: track.displayTitle(language),
                    subtitle: subtitle(track, language),
                    isActive: track.id == playingID,
                    // Added songs turn pale; they can be added again (0x0dad0d2e).
                    isDimmed: !track.isPlayable || adding?.trackIDs.contains(track.id) == true,
                    // Podcasts and iTunes U mark unplayed episodes with a blue dot (user guide p.21).
                    showsUnplayedDot: track.mediaKind != .song && track.mediaKind != .audiobook && track.playCount == 0,
                    trailing: adding == nil ? nil : "n6_0212",
                    showsChevron: false,
                    onLongPress: adding == nil ? { store.openContextualMenu(for: track) } : nil
                ) {
                    if adding != nil {
                        if track.isPlayable { store.addToDraft([track.id]) }
                    } else {
                        store.playFromList(tracks, startAt: i)
                    }
                }
            }
        }
        .task(id: scope) {
            if case let .playlist(id) = scope { await services?.appleMusic.loadEntries(playlistID: id) }
        }
    }

    /// Refreshing a saved Genius playlist replaces it (user guide p.26).
    private func refreshGenius(_ id: String) {
        variation = .random(in: 1...UInt64.max)
        let seed = String(id.dropFirst(WatchPlaylists.geniusPrefix.count))
        if case let .songs(list) = store.catalog.genius(seedID: seed, variation: variation) {
            store.saveGenius(seedID: seed, trackIDs: list.map(\.id))
        }
    }

    private func subtitle(_ t: MusicTrack, _ language: PlayerLanguage) -> String {
        if t.mediaKind == .podcast || t.mediaKind == .iTunesU, let date = t.releaseDate { return Nano6Date.day(date, language) }
        return t.displayArtist(language)
    }
}

/// "2010 7月 28", as the guide prints an episode's date.
enum Nano6Date {
    static func day(_ date: Date, _ language: PlayerLanguage) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        if language == .zhTW { return "\(c.year ?? 0) \(c.month ?? 0)月 \(c.day ?? 0)" }
        return date.formatted(.dateTime.year().month(.abbreviated).day().locale(Locale(identifier: "en_US")))
    }
}

/// A nano list with its index (user guide p.19): drag down the right edge and a
/// large letter shows where the list will land. A header sits above the first row, out of
/// sight until the list is pulled down (p.24).
struct NanoIndexedList<Header: View, Row: View>: View {
    @Bindable var store: PlayerOSStore
    let title: String
    let rows: [String]
    var indexed: Bool = true
    let emptyText: String
    var emptySign = "n6_0989"
    var emptyDetail: String? = nil
    var hasHeader = false
    @ViewBuilder let header: Header
    /// The row, and whether the list shows its index (rows then have no arrow).
    @ViewBuilder let row: (Int, Bool) -> Row

    @Environment(\.nanoCanvas) private var canvas
    @State private var scrubLetter: String?

    /// The index appears on lists long enough to need it (judgement: more rows than
    /// about two screens).
    private var sections: [LibraryIndexSection] {
        guard indexed, rows.count >= 12 else { return [] }
        let s = LibrarySort.sections(forSortedTitles: rows)
        return s.count >= 2 ? s : []
    }

    var body: some View {
        let sections = sections
        let height = canvas.screenHeight - Nano6Layout.titleBar
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: title)
            if rows.isEmpty {
                if hasHeader { header }
                Nano6Empty(sign: emptySign, title: emptyText, detail: emptyDetail)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if hasHeader { header.id(-1) }
                            ForEach(rows.indices, id: \.self) { i in
                                row(i, !sections.isEmpty).id(i)
                            }
                        }
                        .frame(minHeight: height + (hasHeader ? Nano6Layout.buttonBar : 0), alignment: .top)
                    }
                    .nanoListClearance()
                    // While songs are being added, "Done" stays in view.
                    .modifier(HiddenHeader(isOn: hasHeader && store.playlistDraft == nil))
                    #if DEBUG
                    .task(id: rows.count) { await DebugPerfDriver.autoScroll(proxy, rows: rows.count) }
                    #endif
                    .overlay(alignment: .trailing) {
                        if !sections.isEmpty { index(sections, proxy) }
                    }
                }
            }
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
        .overlay {
            if let scrubLetter {
                ZStack {
                    NanoImage("n6_1031")
                    Text(scrubLetter).font(.nanoBold(66)).foregroundStyle(.white)
                }
                .frame(width: 112, height: 110)
                .at(67, canvas.screenTop + 131)
                .allowsHitTesting(false)
            }
        }
    }

    private func index(_ sections: [LibraryIndexSection], _ proxy: ScrollViewProxy) -> some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ForEach(0..<18, id: \.self) { _ in
                    Circle().fill(Color(hex: 0x9A9A9A)).frame(width: 3, height: 3).frame(maxHeight: .infinity)
                }
            }
            .frame(width: 20)
            .frame(width: 26, alignment: .trailing)
            .contentShape(.rect)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let f = max(0, min(0.999, v.location.y / max(1, geo.size.height)))
                        let s = sections[Int(f * Double(sections.count))]
                        if scrubLetter != s.letter {
                            scrubLetter = s.letter
                            proxy.scrollTo(s.firstRow, anchor: .top)
                        }
                    }
                    .onEnded { _ in scrubLetter = nil }
            )
        }
        .frame(width: 26)
        .padding(.bottom, canvas.cornerInset(y0: 200, y1: 240))
        .accessibilityHidden(true)
    }
}

/// Starts a list just below its button strip.
struct HiddenHeader: ViewModifier {
    let isOn: Bool
    @Environment(\.nanoListScroller) private var scroller
    @Environment(\.nanoCrown) private var crown
    @Environment(\.nanoLayer) private var layer

    func body(content: Content) -> some View {
        content.onAppear {
            if isOn, (crown?.offset(layer: layer) ?? 0) <= 1 { scroller?.restore(to: Nano6Layout.buttonBar) }
        }
    }
}

// MARK: Playlists made on the watch (user guide p.24–25)

/// "Done" while songs are being added.
struct PlaylistDoneBar: View {
    let store: PlayerOSStore
    var body: some View {
        Nano6ButtonBar {
            Nano6Button(title: store.settings.language == .zhTW ? "完成" : "Done", look: .barBlue, width: 112) {
                store.finishAddingToPlaylist()
            }
            Spacer().frame(width: 112)
        }
    }
}

struct PlaylistsView: View {
    let store: PlayerOSStore
    @State private var isEditing = false
    @State private var armed: String?
    @State private var deleting: LibraryGroup?

    var body: some View {
        let zh = store.settings.language == .zhTW
        let adding = store.playlistDraft != nil
        let lists = store.catalog.playlists
        NanoIndexedList(store: store, title: store.appTitle(.playlists), rows: (adding ? [] : ["Genius"]) + lists.map(\.title),
                        indexed: false, emptyText: zh ? "無播放列表" : "No Playlists", emptySign: "n6_1224", hasHeader: true) {
            if adding {
                PlaylistDoneBar(store: store)
            } else {
                Nano6ButtonBar {
                    if isEditing {
                        Nano6Button(title: zh ? "完成" : "Done", look: .barBlue, width: 112) { isEditing = false; armed = nil }
                        Nano6Button(title: zh ? "新增" : "Add", width: 112) { store.beginAddingToPlaylist() }
                    } else {
                        Nano6Button(title: zh ? "新增" : "Add", width: 112) { store.beginAddingToPlaylist() }
                        Nano6Button(title: zh ? "編輯" : "Edit", width: 112) { isEditing = true }
                    }
                }
            }
        } row: { i, _ in
            if !adding, i == 0 {
                NanoListRow(title: "Genius", sign: .icon(1002)) { store.push(.genius(seed: store.lastGeniusSeed ?? "")) }
            } else {
                row(lists[adding ? i : i - 1], zh)
            }
        }
        .overlay {
            if let g = deleting {
                Nano6Alert(title: zh ? "刪除播放列表" : "Delete Playlist", message: g.title) {
                    Nano6Button(title: zh ? "取消" : "Cancel", look: .alert, width: 97) { deleting = nil }
                    Nano6Button(title: zh ? "刪除" : "Delete", look: .alert, width: 97, allowsPress: false) {
                        store.deletePlaylist(g.id)
                        (deleting, armed) = (nil, nil)
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(.nano(PlayerTransitions.informationalOverlayAppear), value: deleting?.id)
    }

    @ViewBuilder private func row(_ g: LibraryGroup, _ zh: Bool) -> some View {
        // Lists from the iPhone are changed there: a sync would put them back.
        if isEditing, WatchPlaylists.isMadeHere(g.id) {
            Nano6EditRow(title: g.title, subtitle: subtitle(g), isArmed: armed == g.id, showsGrip: false, zh: zh) {
                armed = armed == g.id ? nil : g.id
            } delete: { deleting = g }
        } else {
            NanoListRow(title: g.title, subtitle: subtitle(g), sign: .icon(WatchPlaylists.isGenius(g.id) ? 1002 : 1006),
                        isDimmed: !g.isPlayable) {
                store.push(.musicTracks(.playlist(g.id)))
            }
        }
    }

    /// A Genius playlist carries its song's title and artist (user guide p.26).
    private func subtitle(_ g: LibraryGroup) -> String? {
        guard WatchPlaylists.isGenius(g.id) else { return nil }
        return store.catalog.track(id: g.trackIDs.first ?? "")?.displayArtist(store.settings.language)
    }
}

/// ⊖, then the red Delete; a grip to move the row (p.25).
struct Nano6EditRow: View {
    let title: String
    let subtitle: String?
    let isArmed: Bool
    var showsGrip = true
    let zh: Bool
    let arm: () -> Void
    let delete: () -> Void

    var body: some View {
        ZStack(alignment: .leading) {
            Color.white
            Nano6Line(text: title, font: .nanoBold(19.5), color: .black, width: isArmed ? 122 : 160)
                .alignmentGuide(VerticalAlignment.center) { $0[.firstTextBaseline] - (subtitle == nil ? 7 : -4) }
                .offset(x: 43)
            if let subtitle {
                Nano6Line(text: subtitle, font: .nano(18), color: Nano6Color.grey, width: isArmed ? 122 : 160)
                    .alignmentGuide(VerticalAlignment.center) { $0[.firstTextBaseline] - 17 }
                    .offset(x: 43)
            }
            Button(action: arm) {
                NanoImage(isArmed ? "n6_0207" : "n6_0208").frame(width: 32, height: 32).frame(width: 43, height: 58)
                    .contentShape(.rect)
            }
            .buttonStyle(NanoPlainStyle())
            .nanoTarget((zh ? "刪除" : "Delete") + "\n" + title, press: arm)
            HStack(spacing: 0) {
                Spacer()
                if isArmed {
                    Nano6Button(title: zh ? "刪除" : "Delete", look: .barRed, width: 67, allowsPress: false, action: delete)
                        .padding(.trailing, 5)
                } else if showsGrip {
                    NanoImage("n6_0213").frame(width: 19, height: 16).padding(.trailing, 8)
                }
            }
        }
        .frame(width: 240, height: Nano6Layout.row)
        .overlay(alignment: .bottom) { Nano6Color.line.frame(height: 1) }
    }
}

/// A playlist made here, being edited: delete songs, move them by the grip, add more.
struct PlaylistEditView: View {
    let store: PlayerOSStore
    let playlistID: String
    let done: () -> Void
    @State private var armed: Int?
    @State private var dragging: (from: Int, dy: CGFloat)?

    private var ids: [String] { store.localLibrary.playlists.first { $0.id == playlistID }?.trackIDs ?? [] }

    var body: some View {
        let zh = store.settings.language == .zhTW
        let ids = ids
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: store.catalog.title(of: .playlist(playlistID)))
            ScrollView {
                VStack(spacing: 0) {
                    Nano6ButtonBar {
                        Nano6Button(title: zh ? "完成" : "Done", look: .barBlue, width: 112, action: done)
                        Nano6Button(title: zh ? "新增" : "Add", width: 112) { store.beginAddingToPlaylist(playlistID) }
                    }
                    ForEach(ids.indices, id: \.self) { i in
                        let t = store.catalog.track(id: ids[i])
                        Nano6EditRow(title: t?.displayTitle(store.settings.language) ?? "",
                                     subtitle: t?.displayArtist(store.settings.language), isArmed: armed == i, zh: zh) {
                            armed = armed == i ? nil : i
                        } delete: {
                            var rest = ids
                            rest.remove(at: i)
                            armed = nil
                            store.setPlaylist(playlistID, trackIDs: rest)
                        }
                        .overlay(alignment: .trailing) {
                            if armed != i {
                                Color.white.opacity(0.001).frame(width: 44).highPriorityGesture(grip(i, ids))
                            }
                        }
                        .offset(y: shift(i))
                        .zIndex(dragging?.from == i ? 1 : 0)
                        .accessibilityAction(named: Text(zh ? "往前移動" : "Move Earlier")) { move(i, to: i - 1, ids) }
                        .accessibilityAction(named: Text(zh ? "往後移動" : "Move Later")) { move(i, to: i + 1, ids) }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }

    private func target(_ d: (from: Int, dy: CGFloat)) -> Int {
        PlayerPlaylistOverlay.dragTarget(from: d.from, translation: d.dy, rowHeight: Nano6Layout.row, count: ids.count)
    }

    private func shift(_ i: Int) -> CGFloat {
        guard let d = dragging else { return 0 }
        if i == d.from { return d.dy }
        let to = target(d)
        if i > d.from, i <= to { return -Nano6Layout.row }
        if i < d.from, i >= to { return Nano6Layout.row }
        return 0
    }

    private func grip(_ i: Int, _ ids: [String]) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                let next = (from: i, dy: v.translation.height)
                withAnimation(.easeOut(duration: 0.15)) { dragging = next }
            }
            .onEnded { v in
                let to = target((i, v.translation.height))
                dragging = nil
                move(i, to: to, ids)
            }
    }

    private func move(_ i: Int, to: Int, _ ids: [String]) {
        guard to != i, ids.indices.contains(to) else { return }
        store.setPlaylist(playlistID, trackIDs: PlayerPlaylistOverlay.move(ids, from: i, to: to))
    }
}

/// The categories to add from.
struct PlaylistAddView: View {
    let store: PlayerOSStore
    var body: some View {
        Nano6ListPage(store: store, title: store.settings.language == .zhTW ? "新增" : "Add") {
            PlaylistDoneBar(store: store)
            ForEach(MusicCategoryRow.all(store).filter { $0.category != .geniusMixes }, id: \.category) { item in
                NanoListRow(title: item.title, sign: .icon(item.icon)) { store.push(.musicList(item.category)) }
            }
        }
    }
}

/// "Add to Playlist": "Create Playlist" (0x0dad0d26) or one that is there.
struct PlaylistPickView: View {
    let store: PlayerOSStore
    let trackID: String

    var body: some View {
        let zh = store.settings.language == .zhTW
        Nano6ListPage(store: store, title: zh ? "選擇播放列表" : "Select A Playlist") {
            NanoListRow(title: zh ? "製作播放列表" : "Create Playlist", trailing: "n6_0212", showsChevron: false) {
                store.createPlaylist(trackIDs: [trackID])
                store.pop()
            }
            ForEach(store.catalog.playlists.filter { WatchPlaylists.isMadeHere($0.id) }) { g in
                NanoListRow(title: g.title, sign: .icon(WatchPlaylists.isGenius(g.id) ? 1002 : 1006), showsChevron: false) {
                    store.addToPlaylist(g.id, trackIDs: [trackID])
                    store.pop()
                }
            }
        }
    }
}

// MARK: Genius (user guide p.25–26)

/// The playlist made from a song: Refresh for another, Save to keep it.
struct GeniusPlaylistView: View {
    let store: PlayerOSStore
    let seedID: String
    @State private var tracks: [MusicTrack] = []
    @State private var isSaved = false

    var body: some View {
        let language = store.settings.language
        let zh = language == .zhTW
        if seedID.isEmpty {
            // 0x0dad0d01
            VStack(spacing: 0) {
                NanoStatusBar(store: store, titleOverride: "Genius")
                VStack(spacing: 10) {
                    NanoImage("n6_1001").frame(width: 64, height: 71)
                    Text(zh ? "Genius 會播放 iPod 上可互相搭配的歌曲。您可以從“播放中”螢幕開始，或按住您喜愛的歌曲來顯示 Genius 選項。"
                            : "Genius plays songs on your iPod that go great together. You can start from the Now Playing screen, or press and hold a song you like to bring up the Genius option.")
                        .font(.nano(15)).foregroundStyle(Nano6Color.heading).multilineTextAlignment(.center)
                        .minimumScaleFactor(0.7)
                }
                .padding(.horizontal, 14)
                .frame(maxHeight: .infinity)
            }
            .nanoScreenFrame(alignment: .top)
            .background { Nano6Slice(name: "n6_1169") }
        } else {
            NanoIndexedList(store: store, title: "Genius", rows: tracks.map { $0.displayTitle(language) }, indexed: false,
                            emptyText: zh ? "無法使用 Genius" : "Genius Unavailable") {
                EmptyView()
            } row: { i, _ in
                if i == 0 {
                    VStack(spacing: 0) {
                        Nano6ButtonBar {
                            Nano6Button(title: zh ? "重新整理" : "Refresh", width: 112) { make(.random(in: 1...UInt64.max)) }
                            Nano6Button(title: zh ? "儲存" : "Save", width: 112) {
                                store.saveGenius(seedID: seedID, trackIDs: tracks.map(\.id))
                                isSaved = true
                            }
                            .disabled(isSaved)
                        }
                        row(i)
                    }
                } else {
                    row(i)
                }
            }
            .onAppear { if tracks.isEmpty { make(0) } }
        }
    }

    private func row(_ i: Int) -> some View {
        let t = tracks[i]
        return NanoListRow(title: t.displayTitle(store.settings.language), subtitle: t.displayArtist(store.settings.language),
                           isActive: store.playback.isPlaying && store.playback.currentTrack?.id == t.id, showsChevron: false,
                           onLongPress: { store.openContextualMenu(for: t) }) {
            store.playFromList(tracks, startAt: i)
        }
    }

    private func make(_ variation: UInt64) {
        if case let .songs(list) = store.catalog.genius(seedID: seedID, variation: variation) { tracks = list }
        isSaved = false
    }
}

/// One mix per page: four covers, its name, a play button (p.26).
struct GeniusMixesView: View {
    let store: PlayerOSStore
    @Binding var page: Int
    @State private var mixes: [WatchGeniusMix]?
    @GestureState private var drag: CGFloat = 0
    @Environment(\.nanoCanvas) private var canvas

    var body: some View {
        let zh = store.settings.language == .zhTW
        ZStack {
            if let mixes, !mixes.isEmpty {
                Color.black
                HStack(spacing: 0) { ForEach(mixes) { mix($0, zh) } }
                    .frame(width: 240, alignment: .leading)
                    .offset(x: -240 * CGFloat(page) + drag)
                    .animation(.nano(PlayerTransitions.nowPlayingPage), value: page)
                Nano6Dots(count: mixes.count, page: page).at(120, canvas.canvasHeight - 13)
            } else if mixes != nil {
                VStack(spacing: 0) {
                    NanoStatusBar(store: store, titleOverride: store.appTitle(.geniusMixes))
                    Nano6Empty(sign: "n6_1001", title: zh ? "無法使用 Genius 組曲" : "Genius Mixes Unavailable")
                }
            }
        }
        .nanoScreenFrame()
        .contentShape(.rect)
        .simultaneousGesture(
            DragGesture(minimumDistance: 20)
                .updating($drag) { v, d, _ in
                    let dx = v.translation.width
                    d = (page == 0 && dx > 0) || (page == (mixes?.count ?? 1) - 1 && dx < 0) ? 0 : dx
                }
                .onEnded { v in turn(v.translation.width < -60 ? 1 : v.translation.width > 60 ? -1 : 0) }
        )
        .nanoDial { turn($0 > 0 ? 1 : -1) }
        .task { if mixes == nil { mixes = store.catalog.geniusMixes() } }
    }

    private func turn(_ by: Int) {
        page = min(max(0, page + by), max(0, (mixes?.count ?? 1) - 1))
    }

    private func mix(_ m: WatchGeniusMix, _ zh: Bool) -> some View {
        let top = canvas.screenTop
        // 0x0dad0d06 "、" and 0x0dad0d07 "和其他項目。"
        let line = PlayerGeniusMix.artistLine(m.artists, separator: zh ? "、" : ", ", others: zh ? "和其他項目" : " & others")
        return ZStack {
            ForEach(0..<4, id: \.self) { i in
                TrackArtwork(track: m.artwork.isEmpty ? nil : m.artwork[i % m.artwork.count])
                    .frame(width: 114, height: 114).clipped()
                    .at(i % 2 == 0 ? 61 : 179, top + (i < 2 ? 61 : 179) + (canvas.screenHeight - 240) / 2)
            }
            Color.black.opacity(0.45)
            VStack(spacing: 1) {
                Text(m.title).font(.nanoBold(17.7))
                Text(line).font(.nano(16.5))
            }
            .foregroundStyle(.white)
            .lineLimit(1)
            .frame(width: 216)
            .at(120, top + 24)
            Button { store.playGeniusMix(m) } label: { NanoImage("n6_1029").frame(width: 58, height: 58) }
                .buttonStyle(NanoPlainStyle())
                .nanoTarget(m.title) { store.playGeniusMix(m) }
                .accessibilityLabel(Text(m.title))
                .at(120, top + 120)
        }
        .frame(width: 240, height: canvas.canvasHeight)
        .clipped()
    }
}

// MARK: Overlays

/// `TSilverContextualMenuOverlayCntlr`: a long press on a song. Start Genius and Add to
/// Playlist are the two pictures (0158, 0159; their labels 0x0dad0ac5/6 are spoken only),
/// Browse Artist and Browse Album are text (0x0dad0ab2/3), ✕ cancels. The frame's corners
/// are bitmaps 0195–0198; how the parts are placed in it is inferred.
public struct ContextualMenuOverlayView: View {
    @Bindable var store: PlayerOSStore
    @Environment(\.nanoCanvas) private var canvas
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var zh: Bool { store.settings.language == .zhTW }

    public var body: some View {
        ZStack {
            if let menu = store.contextualMenu, case let .track(id) = menu.kind {
                Nano6Slice(name: "n6_0163")
                    .onTapGesture { store.closeContextualMenu() }
                    .transition(.opacity)
                panel(id, store.catalog.track(id: id))
                    .transition(NanoPanelTransition(reduceMotion: reduceMotion))
            }
        }
        .frame(width: 240, height: canvas.canvasHeight)
        .animation(.nano(PlayerTransitions.contextualMenuPanel), value: store.contextualMenu != nil)
    }

    private func panel(_ id: String, _ track: MusicTrack?) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                picture("n6_0158", 41, 46, zh ? "開始 Genius" : "Start Genius") { store.startGenius(from: id) }
                picture("n6_0159", 51, 41, zh ? "加入播放列表" : "Add to Playlist") {
                    store.closeContextualMenu()
                    store.push(.playlistPick(trackID: id))
                }
            }
            if let track {
                item(zh ? "瀏覽演出者" : "Browse Artist") {
                    store.closeContextualMenu()
                    store.push(.musicAlbums(.artist(MusicCatalog.artistKey(track))))
                }
                item(track.isCompilation ? (zh ? "瀏覽合輯" : "Browse Compilation") : (zh ? "瀏覽專輯" : "Browse Album")) {
                    store.closeContextualMenu()
                    store.push(.musicTracks(.album(MusicCatalog.albumKey(track))))
                }
            }
        }
        .frame(width: 188, height: 188)
        .frame(width: 212, height: 217)
        .background {
            VStack(spacing: 0) {
                HStack(spacing: 0) { NanoImage("n6_0195").frame(width: 106, height: 104); NanoImage("n6_0196").frame(width: 106, height: 104) }
                HStack(spacing: 0) { NanoImage("n6_0197").frame(width: 106, height: 113); NanoImage("n6_0198").frame(width: 106, height: 113) }
            }
        }
        .overlay(alignment: .topLeading) {
            Button { store.closeContextualMenu() } label: {
                NanoImage("n6_0203").frame(width: 37, height: 38).padding(4).contentShape(.rect)
            }
            .buttonStyle(NanoPlainStyle())
            .nanoTarget(zh ? "取消" : "Cancel") { store.closeContextualMenu() }
            .accessibilityLabel(Text(zh ? "取消" : "Cancel"))
            .offset(x: -8, y: -8)
        }
        .padding(.top, canvas.screenTop)
    }

    private func picture(_ name: String, _ w: CGFloat, _ h: CGFloat, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            NanoImage(name).frame(width: w, height: h).frame(width: 94, height: 84).contentShape(.rect)
        }
        .buttonStyle(NanoPlainStyle())
        .nanoTarget(label, press: action)
        .accessibilityLabel(Text(label))
    }

    private func item(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.nanoBold(18)).foregroundStyle(.white).frame(width: 188, height: 52).contentShape(.rect)
        }
        .buttonStyle(NanoPlainStyle())
        .nanoTarget(title, press: action)
        .overlay(alignment: .top) { Color.white.opacity(0.2).frame(height: 1) }
    }
}

/// The one-button overlay used by the contextual menu and radio announcements.
public struct InformationalOverlayView: View {
    @Bindable var store: PlayerOSStore
    @Environment(\.nanoCanvasHeight) private var canvasHeight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public var body: some View {
        ZStack {
            if let info = store.informationalOverlay {
                Nano6Alert(title: info.title, message: info.message) {
                    Nano6Button(title: store.settings.language == .zhTW ? "好" : "OK", look: .alert, width: 202) {
                        store.dismissInformationalOverlay()
                    }
                }
                .transition(NanoAlertCardTransition(reduceMotion: reduceMotion))
            }
        }
        .frame(width: 240, height: canvasHeight)
        .animation(
            store.informationalOverlay != nil
                ? .nano(PlayerTransitions.informationalOverlayAppear)
                : .nano(PlayerTransitions.informationalOverlayLeave),
            value: store.informationalOverlay != nil
        )
    }
}

// MARK: Now Playing (user guide p.20, 22)

/// A round-ended bar with the big knob, x 12–229 on the playing screens.
struct NanoScrubber: View {
    let elapsed: TimeInterval
    let duration: TimeInterval
    var width: CGFloat = 217
    var onEnded: ((TimeInterval) -> Void)? = nil
    let seek: (TimeInterval) -> Void
    @State private var isPressed = false
    /// Where the finger was, for the slower steps higher up.
    @State private var last: (x: CGFloat, fraction: Double)?

    var body: some View {
        let f = last?.fraction ?? ScrubberMath.fraction(elapsed: elapsed, duration: duration)
        let x = 6 + (width - 12) * f
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                NanoImage("n6_1063").frame(width: 6, height: 12)
                Nano6Slice(name: "n6_1065").frame(width: max(0, x - 6), height: 12)
                Nano6Slice(name: "n6_1066").frame(width: max(0, width - x - 7), height: 12)
                NanoImage("n6_1068").frame(width: 7, height: 12)
            }
            NanoImage(isPressed ? "n6_1070" : "n6_1069").frame(width: 47, height: 48).offset(x: x - 23.5)
        }
        .frame(width: width, height: 34)
        .contentShape(.rect)
        .nanoKeepsSwipe()
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { v in
                    isPressed = true
                    let span = width - 12
                    if last == nil {
                        // On the bar, not the knob: go there.
                        let at = min(1, max(0, (v.location.x - 6) / span))
                        last = (v.location.x, abs(v.location.x - x) > 24 ? at : f)
                    }
                    guard let from = last else { return }
                    // "Slide your finger up to slow the scrub rate" (p.20).
                    let up = max(0, -v.location.y)
                    let rate = up < 40 ? 1.0 : up < 80 ? 0.5 : 0.25
                    let to = min(1, max(0, from.fraction + (v.location.x - from.x) / span * rate))
                    last = (v.location.x, to)
                    seek(to * duration)
                }
                .onEnded { _ in
                    onEnded?((last?.fraction ?? f) * duration)
                    (last, isPressed) = (nil, false)
                }
        )
    }
}

/// The two times and the bar. The only part of Now Playing that follows the engine's
/// ten-a-second time reports (`playbackElapsed`), so the rest is not rebuilt for them.
private struct NowPlayingTimes: View {
    let store: PlayerOSStore
    let duration: TimeInterval
    @State private var preview: TimeInterval?

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !store.playback.isPlaying)) { _ in
            // Shared time is not an observed store field. Reading `playbackElapsed`
            // keeps this view on the ten-a-second mirror while the song plays.
            let mirrored = store.playbackElapsed
            let elapsed = preview ?? store.sharedNowPlaying?.elapsedNow ?? mirrored
            ZStack {
                HStack {
                    Text(Self.text(elapsed))
                    Spacer()
                    Text("-" + Self.text(max(0, duration - elapsed)))
                }
                .font(.nanoBold(14.6))
                .monospacedDigit()
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 1)
                .frame(width: 218)
                .at(120, 9)
                NanoScrubber(elapsed: elapsed, duration: duration, onEnded: { seconds in
                    preview = nil
                    if duration > 0 { seek(seconds) }
                }) { preview = $0 }
                    .accessibilityIdentifier("nano6.scrubber")
                    .at(120.5, 26)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(store.settings.language == .zhTW ? "音軌位置" : "Track position"))
                    .accessibilityValue(Text(Self.text(elapsed)))
                    .accessibilityAdjustableAction { direction in
                        let step: TimeInterval = direction == .increment ? 10 : -10
                        seek(min(max(0, elapsed + step), max(0, duration)))
                    }
            }
            .frame(width: 240, height: 44)
        }
    }

    private func seek(_ seconds: TimeInterval) {
        if let shared = store.sharedNowPlaying { shared.seek(to: seconds) }
        else { store.playback.seek(to: seconds) }
    }

    static func text(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

/// A 60x60 control. Held, ⏮ and ⏭ run through the song (p.20).
struct Nano6Control: View {
    let bitmap: String
    let label: String
    var value: String = ""
    var size: CGSize = CGSize(width: 60, height: 60)
    var isPrimary = false
    /// Called four times a second while held.
    var whileHeld: ((_ count: Int) -> Void)? = nil
    let action: () -> Void
    @GestureState private var isHeld = false

    var body: some View {
        Button(action: action) {
            NanoImage(bitmap).frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .buttonStyle(NanoPlainStyle())
        .modifier(Hold(isOn: whileHeld != nil, isHeld: $isHeld))
        .task(id: isHeld) {
            var n = 0
            while isHeld, !Task.isCancelled {
                whileHeld?(n)
                n += 1
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .nanoPrimaryAction(isPrimary)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(value))
    }

    private struct Hold: ViewModifier {
        let isOn: Bool
        let isHeld: GestureState<Bool>
        func body(content: Content) -> some View {
            if isOn {
                content.highPriorityGesture(
                    LongPressGesture(minimumDuration: 0.5).sequenced(before: DragGesture(minimumDistance: 0))
                        .updating(isHeld) { value, on, _ in if case .second(true, _) = value { on = true } }
                )
            } else {
                content
            }
        }
    }
}

/// Artist, title and album over the picture.
struct Nano6PlayingHeader: View {
    let lines: [String]
    var body: some View {
        VStack(spacing: 0) {
            ForEach(lines.indices, id: \.self) { i in
                Text(lines[i])
                    .font(i == 1 ? .nanoBold(16.5) : .nano(16.5))
                    .lineLimit(1)
                    .frame(width: 228, height: 18)
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black, radius: 1, y: 1)
        .accessibilityElement(children: .combine)
    }
}

public struct NowPlayingView: View {
    @Bindable var store: PlayerOSStore
    @Binding var controlPage: Int
    @Environment(\.nanoCanvas) private var canvas
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The picture alone until it is tapped (p.20).
    @State private var showControls = NowPlayingView.initialPage != 0 || NowPlayingView.startsWithControls
    @State private var pageDrag: CGFloat = 0
    @State private var volumeLimitNotice = VolumeLimitNotice()
    @State private var lyrics = NanoListScroller()

    public init(store: PlayerOSStore, controlPage: Binding<Int>) {
        self.store = store
        self._controlPage = controlPage
    }

    private var zh: Bool { store.settings.language == .zhTW }
    private var top: Double { canvas.screenTop }
    /// What the watch has more than the original's 240: the bottom group moves down by it.
    private var drop: Double { canvas.screenHeight - 240 }

    public var body: some View {
        let track = store.playback.currentTrack
        ZStack {
            Color.black
            TrackArtwork(track: track, shared: store.holdsLocalEngine)
                .frame(width: 240, height: canvas.canvasHeight)
                .clipped()
            if showControls {
                Color.black.opacity(0.6)
                Nano6PlayingHeader(lines: [track?.displayArtist(store.settings.language) ?? "",
                                           track?.displayTitle(store.settings.language) ?? "",
                                           // An episode has no third line: its show is the first (figure p.27).
                                           track?.mediaKind == .podcast ? "" : track?.displayAlbum(store.settings.language) ?? ""])
                    .at(120, top + 32.7)
                pager(track)
                Nano6Dots(count: pageCount, page: controlPage).at(120, top + 227 + drop)
            }
        }
        .overlay(alignment: .bottom) {
            // Crown volume. Firmware `Volume_Overlay_Transitions`: no IN animation (it
            // appears at once), OUT fades over 270 ms linear. The nano's own overlay is not in
            // the guide; its slider and speakers are the Volume Limit page's bitmaps.
            if store.isShowingVolumeOverlay {
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    Nano6VolumeCard(volume: volumeShown)
                }
                    .padding(.bottom, 20 + drop)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(.nano(PlayerTransitions.volumeOverlayHide), value: store.isShowingVolumeOverlay)
        // The nano's volume buttons are the crown; on the lyrics page it scrolls them.
        .nanoDial { steps in
            if showControls, controlPage == 2 {
                lyrics.scroll(by: Double(steps) * 28)
            } else {
                turnVolume(steps)
            }
        }
        // Pages without the play button on them: Double Tap still plays and pauses.
        .nanoPress(!showControls || controlPage != 0) { togglePlayPause() }
        .onAppear {
            #if os(iOS)
            if ClioRuntime.shared.playback.nowPlaying != nil { NanoServices.shared.followSharedPlayer() }
            #endif
        }
        .nanoScreenFrame()
        .contentShape(Rectangle())
        .onTapGesture { point in
            guard !ownsScrub(point) else { return }
            withAnimation(.nano(showControls ? PlayerTransitions.nowPlayingControlsHide
                                             : PlayerTransitions.nowPlayingControlsShow)) {
                showControls.toggle()
            }
        }
        .onChange(of: extraInfo == nil) { _, gone in
            // The next song has no lyrics: its lyrics page no longer exists.
            if gone && controlPage == 2 { controlPage = 1 }
        }
        .onAppear {
            volumeLimitNotice.sync(volume: store.playback.volume, limit: store.settings.volumeLimit)
        }
        .onChange(of: store.settings.volumeLimit) { _, limit in
            volumeLimitNotice.sync(volume: store.playback.volume, limit: limit)
        }
        .task {
            // Debug only: open the requested page after the view appears.
            guard Self.initialPage != 0 else { return }
            try? await Task.sleep(for: .milliseconds(300))
            controlPage = Self.initialPage
        }
    }

    private func turnVolume(_ steps: Int) {
        #if os(iOS)
        NanoServices.shared.stepReplicaVolume(steps)
        #else
        store.adjustPlaybackVolume(quarterTurns: steps)
        var notice = volumeLimitNotice
        let reached = notice.update(volume: store.playback.volume, limit: store.settings.volumeLimit)
        volumeLimitNotice = notice
        // Full volume with no limit set is not a limit.
        if reached, store.settings.volumeLimit < 1 {
            store.showInformationalOverlay(title: zh ? "已達音量上限" : "Volume limit reached", message: "")
        }
        #endif
    }

    private var pageCount: Int { extraInfo == nil ? 2 : 3 }

    private func pager(_ track: MusicTrack?) -> some View {
        ZStack {
            if reduceMotion {
                pageView(controlPage, track)
                    .id(controlPage)
                    .transition(.opacity)
                    .animation(.nano(PlayerTransitions.nowPlayingPage), value: controlPage)
            } else {
                HStack(spacing: 0) {
                    ForEach(0..<pageCount, id: \.self) { page in
                        pageView(page, track).frame(width: 240)
                    }
                }
                .frame(width: 240, alignment: .leading)
                .offset(x: -CGFloat(controlPage) * 240 + pageDrag)
            }
        }
        .frame(width: 240, height: canvas.canvasHeight)
        .clipped()
        .contentShape(.rect)
        .simultaneousGesture(pageSwipe)
    }

    @ViewBuilder
    private func pageView(_ page: Int, _ track: MusicTrack?) -> some View {
        let spoken = track?.isSpokenWord == true
        let middle = top + 129 + drop / 2
        switch page {
        case 0:
            ZStack {
                if spoken, let date = track?.releaseDate { small(Nano6Date.day(date, store.settings.language)) }
                Nano6Control(bitmap: "n6_1147", label: zh ? "上一首" : "Previous Track",
                             whileHeld: { seek(by: $0 < 12 ? -2 : -8) }) {
                        if let shared = store.sharedNowPlaying { shared.previous() }
                        else { store.playback.previousTrack() }
                    }
                    .at(40, middle)
                // 使用者要求的擴充（非韌體；無韌體依據）：手錶雙指互點只作用在播放／暫停按鈕。
                Nano6Control(bitmap: store.playback.isPlaying ? "n6_1149" : "n6_1148",
                             label: store.playback.isPlaying ? (zh ? "暫停" : "Pause") : (zh ? "播放" : "Play"),
                             isPrimary: controlPage == 0) { togglePlayPause() }
                    .at(120, middle)
                Nano6Control(bitmap: "n6_1150", label: zh ? "下一首" : "Next Track",
                             whileHeld: { seek(by: $0 < 12 ? 2 : 8) }) {
                        if let shared = store.sharedNowPlaying { shared.next() }
                        else { store.playback.nextTrack() }
                    }
                    .at(200, middle)
                if spoken {
                    times(track)
                } else if track != nil {
                    // The 23-pixel glyph sits in the middle of its 95x95 bitmap.
                    let inset = canvas.cornerInset(y0: 212, y1: 236, drop: drop)
                    Button { store.push(.nowPlayingAlbum) } label: {
                        NanoImage("n6_1141").frame(width: 95, height: 95)
                            .frame(width: 44, height: 44).clipped().contentShape(.rect)
                    }
                    .buttonStyle(NanoPlainStyle())
                    .nanoTarget(zh ? "資訊" : "Info") { store.push(.nowPlayingAlbum) }
                    .accessibilityLabel(Text(zh ? "資訊" : "Info"))
                    .at(min(224, 226 - inset), top + 224 + drop)
                }
            }
        case 1:
            ZStack {
                if !spoken {
                    // 0x0dad0c59
                    if let shared = store.sharedNowPlaying {
                        if let position = shared.queuePosition, position.index > 0, position.index <= position.count {
                            small("\(position.index) of \(position.count)")
                        }
                    } else if !store.playback.queue.isEmpty {
                        small("\(store.playback.currentIndex + 1) of \(store.playback.queue.count)")
                    }
                }
                Nano6Control(bitmap: repeatIcon, label: zh ? "重複播放" : "Repeat") {
                        if let shared = store.sharedNowPlaying { shared.cycleRepeat() }
                        else { store.playback.repeatMode.cycle() }
                    }
                    .at(40, middle)
                if spoken {
                    ZStack {
                        NanoImage("n6_1161").frame(width: 60, height: 60)
                        Nano6Control(bitmap: "n6_1160", label: zh ? "倒轉 30 秒" : "30-second rewind") {
                            if let shared = store.sharedNowPlaying { shared.skipBackward30() }
                            else { store.playback.skipBackward(seconds: 30) }
                        }
                    }
                    .at(120, middle)
                    Nano6Control(bitmap: store.playback.speed.iconAsset, label: zh ? "播放速度" : "Playback Speed") {
                        if let shared = store.sharedNowPlaying { shared.cycleSpeed() }
                        else { store.playback.speed.cycle() }
                    }
                    .at(200, middle)
                } else {
                    Nano6Control(bitmap: "n6_1156", label: zh ? "開始 Genius" : "Start Genius") {
                        if let id = track?.id { store.startGenius(from: id) }
                    }
                    .at(120, middle)
                    Nano6Control(bitmap: store.playback.isShuffle ? "n6_1154" : "n6_1155", label: zh ? "隨機播放" : "Shuffle",
                                 value: store.playback.isShuffle ? (zh ? "啟用" : "On") : (zh ? "停用" : "Off")) {
                        if let shared = store.sharedNowPlaying { shared.toggleShuffle() }
                        else { store.playback.toggleShuffle() }
                    }
                    .at(200, middle)
                }
                times(track)
            }
        default:
            // Lyrics, only when the song has them (user guide p.20: "lyrics (if you added
            // lyrics in iTunes)"; `NowPlaying_Screen_ExtraInfo`). Too long to sync:
            // `NowPlaying_Screen_ExtraInfoLoadFailed`.
            if let extra = extraInfo {
                ScrollView {
                    Text(extraInfoText(extra))
                        .font(.nano(16.5))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 14)
                }
                .nanoListClearance()
                .environment(\.nanoListScroller, lyrics)
                .frame(width: 240, height: 152 + drop)
                .at(120, top + 66 + (152 + drop) / 2)
            }
        }
    }

    private func small(_ text: String) -> some View {
        Text(text).font(.nano(14.6)).foregroundStyle(.white).shadow(color: .black, radius: 1).at(120, top + 83)
    }

    private func times(_ track: MusicTrack?) -> some View {
        NowPlayingTimes(store: store, duration: track?.duration ?? 0).at(120, top + 200 + drop)
    }

    private var volumeShown: Double {
        #if os(iOS)
        Nano6SystemVolume.fraction
        #else
        store.playback.volume
        #endif
    }

    private func togglePlayPause() {
        if let shared = store.sharedNowPlaying { shared.togglePlayPause() }
        else { store.playback.togglePlayPause() }
    }

    private func seek(by seconds: TimeInterval) {
        guard let track = store.playback.currentTrack else { return }
        let target = min(max(0, (store.sharedNowPlaying?.elapsedNow ?? store.playback.elapsed) + seconds), max(0, track.duration - 0.5))
        if let shared = store.sharedNowPlaying { shared.seek(to: target) }
        else { store.playback.seek(to: target) }
    }

    /// Horizontal page drag: the page follows the finger and settles over the
    /// firmware `NowPlaying_ExtraInfo_Transitions` 270 ms linear row. On the first
    /// page a rightward drag belongs to RootView's swipe-back.
    // The bar's centre is 26 points into the 44-point time panel.
    // Decide from the initial touch so vertical fine scrubbing keeps ownership.
    private func ownsScrub(_ point: CGPoint) -> Bool {
        guard showControls, controlPage == 1 ||
              (controlPage == 0 && store.playback.currentTrack?.isSpokenWord == true) else { return false }
        return abs(point.y - (top + 204 + drop)) <= 18 && abs(point.x - 120.5) <= 109
    }

    private var pageSwipe: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard !reduceMotion, !ownsScrub(value.startLocation) else { return }
                let dx = value.translation.width
                guard abs(dx) > abs(value.translation.height) else { return }
                if (controlPage == 0 && dx > 0) || (controlPage == pageCount - 1 && dx < 0) {
                    pageDrag = 0
                    return
                }
                pageDrag = dx
            }
            .onEnded { value in
                guard !ownsScrub(value.startLocation) else { return }
                let dx = value.translation.width
                var target = controlPage
                if abs(dx) > abs(value.translation.height) {
                    if dx < -60, controlPage < pageCount - 1 { target += 1 }
                    if dx > 60, controlPage > 0 { target -= 1 }
                }
                withAnimation(.nano(PlayerTransitions.nowPlayingPage)) {
                    if target != controlPage { controlPage = target }
                    pageDrag = 0
                }
            }
    }

    private var extraInfo: NowPlayingExtraInfo? {
        NowPlayingExtraInfo.content(for: store.playback.currentTrack)
    }

    private func extraInfoText(_ extra: NowPlayingExtraInfo) -> String {
        switch extra {
        case let .lyrics(text): text
        // 0x0dad0d41 (zh_TW without the firmware's zero-width line-break hints).
        case .loadFailed: zh ? "已偵測到歌詞，但無法擷取" : "Lyrics detected, but unable to retrieve"
        }
    }

    /// Debug only: `-nano6DebugNowPlayingPage 1` opens the second page, `2` the lyrics page;
    /// `-nano6DebugControls YES` shows the controls at once.
    private static var initialPage: Int {
        #if DEBUG
        UserDefaults.standard.integer(forKey: "nano6DebugNowPlayingPage")
        #else
        0
        #endif
    }

    private static var startsWithControls: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "nano6DebugControls")
        #else
        false
        #endif
    }

    private var repeatIcon: String {
        switch store.playback.repeatMode {
        case .off: "n6_1151"
        case .all: "n6_1152"
        case .one: "n6_1153"
        }
    }
}

/// The volume the crown brings up on Now Playing.
struct Nano6VolumeCard: View {
    let volume: Double
    var body: some View {
        HStack(spacing: 4) {
            NanoImage("n6_1412").frame(width: 20, height: 20)
            Nano6Slider(value: .constant(min(max(volume, 0), 1)), range: 0...1, width: 150)
            NanoImage("n6_1413").frame(width: 24, height: 20)
        }
        .frame(width: 230, height: 58)
        .background { Nano6Slice(name: "n6_0193", side: 11, ends: 20) }
        .accessibilityElement()
        .accessibilityLabel("Volume")
        .accessibilityValue("\(Int((volume * 100).rounded())) percent")
    }
}

/// ⓘ on Now Playing: tap or drag along the dots to rate, and the album's songs (p.20, 25).
struct NowPlayingAlbumView: View {
    let store: PlayerOSStore

    var body: some View {
        let language = store.settings.language
        let track = store.playback.currentTrack
        let album = track.map { store.catalog.tracks(in: .album(MusicCatalog.albumKey($0))) } ?? []
        Nano6ListPage(store: store, title: track?.displayAlbum(language) ?? "") {
            rating(track)
            ForEach(album.indices, id: \.self) { i in
                let t = album[i]
                NanoListRow(title: t.displayTitle(language), subtitle: NowPlayingTimes.text(t.duration),
                            isActive: t.id == track?.id, isDimmed: !t.isPlayable, showsChevron: false) {
                    if t.id == track?.id { store.pop() } else if store.playFromList(album, startAt: i) {
                        // Back on the playing screen, not a second one on top.
                        let first = store.navigationStack.firstIndex(of: .nowPlaying) ?? 0
                        store.navigationStack = Array(store.navigationStack.prefix(first + 1))
                    }
                }
            }
        }
    }

    private func rating(_ track: MusicTrack?) -> some View {
        let stars = track?.rating ?? 0
        return HStack(spacing: 0) {
            ForEach(1...5, id: \.self) { n in
                NanoImage(n <= stars ? "n6_1074" : "n6_1162")
                    .frame(width: n <= stars ? 27 : 11, height: n <= stars ? 26 : 11)
                    .frame(width: 40, height: 48)
            }
        }
        .frame(width: 240, height: 48)
        .background { Nano6Slice(name: "n6_0216") }
        .contentShape(.rect)
        .nanoKeepsSwipe()
        .highPriorityGesture(DragGesture(minimumDistance: 0).onChanged { v in
            let n = v.location.x < 24 ? 0 : min(5, Int((v.location.x - 20) / 40) + 1)
            if n != store.playback.currentTrack?.rating { store.rateCurrentTrack(n) }
        })
        .accessibilityElement()
        .accessibilityLabel(Text(store.settings.language == .zhTW ? "評等" : "rating"))
        .accessibilityValue(Text("\(stars)"))
        .accessibilityAdjustableAction { store.rateCurrentTrack(stars + ($0 == .increment ? 1 : -1)) }
    }
}

public struct NanoListRow: View {
    let title: String
    var subtitle: String? = nil
    var sign: Nano6RowSign? = nil
    var color: Color? = nil
    var isActive: Bool = false
    /// Browse-only (Apple Music) items are drawn pale.
    var isDimmed: Bool = false
    var showsUnplayedDot: Bool = false
    /// A bitmap in place of the arrow.
    var trailing: String? = nil
    var showsChevron: Bool = true
    var onLongPress: (() -> Void)? = nil
    /// Off for a row that deletes or resets: Double Tap never does that.
    var allowsPress: Bool = true
    let action: () -> Void
    @Environment(\.nanoCrown) private var crown

    public var body: some View {
        if allowsPress {
            pressable.nanoTarget(title + "\n" + (subtitle ?? ""), press: select)
        } else {
            pressable
        }
    }

    private func select() {
        crown?.touched()
        NanoAssetLoader.shared.playSound(named: "VoiceOver_Select.wav")
        action()
    }

    @ViewBuilder
    private var pressable: some View {
        if let onLongPress {
            // `TSilverContextualMenuOverlayCntlr`: a long press opens the song menu;
            // high priority keeps the row's gesture ahead of the global hold-to-home.
            row.highPriorityGesture(
                LongPressGesture(minimumDuration: 0.6).onEnded { _ in onLongPress() }
            )
        } else {
            row
        }
    }

    private var row: some View {
        Button(action: select) {
            Nano6RowBody(title: title, subtitle: subtitle, sign: sign, color: isActive ? Nano6Color.blue : color,
                         isDimmed: isDimmed, showsDot: showsUnplayedDot) { pressed in
                if let trailing {
                    NanoImage(trailing).frame(width: 28, height: 28).padding(.trailing, 6)
                } else if showsChevron {
                    Nano6Chevron(pressed: pressed)
                }
            }
        }
        .buttonStyle(Nano6RowStyle())
    }
}

/// Lets the last rows of a list scroll clear of the bottom corners in fill mode, so
/// content that starts `horizontalPadding` in from the edge (a row's title is 12 in) can
/// always be brought fully into view. No effect at 1:1.
private struct NanoListClearance: ViewModifier {
    @GestureState private var isDragged = false
    @State private var dragFrom: Double?
    @State private var isMoving = false
    @Environment(\.nanoCanvas) private var canvas
    @Environment(\.nanoListScroller) private var scroller
    @Environment(\.nanoCrown) private var crown
    @Environment(\.nanoLayer) private var layer
    let horizontalPadding: Double

    func body(content: Content) -> some View {
        // Clipped: a watchOS ScrollView draws its rows outside its frame, so scrolled
        // rows covered the status bar. On the nano 6 the status bar stays on top and the
        // list scrolls under it (the guide's "tap the status bar to go to the top of the
        // list" needs the bar to stay visible).
        let cleared = content.contentMargins(
            .bottom,
            CGFloat(canvas.edgeClearance(horizontalPadding: horizontalPadding).bottom),
            for: .scrollContent
        )
        .clipped()
        if let scroller {
            @Bindable var scroller = scroller
            cleared
                .scrollPosition($scroller.position)
                // One drag has one scroller: the list stays off until a drag by hand has ended.
                .scrollDisabled(crown?.isUsed == true || crown?.isReclaiming == true || isDragged)
                .onScrollPhaseChange { old, phase in
                    isMoving = phase != .idle
                    if old != .idle, phase == .idle { crown?.reclaim() }
                }
                .onScrollGeometryChange(for: [Double].self) { g in
                    [g.contentOffset.y + g.contentInsets.top,
                     g.contentSize.height + g.contentInsets.top + g.contentInsets.bottom - g.containerSize.height]
                } action: { _, now in
                    scroller.offset = now[0]
                    scroller.end = now[1]
                    crown?.keepOffset(now[0], layer: layer)
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(NanoCanvasSpace.name)) } action: {
                    scroller.viewport = $0
                }
                // The first drag after the crown was used: the list itself is still off, so
                // nothing else keeps the row under the finger from being pressed.
                .highPriorityGesture(
                    DragGesture(minimumDistance: 4)
                        .updating($isDragged) { _, on, _ in on = true }
                        .onChanged { drag in
                            let from = dragFrom ?? scroller.offset + drag.translation.height
                            dragFrom = from
                            scroller.scroll(to: from - drag.translation.height)
                        }
                        .onEnded { drag in
                            let rest = drag.translation.height - drag.predictedEndTranslation.height
                            withAnimation(.easeOut(duration: 0.4)) { scroller.scroll(by: rest) }
                            // By now the crown counts as put down, so the list may have taken it.
                            Task {
                                try? await Task.sleep(for: .milliseconds(500))
                                if !isMoving { crown?.reclaim() }
                            }
                        },
                    including: crown?.isUsed == true || isDragged ? .all : .subviews
                )
                .onChange(of: isDragged) { _, on in if !on { dragFrom = nil } }
        } else {
            cleared
        }
    }
}

extension View {
    func nanoListClearance(horizontalPadding: Double = 12) -> some View {
        modifier(NanoListClearance(horizontalPadding: horizontalPadding))
    }
}

/// The current item's artwork: the synced picture if there is one, otherwise the
/// firmware's "no artwork" picture for its kind.
struct TrackArtwork: View {
    let track: MusicTrack?
    /// What stands in for a missing picture, when it is not the item's own kind.
    var placeholder: String? = nil
    /// The shared player's cover, which is not a file in the nano library.
    var shared: Bool = false
    @Environment(NanoServices.self) private var services: NanoServices?

    var body: some View {
        if let image = picture {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            NanoImage(placeholder ?? track?.displayArtworkAsset ?? MediaKind.song.placeholderArtwork, contentMode: .fill)
        }
    }

    private var picture: UIImage? {
        #if os(iOS)
        if shared, let image = Nano6SharedFollow.shared.artwork { return image }
        #endif
        guard let track, let url = services?.library?.artworkURL(for: track) else { return nil }
        return ArtworkCache.shared.image(at: url)
    }
}

@MainActor
final class ArtworkCache {
    static let shared = ArtworkCache()
    private let cache = NSCache<NSURL, UIImage>()

    func image(at url: URL) -> UIImage? {
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(image, forKey: url as NSURL)
        return image
    }
}

