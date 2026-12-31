import NanoOnWatchCore
import SwiftUI

/// The playlist being changed, or the songs looking for one.
enum ClioPlaylistTask: Identifiable {
    case add([MusicEntry])
    case edit(MusicEntry, [MusicEntry])

    var id: String {
        switch self {
        case .add(let songs): "add:" + (songs.first?.id ?? "")
        case .edit(let playlist, _): "edit:" + playlist.id
        }
    }
}

extension View {
    /// Presented by the page in front, as `clioToast` is: Now Playing covers the root.
    func clioPlaylistSheets(runtime: ClioRuntime, active: Bool) -> some View {
        modifier(ClioPlaylistSheets(runtime: runtime, active: active))
    }
}

private struct ClioPlaylistSheets: ViewModifier {
    let runtime: ClioRuntime
    let active: Bool

    func body(content: Content) -> some View {
        let front = runtime.front
        content
            .sheet(item: Binding(get: { active ? front.playlist : nil }, set: { if active { front.playlist = $0 } })) { task in
                switch task {
                case .add(let songs): ClioAddToPlaylist(runtime: runtime, songs: songs)
                case .edit(let playlist, let songs): ClioEditPlaylist(runtime: runtime, playlist: playlist, songs: songs)
                }
            }
            .alert(String(localized: "Save a copy to edit?"),
                   isPresented: Binding(get: { active && front.copies != nil }, set: { if !$0, active { front.copies = nil } }),
                   presenting: front.copies) { copy in
                Button(String(localized: "Save a Copy")) { runtime.copyPlaylist(copy) }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: { _ in
                Text(String(localized: "Apple Music lets ClioPod change only the playlists made in ClioPod. The copy is saved to Apple Music, and so are your changes to it."))
            }
    }
}

/// A new playlist, or one that is there.
private struct ClioAddToPlaylist: View {
    let runtime: ClioRuntime
    let songs: [MusicEntry]
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var busy = false

    private var playlists: [MusicEntry] {
        ClioPlaylists.shown(runtime.accounts.library).filter { !ImportedPlaylist.isImportedID($0.id) }
    }

    var body: some View {
        ClioSheetPage(title: String(localized: "Add to playlist"),
                      subtitle: songs.count == 1 ? songs[0].title : String(localized: "\(songs.count) songs"),
                      closeTitle: String(localized: "Done"), onClose: { dismiss() }) {
            ClioInputField(placeholder: String(localized: "New playlist"), text: $name, searches: false, onSubmit: create)
                .accessibilityIdentifier("clio.playlist.name")
            if !name.trimmingCharacters(in: .whitespaces).isEmpty {
                ClioFilledButton(title: String(localized: "Create"), systemName: "plus", action: create)
            }
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(playlists) { playlist in
                    ClioListRow(title: playlist.title,
                                coverSeed: ClioArtwork.seed(title: playlist.title, artist: playlist.artist)) { add(to: playlist) }
                }
            }
        }
        .disabled(busy)
        .presentationDetents([.medium, .large])
    }

    private func create() {
        let title = name.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, !busy else { return }
        busy = true
        Task {
            await runtime.makePlaylist(title, songs: songs)
            dismiss()
        }
    }

    private func add(to playlist: MusicEntry) {
        let own = songs.filter { !ImportedSongLibrary.isImportedID($0.id) }
        guard !own.isEmpty else {
            runtime.toast = String(localized: "Songs from files can't go into an Apple Music playlist.")
            return dismiss()
        }
        busy = true
        Task {
            do {
                try await runtime.accounts.current.add(own, to: playlist)
                runtime.toast = String(localized: "Added to \(playlist.title).")
            } catch {
                runtime.toast = error.clioText
            }
            dismiss()
        }
    }
}

/// The songs with a handle to move them and a button to take them out. Nothing
/// goes to Apple Music until the checkmark.
private struct ClioEditPlaylist: View {
    let runtime: ClioRuntime
    let playlist: MusicEntry
    @State var songs: [MusicEntry]
    private let before: [MusicEntry]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var saving = false

    init(runtime: ClioRuntime, playlist: MusicEntry, songs: [MusicEntry]) {
        self.runtime = runtime
        self.playlist = playlist
        before = songs
        _songs = State(initialValue: songs)
    }

    var body: some View {
        let items = ClioUpNextItem.items(songs)
        ClioReorderList(items: items, isEnabled: !saving) { from, to in
            songs.move(fromOffsets: [from], toOffset: to)
        } header: {
            HStack(spacing: 12) {
                Text(playlist.title)
                    .font(ClioType.largeRow30(playlist.title))
                    .clioOnLight(.focus)
                    .lineLimit(1)
                Spacer(minLength: 8)
                ClioBuoy(systemName: "xmark", label: String(localized: "Cancel")) { dismiss() }
                ClioBuoy(systemName: "checkmark", label: String(localized: "Done"), action: save)
            }
            .padding(.top, 20)
            .padding(.bottom, 12)
        } row: { index, item in
            HStack(spacing: 4) {
                Button {
                    withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { _ = songs.remove(at: index) }
                } label: {
                    Image(systemName: "minus.circle")
                        .font(ClioType.icon)
                        .clioOnLight(.secondary)
                        .frame(width: 44, height: 44, alignment: .leading)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(String(localized: "Remove \(item.song.title)")))
                ClioListRow(title: item.song.title, subtitle: item.song.artist) {}
                    .allowsHitTesting(false)
            }
            .accessibilityAction(named: Text(String(localized: "Move up"))) {
                if index > 0 { songs.swapAt(index, index - 1) }
            }
            .accessibilityAction(named: Text(String(localized: "Move down"))) {
                if index + 1 < songs.count { songs.swapAt(index, index + 1) }
            }
        }
        .contentMargins(.horizontal, 20, for: .scrollContent)
        .scrollIndicators(.hidden)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(songs != before)
        .accessibilityIdentifier("clio.playlist.edit")
    }

    private func save() {
        guard songs != before else { return dismiss() }
        saving = true
        Task {
            if await PlaylistEdits.shared.replace(playlist, with: songs, backend: runtime.accounts.current) {
                if runtime.libraryTrail.drill?.id == playlist.id { runtime.libraryTrail.drill?.songs = songs }
                dismiss()
            } else {
                runtime.toast = String(localized: "Apple Music didn't take the change. Try again later.")
                saving = false
            }
        }
    }
}
