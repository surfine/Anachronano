import NanoOnWatchCore
import OSLog
import SwiftUI

// Playlist creation and editing on the nano (user guide MA1624 p.21–22, figures on both
// pages; p.9 "In some lists, such as Playlists, flick down to show editing controls").
//
// Firmware evidence used here:
// - strings (SilverDB): Add 0x0dad0cb5, Edit 0x0dad0cb7, Done 0x0dad0cb8, Delete 0x0dad0cba,
//   Add All Songs 0x0dad0cbb, New Playlist %lu 0x0dad0ca9, Cancel 0x0dad0ad8,
//   delete-circle a11y 0x0dad0af3 / 0x0dad0af4.
// - bitmaps (SilverImagesDB): bar background n7_0179; bar buttons n7_0148/0149 (grey-blue,
//   normal/pressed) and n7_0150/0151 (blue, Done); Delete n7_0152/0153 (red); delete circle
//   n7_0171 (minus) and n7_0170 (turned, Delete showing); reorder grip n7_0176.
// - layout: measured from the p.21 (Playlists, Add | Edit) and p.22 (Done | Add, circles,
//   Delete, grips) figures, 376 px wide = 240 nano px (× 0.638).
//
// Apple Music (device account, MusicKit): Done makes the playlist with
// `MusicLibrary.createPlaylist`; Add on a playlist uses `MusicLibrary.add(_:to:)`; removed
// rows and a new order go through `MusicLibrary.edit(_:items:)`, which only works on playlists
// this app created. MusicKit cannot delete a playlist. Edits it refuses are kept in this app
// only (`PlayerPlaylistOverlay`): the playlist or song is gone from the nano and stays in
// Apple Music.

/// The overlay of local edits, the Add draft, and the calls into the account backend.
@MainActor
@Observable
final class Nano7PlaylistEditStore {
    static let shared = Nano7PlaylistEditStore()
    private static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "playlist-edit")

    private var edits: PlaylistEdits { .shared }
    var overlay: PlayerPlaylistOverlay { edits.overlay }
    /// The Add session (category picker on the stack).
    private(set) var draft: PlayerPlaylistDraft?
    @ObservationIgnored private var returnDepth = 0

    private init() {}

    // MARK: Add

    func isAdding(_ router: Nano7Router) -> Bool {
        draft != nil && router.musicStack.contains(.playlistAdd)
    }

    func startAdding(_ target: PlayerPlaylistDraft.Target, router: Nano7Router) {
        draft = PlayerPlaylistDraft(target: target)
        returnDepth = router.musicStack.count
        router.push(.playlistAdd)
    }

    func add(_ songs: [MusicEntry]) { draft?.add(songs) }

    /// The name Done will give a new playlist (0x0dad0ca9 in the nano's language).
    func pendingName(existing: [MusicEntry]) -> String {
        let assets = Nano7Assets.shared
        let key = String(format: "0x%08x", PlayerPlaylistNaming.formatKey)
        let formats = ["en", "zh_TW"].compactMap { assets.strings[key]?[$0] } + [PlayerPlaylistNaming.englishFormat]
        let n = PlayerPlaylistNaming.nextNumber(existing: existing.map(\.title), formats: formats)
        return PlayerPlaylistNaming.name(n, format: assets.string(PlayerPlaylistNaming.formatKey,
                                                                 PlayerPlaylistNaming.englishFormat))
    }

    /// Done: create (or add to) the playlist, then go back to where Add was tapped.
    func finishAdding(router: Nano7Router, accounts: MusicAccountModel) {
        guard let d = draft else { return }
        let name = pendingName(existing: accounts.library.playlists)
        draft = nil
        let depth = min(returnDepth, router.musicStack.count)
        withAnimation(.nano7(Nano7Transitions.navigationPush)) {
            router.musicStack = Array(router.musicStack.prefix(depth))
        }
        guard !d.items.isEmpty else { return } // nothing added: no empty playlist (inferred)
        let backend = accounts.current
        Task {
            do {
                switch d.target {
                case .newPlaylist:
                    try await edits.create(name, songs: d.items, backend: backend)
                case let .existing(id):
                    let playlist = accounts.library.playlists.first { $0.id == id }
                        ?? MusicEntry(id: id, kind: .playlist, title: "", isLibrary: true, canEdit: true)
                    try await backend.add(d.items, to: playlist)
                }
            } catch {
                Self.log.error("add: \(error.localizedDescription, privacy: .public)")
                accounts.showNotice(MusicNotice(text: error.localizedDescription, kind: .error))
            }
        }
    }

    // MARK: Edit

    /// Deletes a playlist from the nano: a saved Genius playlist is really deleted (it lives
    /// in this app); an Apple Music or imported playlist is hidden here and stays in Apple Music.
    func deletePlaylist(id: String, isGenius: Bool) {
        if isGenius {
            Nano7GeniusStore.shared.delete(id: id)
        } else {
            edits.hide(id)
        }
    }

    /// The songs after a remove or a move: Apple Music first, else kept locally.
    func commit(_ songs: [MusicEntry], removed: String?, playlist: MusicEntry, backend: any MusicAccountBackend) async {
        await edits.commit(songs, removed: removed, playlist: playlist, backend: backend)
    }

    /// Add on a playlist's bar: only where new songs can really be added.
    func canAdd(to playlist: MusicEntry) -> Bool {
        !ImportedPlaylist.isImportedID(playlist.id) && (playlist.canEdit || overlay.createdByApp.contains(playlist.id))
    }
}

