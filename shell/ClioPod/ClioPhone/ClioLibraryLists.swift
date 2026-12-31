import NanoOnWatchCore
import SwiftUI

/// What can be done with an opened list as a whole, above its songs.
struct ClioDrillActions: View {
    let drill: ClioLibraryView.Drill
    let runtime: ClioRuntime
    @State private var busy = false

    var body: some View {
        HStack(spacing: 20) {
            if drill.songs.count > 1 {
                ClioFilledButton(title: String(localized: "shuffle"), systemName: "shuffle") {
                    runtime.playShuffled(drill.songs)
                    if let source = drill.source { ClioQuickplay.shared.played(.music(source)) }
                }
            }
            if case .similar = drill.list {
                ClioFilledButton(title: String(localized: "refresh"), systemName: "arrow.clockwise") {
                    runtime.refreshSimilar(drill)
                }
                save
            } else if case .mix = drill.list {
                save
            } else if let playlist = drill.source, playlist.kind == .playlist {
                ClioFilledButton(title: String(localized: "edit"), systemName: "slider.horizontal.3") {
                    busy = true
                    Task {
                        await runtime.editPlaylist(playlist, songs: drill.songs)
                        busy = false
                    }
                }
                .disabled(busy)
            }
        }
        .padding(.bottom, 4)
    }

    private var save: some View {
        ClioFilledButton(title: String(localized: "save"), systemName: "plus") {
            busy = true
            Task {
                await runtime.makePlaylist(drill.title, songs: drill.songs)
                busy = false
            }
        }
        .disabled(busy)
    }
}

/// The songs with stars, five first. Rated anew, a song moves when the list is
/// opened again, not from under the finger.
struct ClioRatedList: View {
    let runtime: ClioRuntime
    let lit: String?
    let opened: (MusicEntry) -> Void
    @State private var groups: [(stars: Int, songs: [MusicEntry])]?

    var body: some View {
        let all = groups?.flatMap(\.songs) ?? []
        LazyVStack(alignment: .leading, spacing: 0) {
            if all.count > 1 {
                ClioFilledButton(title: String(localized: "shuffle"), systemName: "shuffle") { runtime.playShuffled(all) }
            }
            ForEach(groups ?? [], id: \.stars) { group in
                Text(ClioStars.text(group.stars))
                    .font(ClioType.secondary15())
                    .clioOnLight(.secondary)
                    .padding(.top, 14)
                    .padding(.bottom, 2)
                    .accessibilityLabel(Text(ClioStars.spoken(group.stars)))
                    .accessibilityAddTraits(.isHeader)
                ForEach(group.songs) { song in
                    ClioListRow(title: song.title, subtitle: song.artist, classical: song.isClassical) {
                        runtime.play(all, startAt: all.firstIndex(of: song) ?? 0)
                        ClioQuickplay.shared.played(.music(song))
                        opened(song)
                    }
                    .clioLitRow(lit == song.id)
                    .clioPlaced(song.id)
                    .contextMenu { ClioSongMenuItems(entry: song, runtime: runtime) }
                }
            }
            if groups?.isEmpty == true {
                Text(String(localized: "Songs you give stars show up here."))
                    .font(ClioType.body17())
                    .clioOnLight(.glow)
                    .padding(.top, 12)
            }
        }
        .task(id: [runtime.accounts.library.generation, StarStore.shared.old.count]) {
            groups = await StarStore.shared.rated(runtime.accounts.library.songs)
        }
    }
}

extension PlayerGeniusMix {
    /// The genre alone: the page is already called mixes.
    var genreName: String { name.hasSuffix(" Mix") ? String(name.dropLast(4)) : name }
}
