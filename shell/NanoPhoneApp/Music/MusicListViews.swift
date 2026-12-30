import NanoOnWatchCore
import SwiftUI

/// Loads a list from the backend and keeps its state (loading, error, items).
@MainActor
@Observable
final class EntryLoader {
    private(set) var items: [MusicEntry] = []
    private(set) var isLoading = false
    private(set) var error: String?

    func load(_ fetch: () async throws -> [MusicEntry]) async {
        isLoading = true
        defer { isLoading = false }
        do {
            items = try await fetch()
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// One library section: playlists, artists, albums or songs.
struct EntryListView: View {
    let backend: any MusicAccountBackend
    let kind: MusicEntryKind
    @State private var loader = EntryLoader()
    @State private var creating = false

    var body: some View {
        EntryRows(backend: backend, entries: loader.items)
            .overlay { LoadState(loader: loader, emptyTitle: "沒有\(kind.listTitle)", symbol: kind.symbol) }
            .navigationTitle(kind.listTitle)
            .toolbar {
                if kind == .playlist, MusicEditActions.forPlaylistList(backend.capabilities).createPlaylist {
                    Button("新增播放列表", systemImage: "plus") { creating = true }
                }
            }
            .newPlaylistAlert(isPresented: $creating, backend: backend, songs: [])
            .task(id: backend.revision) { await loader.load { try await backend.library(kind) } }
            .refreshable { await loader.load { try await backend.library(kind) } }
    }
}

/// What is inside a playlist, album or artist.
struct EntryDetailView: View {
    let backend: any MusicAccountBackend
    let entry: MusicEntry
    @State private var loader = EntryLoader()
    @State private var addingSongs = false

    var body: some View {
        let actions = MusicEditActions.forPlaylist(backend.capabilities, isEditable: backend.isEditable(entry))
        EntryRows(backend: backend, entries: loader.items)
            .overlay { LoadState(loader: loader, emptyTitle: entry.kind == .artist ? "沒有專輯" : "沒有歌曲", symbol: "music.note") }
            .navigationTitle(entry.title)
            .toolbar {
                if entry.kind == .playlist, actions.addSongsToThisPlaylist {
                    Button("加入歌曲", systemImage: "plus") { addingSongs = true }
                }
            }
            .sheet(isPresented: $addingSongs) { AddSongsSheet(backend: backend, playlist: entry) }
            .task(id: backend.revision) { await loader.load { try await backend.children(of: entry) } }
    }
}

/// Rows for a mixed list: songs play (from their position), the rest open.
struct EntryRows: View {
    let backend: any MusicAccountBackend
    let entries: [MusicEntry]

    var body: some View {
        let songs = entries.filter { $0.kind == .song }
        List {
            ForEach(entries) { e in
                if e.kind == .song {
                    SongRow(backend: backend, song: e, queue: songs)
                } else {
                    NavigationLink(value: MusicRoute.entry(e)) { EntryLabel(entry: e) }
                }
            }
        }
    }
}

struct EntryLabel: View {
    let entry: MusicEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.title.isEmpty ? "未知" : entry.title)
            let sub = [entry.artist, entry.kind == .song ? entry.album : ""].filter { !$0.isEmpty }.joined(separator: " — ")
            if !sub.isEmpty {
                Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// A song: tap to play the list from here; the context menu holds the edits the
/// account can do.
struct SongRow: View {
    let backend: any MusicAccountBackend
    let song: MusicEntry
    let queue: [MusicEntry]
    @State private var addingToPlaylist = false
    @State private var error: String?

    var body: some View {
        let actions = MusicEditActions.forItem(backend.capabilities, entry: song, hasEditablePlaylist: true)
        Button {
            Task {
                do {
                    try await backend.play(queue, startAt: queue.firstIndex(of: song) ?? 0)
                } catch {
                    self.error = error.localizedDescription
                }
            }
        } label: {
            EntryLabel(entry: song).contentShape(.rect)
        }
        .tint(.primary)
        .contextMenu {
            if actions.addToLibrary {
                Button("加入資料庫", systemImage: "plus") {
                    Task {
                        do { try await backend.addToLibrary([song]) } catch { self.error = error.localizedDescription }
                    }
                }
            }
            if actions.addToPlaylist {
                Button("加入播放列表…", systemImage: "text.badge.plus") { addingToPlaylist = true }
            }
        }
        .sheet(isPresented: $addingToPlaylist) { AddToPlaylistSheet(backend: backend, songs: [song]) }
        .alert("無法完成", isPresented: Binding { error != nil } set: { if !$0 { error = nil } }) {
            Button("好", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }
}

/// Catalog search results, by kind, plus the local library hits (ticket H).
/// The local hits are computed from the background index on every keystroke
/// (under 100 ms for 50,000 songs, Core test); the account's catalog search
/// still arrives after a short pause.
struct SearchResultsSections: View {
    let backend: any MusicAccountBackend
    let library: MusicLibraryModel
    let term: String
    @State private var results = MusicSearchResults()
    @State private var error: String?

    var body: some View {
        let local = library.search(term)
        let songs = local + results.songs
        Group {
            if let error {
                Section { Text(error).foregroundStyle(.secondary) }
            } else if songs.isEmpty && results.albums.isEmpty && results.artists.isEmpty && results.playlists.isEmpty {
                Section { Text("沒有結果").foregroundStyle(.secondary) }
            }
            if !songs.isEmpty {
                Section("歌曲") {
                    ForEach(songs) { SongRow(backend: backend, song: $0, queue: songs) }
                }
            }
            ForEach([(MusicEntryKind.album, results.albums), (.artist, results.artists), (.playlist, results.playlists)], id: \.0) { kind, list in
                if !list.isEmpty {
                    Section(kind.listTitle) {
                        ForEach(list) { e in NavigationLink(value: MusicRoute.entry(e)) { EntryLabel(entry: e) } }
                    }
                }
            }
        }
        .task(id: term) {
            try? await Task.sleep(for: .milliseconds(350)) // wait for the user to stop typing
            guard !Task.isCancelled else { return }
            do {
                results = try await backend.search(term)
                error = nil
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

/// Loading, error and empty overlays for a list.
struct LoadState: View {
    let loader: EntryLoader
    let emptyTitle: String
    let symbol: String

    var body: some View {
        if loader.isLoading && loader.items.isEmpty {
            ProgressView()
        } else if let e = loader.error, loader.items.isEmpty {
            ContentUnavailableView("無法載入", systemImage: "exclamationmark.triangle", description: Text(e))
        } else if loader.items.isEmpty && !loader.isLoading {
            ContentUnavailableView(emptyTitle, systemImage: symbol)
        }
    }
}

/// Pick a playlist the user may edit, or make a new one.
struct AddToPlaylistSheet: View {
    let backend: any MusicAccountBackend
    let songs: [MusicEntry]
    @Environment(\.dismiss) private var dismiss
    @State private var loader = EntryLoader()
    @State private var creating = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if MusicEditActions.forPlaylistList(backend.capabilities).createPlaylist {
                    Button("新增播放列表…", systemImage: "plus") { creating = true }
                }
                ForEach(loader.items.filter(backend.isEditable)) { p in
                    Button(p.title) {
                        Task {
                            do {
                                try await backend.add(songs, to: p)
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                    .tint(.primary)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("加入播放列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .newPlaylistAlert(isPresented: $creating, backend: backend, songs: songs) { dismiss() }
            .task { await loader.load { try await backend.library(.playlist) } }
        }
    }
}

/// Choose library songs to add to one playlist.
struct AddSongsSheet: View {
    let backend: any MusicAccountBackend
    let playlist: MusicEntry
    @Environment(\.dismiss) private var dismiss
    @State private var loader = EntryLoader()
    @State private var chosen: [MusicEntry] = []
    @State private var filter = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            let shown = loader.items.filter {
                filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) || $0.artist.localizedCaseInsensitiveContains(filter)
            }
            List(shown) { s in
                Button {
                    if let i = chosen.firstIndex(of: s) { chosen.remove(at: i) } else { chosen.append(s) }
                } label: {
                    HStack {
                        EntryLabel(entry: s)
                        Spacer()
                        Image(systemName: chosen.contains(s) ? "checkmark.circle.fill" : "circle").foregroundStyle(.tint)
                    }
                    .contentShape(.rect)
                }
                .tint(.primary)
            }
            .overlay { LoadState(loader: loader, emptyTitle: "資料庫裡沒有歌曲", symbol: "music.note") }
            .searchable(text: $filter, prompt: "資料庫裡的歌曲")
            .navigationTitle("加入「\(playlist.title)」")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("加入") {
                        Task {
                            do {
                                try await backend.add(chosen, to: playlist)
                                dismiss()
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                    }
                    .disabled(chosen.isEmpty)
                }
            }
            .alert("無法加入", isPresented: Binding { error != nil } set: { if !$0 { error = nil } }) {
                Button("好", role: .cancel) {}
            } message: { Text(error ?? "") }
            .task { await loader.load { try await backend.library(.song) } }
        }
    }
}

private struct NewPlaylistAlert: ViewModifier {
    @Binding var isPresented: Bool
    let backend: any MusicAccountBackend
    let songs: [MusicEntry]
    let done: () -> Void
    @State private var name = ""
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .alert("新增播放列表", isPresented: $isPresented) {
                TextField("名稱", text: $name)
                Button("取消", role: .cancel) { name = "" }
                Button("建立") {
                    let n = name.trimmingCharacters(in: .whitespaces)
                    name = ""
                    guard !n.isEmpty else { return }
                    Task {
                        do {
                            try await backend.createPlaylist(name: n, songs: songs)
                            done()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
            }
            .alert("無法建立播放列表", isPresented: Binding { error != nil } set: { if !$0 { error = nil } }) {
                Button("好", role: .cancel) {}
            } message: { Text(error ?? "") }
    }
}

extension View {
    func newPlaylistAlert(isPresented: Binding<Bool>, backend: any MusicAccountBackend, songs: [MusicEntry],
                          done: @escaping () -> Void = {}) -> some View {
        modifier(NewPlaylistAlert(isPresented: isPresented, backend: backend, songs: songs, done: done))
    }
}