// MARK: - Bar and buttons

/// The bar that appears above the first row when the list is flicked down: the toolbar
/// strip `n7_0179`, two 110-pixel buttons (p.21 figure: Add | Edit; p.22: Done | Add).
struct Nano7PlaylistBar<Left: View, Right: View>: View {
    @ViewBuilder let left: () -> Left
    @ViewBuilder let right: () -> Right

    var body: some View {
        ZStack(alignment: .topLeading) {
            N7Image(index: 179, width: 240, height: 48)
            left().offset(x: 5, y: 6)
            right().offset(x: 125, y: 6)
        }
        .frame(width: 240, height: 48, alignment: .topLeading)
    }
}

/// A firmware bar button: stretchable 13×35 bitmap (6-pixel caps), bold white title.
struct Nano7BitmapButton: View {
    enum Look {
        case plain, done, delete
        var images: (normal: Int, pressed: Int) {
            switch self {
            case .plain: (148, 149)
            case .done: (150, 151)
            case .delete: (152, 153)
            }
        }
    }

    let title: String
    var look: Look = .plain
    var width: CGFloat = 110
    var size: CGFloat = 17
    let action: () -> Void

    var body: some View {
        Button(action: action) { EmptyView() }
            .buttonStyle(Style(title: title, look: look, width: width, size: size))
            .accessibilityLabel(Text(title))
    }

    private struct Style: ButtonStyle {
        let title: String
        let look: Look
        let width: CGFloat
        let size: CGFloat

        func makeBody(configuration: Configuration) -> some View {
            let index = configuration.isPressed ? look.images.pressed : look.images.normal
            ZStack {
                if let ui = Nano7Assets.shared.image(index) {
                    Image(uiImage: ui)
                        .resizable(capInsets: EdgeInsets(top: 0, leading: 6, bottom: 0, trailing: 6), resizingMode: .stretch)
                }
                Text(title)
                    .nano7Text(bold: true, size: size, color: .white, shadow: Color(white: 0, opacity: 0.45))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 6)
            }
            .frame(width: width, height: 35)
            .contentShape(.rect)
        }
    }
}

private func s(_ key: UInt32, _ fallback: String) -> String { Nano7Assets.shared.string(key, fallback) }

