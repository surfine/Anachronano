#if NANO_QEMU
import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

private func count(_ n: Int) -> String { n.formatted() }

/// Syncs music from the iPhone to the emulated iPod.
struct NanoLibraryView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var sync = NanoMusicSync.shared
    @State private var importing = false
    @State private var confirmsRemoval = false
    private var six: Bool { NanoQEMUEngine.shared.isSix }

    var body: some View {
            Form {
                status
                if sync.phase == .idle {
                    if !sync.allowed { accessSection }
                    options
                    Section {
                        Button { importing = true } label: {
                            Label(ft("Add Music from Files"), systemImage: "folder.badge.plus")
                        }
                    } footer: {
                        let n = ImportedSongStore.shared.library.songs.count
                        if n > 0 { Text(String(format: ft("Added from Files: %lld. They sync with the rest."), n)) }
                    }
                    if sync.tracks > 0 {
                        Section {
                            Button(ft("Remove Music from iPod"), role: .destructive) {
                                confirmsRemoval = true
                            }
                            .confirmationDialog(ft("Remove music from iPod?"),
                                                isPresented: $confirmsRemoval, titleVisibility: .visible) {
                                Button(ft("Remove"), role: .destructive) { sync.remove() }
                            } message: {
                                Text(ft("Music on iPhone stays where it is."))
                            }
                        }
                    }
                }
            }
            .navigationTitle(ft("Music"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if sync.phase == .idle {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(ft("Sync")) { sync.sync() }
                            .disabled(!sync.canSync)
                            .accessibilityIdentifier("nanoMusicSync")
                    }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], allowsMultipleSelection: true) {
                if case let .success(urls) = $0 { Task { await sync.importFiles(urls) } }
            }
            .onAppear { sync.open() }
            .onChange(of: scenePhase) { _, p in if p == .active { sync.open() } }
    }

    @ViewBuilder private var status: some View {
        Section {
            switch sync.phase {
            case .working:
                VStack(alignment: .leading, spacing: 8) {
                    if sync.total > 0 {
                        ProgressView(value: Double(min(sync.done, sync.total)), total: Double(sync.total)) {
                            Text(sync.stage)
                        } currentValueLabel: {
                            Text(verbatim: "\(sync.done)/\(sync.total)").monospacedDigit()
                        }
                    } else {
                        busy(sync.stage)
                    }
                }
                Button(ft("Stop Syncing"), role: .destructive) { sync.cancel() }
            case .mounting:
                busy(sync.tracks > 0 ? ft("Adding music to iPod") : ft("Removing music from iPod"))
            case .idle:
                LabeledContent(ft("Songs on iPod")) {
                    Text(sync.tracks > 0 ? count(sync.tracks) : ft("Not Synced")).monospacedDigit()
                }
                if sync.proxyTracks > 0 && sync.proxyTracks < sync.tracks {
                    LabeledContent(ft("Played by Music")) { Text(count(sync.proxyTracks)).monospacedDigit() }
                }
            }
        } footer: {
            if sync.phase == .mounting {
                Text(ft("This can take up to a minute. You can close this, but don't touch the iPod screen yet."))
            } else if let m = sync.message {
                Label {
                    Text(m)
                } icon: {
                    Image(systemName: sync.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(sync.failed ? .orange : .green)
                }
            }
        }
    }

    private func busy(_ text: String) -> some View {
        HStack(spacing: 12) {
            ProgressView()
            Text(text)
        }
    }

    private var accessSection: some View {
        Section {
            if sync.access == .notDetermined {
                Button(ft("Allow Access to Music Library")) { Task { await sync.requestAccess() } }
            } else {
                Button(ft("Allow Music Access in Settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            }
        } footer: {
            Text(ft("Access is needed to sync songs from the Music app."))
        }
    }

    @ViewBuilder private var options: some View {
        Section {
            if !six {
                Picker(ft("Playback"), selection: $sync.mode) {
                    ForEach(NanoMusicSync.Mode.allCases) { Text($0.title).tag($0) }
                }
            }
            Picker(ft("Include"), selection: $sync.chooses) {
                Text(ft("All Songs")).tag(false)
                Text(ft("Selected Songs")).tag(true)
            }
            if sync.loading {
                busy(ft("Reading music"))
            } else if sync.chooses {
                if !sync.playlists.isEmpty {
                    NavigationLink(ft("Playlists")) { NanoSyncGroups(title: ft("Playlists"), groups: sync.playlists) }
                }
                NavigationLink(ft("Albums")) { NanoSyncGroups(title: ft("Albums"), groups: sync.albums) }
                NavigationLink {
                    NanoSyncSongs(songs: sync.songs)
                } label: {
                    LabeledContent(ft("Songs"), value: String(format: ft("%lld selected"), sync.chosenCount))
                }
            } else {
                LabeledContent(ft("Songs to Sync"), value: count(sync.songs.count))
            }
        } footer: {
            Text(footer)
        }
    }

    private var footer: String {
        var t: String
        if six {
            t = ft("iPod nano 6 plays purchased songs and music from Files. For Apple Music, use iPod nano 7. iPod restarts after syncing.")
        } else {
            switch sync.mode {
            case .automatic: t = ft("Music files are copied to iPod. The Music app on iPhone plays Apple Music songs.")
            case .music: t = ft("Fastest to sync. The Music app on iPhone plays every song.")
            case .files: t = ft("Only music files are copied. Apple Music songs are left out.")
            }
        }
        if !sync.loading && sync.estimate > 1 << 20 {
            t += "\n" + String(format: ft("About %@ needed."), ByteCountFormatter.string(fromByteCount: sync.estimate, countStyle: .file))
        }
        return t
    }
}

private struct NanoSyncCheck: View {
    let title: String
    let detail: String
    let state: Int // 0 none, 1 some, 2 all
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary).lineLimit(1)
                    if !detail.isEmpty {
                        Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: state == 2 ? "checkmark.circle.fill" : state == 1 ? "minus.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(state > 0 ? Color.accentColor : Color.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(state == 2 ? .isSelected : [])
    }
}

private struct NanoSyncGroups: View {
    let title: String
    let groups: [NanoMusicSync.SongSet]
    @State private var sync = NanoMusicSync.shared
    @State private var query = ""

    var body: some View {
        let shown = query.isEmpty ? groups : groups.filter {
            $0.name.localizedStandardContains(query) || $0.detail.localizedStandardContains(query)
        }
        List(shown) { g in
            let n = g.songs.reduce(0) { $0 + (sync.chosen.contains($1) ? 1 : 0) }
            let all = n == g.songs.count
            NanoSyncCheck(title: g.name,
                          detail: [g.detail, String(format: ft("Songs: %lld"), g.songs.count)].filter { !$0.isEmpty }.joined(separator: ", "),
                          state: all ? 2 : n > 0 ? 1 : 0) {
                if all { sync.chosen.subtract(g.songs) } else { sync.chosen.formUnion(g.songs) }
            }
        }
        .overlay { if shown.isEmpty { ContentUnavailableView.search(text: query) } }
        .searchable(text: $query, prompt: ft("Search"))
        .navigationTitle(title)
    }
}

private struct NanoSyncSongs: View {
    let songs: [NanoMusicSync.Song]
    @State private var sync = NanoMusicSync.shared
    @State private var query = ""

    var body: some View {
        let shown = query.isEmpty ? songs : songs.filter {
            $0.title.localizedStandardContains(query) || $0.artist.localizedStandardContains(query)
                || $0.album.localizedStandardContains(query)
        }
        let all = !shown.isEmpty && shown.allSatisfy { sync.chosen.contains($0.id) }
        List(shown) { s in
            let on = sync.chosen.contains(s.id)
            NanoSyncCheck(title: s.title, detail: s.artist, state: on ? 2 : 0) {
                if on { sync.chosen.remove(s.id) } else { sync.chosen.insert(s.id) }
            }
        }
        .overlay { if shown.isEmpty { ContentUnavailableView.search(text: query) } }
        .searchable(text: $query, prompt: ft("Title, artist, or album"))
        .navigationTitle(ft("Songs"))
        .toolbar {
            Button(all ? ft("Deselect All") : ft("Select All")) {
                let ids = shown.map(\.id)
                if all { sync.chosen.subtract(ids) } else { sync.chosen.formUnion(ids) }
            }
        }
    }
}
#endif