/// One row in edit mode (p.22 figure): delete circle, title and grey subtitle cut at the
/// box edge, optional grip, and the red Delete button over the right side once armed.
struct Nano7PlaylistEditRow: View {
    let title: String
    var subtitle: String?
    let armed: Bool
    var grip = false
    let toggle: () -> Void
    let delete: () -> Void

    var body: some View {
        let textWidth: CGFloat = armed ? 118 : (grip ? 160 : 185)
        ZStack(alignment: .topLeading) {
            Color.white
            Button(action: toggle) {
                N7Image(index: armed ? 170 : 171)
                    .frame(width: 46, height: 58)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(s(armed ? 0x0dad_0af4 : 0x0dad_0af3,
                                  armed ? "Delete, button. Double-tap to cancel deletion." : "Delete, button. Double-tap to mark deletion."))
            VStack(alignment: .leading, spacing: 0) {
                Nano7MarqueeText(text: title, bold: true, size: subtitle == nil ? 19 : 18, color: .black,
                                 width: textWidth, trigger: 0, clips: true)
                if let subtitle {
                    Nano7MarqueeText(text: subtitle, bold: false, size: 15, color: Color(white: 0.5),
                                     width: textWidth, trigger: 0, clips: true)
                }
            }
            .frame(width: textWidth, height: 57, alignment: .leading)
            .offset(x: 47)
            if armed {
                Nano7BitmapButton(title: s(0x0dad_0cba, "Delete"), look: .delete, width: 66, size: 15, action: delete)
                    .offset(x: 169, y: 11)
            } else if grip {
                N7Image(index: 176).offset(x: 212, y: 21)
            }
            Rectangle().fill(Color(white: PlayerListMetrics.separatorGray)).frame(width: 240, height: 1).offset(y: 57)
        }
        .frame(width: 240, height: PlayerListMetrics.rowHeight, alignment: .topLeading)
    }
}

/// Delete a playlist: Delete or Cancel (guide p.22 "If you tapped the wrong playlist, tap
/// Cancel"), drawn as Reset Settings' sheet. The firmware's line 0x0dad0ca8 ("This playlist
/// will also be deleted from your iTunes library") is left out: here it is not true.
struct Nano7PlaylistDeleteSheet: View {
    let height: CGFloat
    let cancel: () -> Void
    let delete: () -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.4)
            LinearGradient(colors: [Color(white: 0.35, opacity: 0.96), Color(white: 0.1, opacity: 0.96)],
                           startPoint: .top, endPoint: .bottom)
                .frame(width: 240, height: 128)
                .offset(y: height - 128)
            Nano7FirmwareButton(title: s(0x0dad_0cba, "Delete"), style: .red, width: 226, action: delete)
                .offset(x: 7, y: height - 116)
            Nano7FirmwareButton(title: s(0x0dad_0ad8, "Cancel"), style: .grey, width: 226, action: cancel)
                .offset(x: 7, y: height - 60)
        }
        .frame(width: 240, height: height, alignment: .topLeading)
    }
}

// MARK: - Playlists

/// Music › Playlists with the hidden bar: Add | Edit; in edit mode Done | Add and a delete
/// circle beside every playlist.
struct Nano7PlaylistsScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    @State private var store = Nano7PlaylistEditStore.shared
    @State private var genius = Nano7GeniusStore.shared
    @State private var edit = PlayerPlaylistEditState()
    @State private var confirm: (id: String, genius: Bool)?
    @State private var barHidden = false
    @State private var scroll = ScrollPosition(idType: String.self)

    private struct Item: Identifiable {
        let id: String
        let title: String
        let genius: Bool
        var entry: MusicEntry?
    }

    /// Song counts by playlist ID, loaded as rows appear (guide p.21: "85 Songs" under
    /// each playlist).
    @State private var counts: [String: Int] = [:]

    private var items: [Item] {
        genius.saved.map { Item(id: $0.id, title: $0.seed.title, genius: true) }
            + store.overlay.visiblePlaylists(accounts.library.playlists)
                .map { Item(id: $0.id, title: $0.title, genius: false, entry: $0) }
    }

    /// "%d Songs" / "1 Song" (0x0dad0c83 / 0x0dad0c84), as on the guide's p.21 figure.
    private func countText(_ n: Int?) -> String? {
        guard let n else { return nil }
        return n == 1 ? s(0x0dad_0c84, "1 Song") : String(format: s(0x0dad_0c83, "%d Songs"), n)
    }

    private func loadCount(_ item: Item) async {
        guard counts[item.id] == nil else { return }
        if item.genius {
            counts[item.id] = genius.saved.first { $0.id == item.id }?.songs.count
        } else if let e = item.entry {
            let songs: [MusicEntry]
            if ImportedPlaylist.isImportedID(e.id) {
                songs = imported.library.entries(inPlaylist: e.id)
            } else {
                let backend = accounts.current
                guard backend.access == .ready, let list = try? await backend.children(of: e) else { return }
                songs = list
            }
            counts[item.id] = store.overlay.apply(to: songs, playlist: e.id).count
        }
    }

    var body: some View {
        let adding = store.isAdding(router)
        let rows = items
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                Nano7TitleBar(title: s(0x0dad_0aca, "Playlists"), playback: playback)
                if accounts.library.isWaitingForFirstData {
                    ZStack { Color.white; Nano7GeniusLoading(label: "Loading") }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if !adding {
                                bar.id("bar")
                            }
                            if !adding && !edit.isEditing {
                                // Guide p.21 figure: "Genius" with the atom (`n7_1199`／`1200`)
                                // heads the list; it opens the song list to start from
                                // (`MediaList_MediaBrowser_SeedTrack_Screen`).
                                Nano7Row(icon: (1199, 1200), title: "Genius", chevron: true) {
                                    router.push(.geniusSeedPicker)
                                }
                                .id("genius")
                            }
                            ForEach(rows) { item in
                                row(item, adding: adding).id(item.id)
                                    .task(id: item.id) { await loadCount(item) }
                            }
                            // A short list still scrolls far enough to hide the bar.
                            Color.clear.containerRelativeFrame(.vertical) { h, _ in
                                max(0, h - CGFloat(rows.count + (adding ? 0 : 1)) * PlayerListMetrics.rowHeight)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollPosition($scroll, anchor: .top)
                    .onAppear {
                        // Start with the bar scrolled out of sight under the title bar: the
                        // Genius row is always the first row.
                        guard !barHidden, !adding, !edit.isEditing else { return }
                        barHidden = true
                        DispatchQueue.main.async { scroll.scrollTo(id: "genius", anchor: .top) }
                    }
                }
            }
            if let c = confirm {
                GeometryReader { g in
                    Nano7PlaylistDeleteSheet(height: g.size.height, cancel: { confirm = nil }) {
                        store.deletePlaylist(id: c.id, isGenius: c.genius)
                        confirm = nil
                    }
                }
            }
        }
        .task { accounts.library.activate() }
    }

    private var bar: some View {
        Nano7PlaylistBar {
            if edit.isEditing {
                Nano7BitmapButton(title: s(0x0dad_0cb8, "Done"), look: .done) { edit.end() }
            } else {
                addButton
            }
        } right: {
            if edit.isEditing { addButton } else {
                Nano7BitmapButton(title: s(0x0dad_0cb7, "Edit")) { edit.begin() }
            }
        }
    }

    private var addButton: some View {
        Nano7BitmapButton(title: s(0x0dad_0cb5, "Add")) {
            edit.end()
            store.startAdding(.newPlaylist, router: router)
        }
    }

    @ViewBuilder
    private func row(_ item: Item, adding: Bool) -> some View {
        if edit.isEditing && !adding {
            Nano7PlaylistEditRow(title: item.title, subtitle: countText(counts[item.id]), armed: edit.armed == item.id) {
                edit.toggleArm(item.id)
            } delete: {
                if edit.confirmDelete(item.id) { confirm = (item.id, item.genius) }
            }
        } else {
            // Guide p.21 figure: playlist icon (`n7_1203`／`1204`; the gear `n7_1201` is a
            // smart playlist, which MusicKit does not tell apart) and the song count.
            // Saved Genius playlists take the atom (inferred: not in the figure).
            Nano7Row(icon: item.genius ? (1199, 1200) : (1203, 1204), title: item.title,
                     subtitle: countText(counts[item.id]), chevron: true) {
                if item.genius {
                    router.push(.savedGenius(id: item.id))
                } else if let e = item.entry {
                    router.push(.entry(e))
                }
            }
        }
    }
}

// MARK: - One playlist

/// A playlist's songs. Flick down: Add | Edit (inferred from the list's bar); edit mode:
/// Done | Add, delete circles and grips (p.22 figure). While adding (the playlist was
/// opened from Add's category list) a tap adds instead of playing.
struct Nano7PlaylistDetailScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    let imported: ImportedSongStore
    let playlist: MusicEntry
    @State private var store = Nano7PlaylistEditStore.shared
    @State private var loaded: [MusicEntry]?
    @State private var edit = PlayerPlaylistEditState()
    @State private var scroll = ScrollPosition(idType: Int.self)
    @State private var dragFrom: Int?
    @State private var dragY: CGFloat = 0
    @State private var barHidden = false

    private var songs: [MusicEntry] {
        store.overlay.apply(to: loaded ?? [], playlist: playlist.id)
    }

    var body: some View {
        let adding = store.isAdding(router)
        let list = songs
        VStack(spacing: 0) {
            Nano7TitleBar(title: playlist.title, playback: playback)
            if loaded == nil {
                ZStack { Color.white; Nano7GeniusLoading(label: "Loading") }
            } else if list.isEmpty && adding {
                Nano7NoMusic(height: nil)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if !adding {
                            bar.id(-1)
                        } else if !list.isEmpty {
                            Nano7Row(icon: nil, title: s(0x0dad_0cbb, "Add All Songs"), chevron: false) {
                                store.add(list)
                            }
                        }
                        ForEach(list.indices, id: \.self) { i in
                            row(i, list, adding: adding).id(i)
                        }
                        Color.clear.containerRelativeFrame(.vertical) { h, _ in
                            max(0, h - CGFloat(list.count) * PlayerListMetrics.rowHeight)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollPosition($scroll, anchor: .top)
                .scrollDisabled(dragFrom != nil)
                .onChange(of: list.isEmpty, initial: true) { _, empty in
                    guard !barHidden, !adding, !empty, !edit.isEditing else { return }
                    barHidden = true
                    DispatchQueue.main.async { scroll.scrollTo(id: 0, anchor: .top) }
                }
            }
        }
        .task(id: accounts.current.revision) { await load() }
        .task(id: imported.library) { await load() }
    }

    private func load() async {
        let backend = accounts.current
        if ImportedPlaylist.isImportedID(playlist.id) {
            loaded = imported.library.entries(inPlaylist: playlist.id)
        } else {
            loaded = backend.access == .ready ? ((try? await backend.children(of: playlist)) ?? []) : []
        }
    }

    private var bar: some View {
        let canAdd = store.canAdd(to: playlist)
        return Nano7PlaylistBar {
            if edit.isEditing {
                Nano7BitmapButton(title: s(0x0dad_0cb8, "Done"), look: .done) { edit.end() }
            } else if canAdd {
                addButton
            }
        } right: {
            if edit.isEditing {
                if canAdd { addButton }
            } else {
                Nano7BitmapButton(title: s(0x0dad_0cb7, "Edit")) { edit.begin() }
            }
        }
    }

    private var addButton: some View {
        Nano7BitmapButton(title: s(0x0dad_0cb5, "Add")) {
            edit.end()
            store.startAdding(.existing(id: playlist.id), router: router)
        }
    }

    @ViewBuilder
    private func row(_ i: Int, _ list: [MusicEntry], adding: Bool) -> some View {
        let e = list[i]
        let subtitle = e.artist.isEmpty ? s(Nano7StringKey.unknownArtist, "Unknown Artist") : e.artist
        if edit.isEditing && !adding {
            Nano7PlaylistEditRow(title: e.title, subtitle: subtitle, armed: edit.armed == "\(i)", grip: true) {
                edit.toggleArm("\(i)")
            } delete: {
                guard edit.confirmDelete("\(i)") else { return }
                var next = list
                next.remove(at: i)
                Task { await store.commit(next, removed: e.id, playlist: playlist, backend: accounts.current) }
            }
            .overlay(alignment: .topLeading) {
                // The grip (n7_0176) drags the row; it lands on whole rows.
                Color.clear.frame(width: 44, height: 58).contentShape(.rect).offset(x: 196)
                    .gesture(DragGesture(minimumDistance: 2).onChanged { v in
                        dragFrom = i
                        dragY = v.translation.height
                    }.onEnded { v in
                        let to = PlayerPlaylistOverlay.dragTarget(from: i, translation: v.translation.height,
                                                                  rowHeight: PlayerListMetrics.rowHeight, count: list.count)
                        dragFrom = nil
                        dragY = 0
                        guard to != i else { return }
                        let next = PlayerPlaylistOverlay.move(list, from: i, to: to)
                        Task { await store.commit(next, removed: nil, playlist: playlist, backend: accounts.current) }
                    })
                    .allowsHitTesting(edit.armed == nil)
            }
            .offset(y: dragFrom == i ? dragY : 0)
            .zIndex(dragFrom == i ? 1 : 0)
        } else {
            Nano7Row(icon: nil, title: e.title, subtitle: subtitle, chevron: false) {
                if adding {
                    store.add([e])
                } else {
                    playback.play(list, startAt: i)
                    router.push(.nowPlaying)
                }
            }
        }
    }
}

// MARK: - Add: pick a category

/// Add › "Tap a category (Songs, Albums, …), then tap the items you want to add" (p.21).
/// The Music menu's categories that hold songs; Podcasts are left out because an Apple
/// Music playlist cannot hold podcast episodes. Done (blue, left as on p.22) ends it.
struct Nano7PlaylistAddScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let accounts: MusicAccountModel
    @State private var store = Nano7PlaylistEditStore.shared

    private static let categories: [Nano7MusicCategory] = [.playlists, .artists, .albums, .songs, .genres,
                                                           .composers, .compilations]

    var body: some View {
        VStack(spacing: 0) {
            Nano7TitleBar(title: title, playback: playback)
            ScrollView {
                LazyVStack(spacing: 0) {
                    Nano7PlaylistBar {
                        Nano7BitmapButton(title: s(0x0dad_0cb8, "Done"), look: .done) {
                            store.finishAdding(router: router, accounts: accounts)
                        }
                    } right: {
                        EmptyView()
                    }
                    ForEach(Self.categories, id: \.self) { c in
                        Nano7Row(icon: c.iconIndex, title: s(c.titleKey, c.englishTitle), chevron: true) {
                            router.push(.category(c))
                        }
                    }
                }
            }
        }
    }

    /// The name the playlist will get (new) or has (existing). Inferred: no capture of
    /// this screen's title.
    private var title: String {
        switch store.draft?.target {
        case let .existing(id)?:
            accounts.library.playlists.first { $0.id == id }?.title ?? s(0x0dad_0aca, "Playlists")
        default:
            store.pendingName(existing: accounts.library.playlists)
        }
    }
}
