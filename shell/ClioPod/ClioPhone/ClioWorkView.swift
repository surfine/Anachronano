import NanoOnWatchCore
import SwiftUI

/// A classical work's page: the same work in other recordings, found in the
/// Apple Music catalog by the work's name and composer. Only recordings whose
/// songs name the same work and composer are listed; a search that finds
/// nothing certain says so instead of guessing.
struct ClioWorkView: View {
    let work: ClassicalInfo
    /// The album playing or open now, left out of the list.
    var excludingAlbum: String?
    @Bindable var runtime: ClioRuntime
    var palette: ClioLightPalette = ClioLightName.night.palette
    @Environment(\.dismiss) private var dismiss

    @State private var recordings: [ClioWorkRecording] = []
    @State private var loading = true

    var body: some View {
        NavigationStack {
            ZStack {
                ClioLight(palette: palette, sourceID: "work|" + work.work, showsBokeh: false)
                    .ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(work.work)
                            .font(ClioType.largeRow30(work.work, classical: true))
                            .clioOnLight(.focus)
                            .padding(.top, ClioLayout.titleGap)
                        if let composer = work.composer {
                            Text(composer)
                                .font(ClioType.row22(composer, classical: true))
                                .clioOnLight(.secondary)
                                .padding(.top, 4)
                        }
                        Text(String(localized: "Other recordings"))
                            .font(ClioType.secondary15())
                            .clioOnLight(.glow)
                            .padding(.top, 28)
                        content
                    }
                    .padding(.horizontal, ClioLayout.margin)
                    .padding(.bottom, ClioLayout.contentBottom)
                    .clioReadableMeasure()
                }
            }
            // No close button: the sheet is pulled down to close (F8).
            .clioGrabber(top: 10) { dismiss() }
        }
        .task { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            Text(String(localized: "Loading…"))
                .font(ClioType.body17())
                .clioOnLight(.glow)
                .padding(.top, 12)
        } else if recordings.isEmpty {
            Text(String(localized: "No other recordings of this work were found in Apple Music."))
                .font(ClioType.body17())
                .clioOnLight(.glow)
                .padding(.top, 12)
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(recordings) { recording in
                    ClioListRow(title: recording.performers,
                                subtitle: recording.subtitle, classical: true) {
                        runtime.playWork(recording.movements)
                        dismiss()
                    }
                }
            }
        }
    }

    private func load() async {
        defer { loading = false }
        let term = [work.work, work.composer].compactMap { $0 }.joined(separator: " ")
        guard let found = try? await runtime.accounts.current.search(term) else { return }
        recordings = ClioWorkRecording.recordings(of: work, in: found.songs, excludingAlbum: excludingAlbum)
    }
}

/// One recording of a work: the movements found for one album and performer.
struct ClioWorkRecording: Identifiable {
    var id: String { album + "|" + performers }
    var album: String
    var performers: String
    var year: Int?
    var movements: [MusicEntry]

    var subtitle: String {
        [album, year.map(String.init)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ")
    }

    /// Songs that are movements of the same work by the same composer, grouped
    /// by album and performer, movements in order. A song whose work or
    /// composer differs is never counted, so a loose search adds nothing.
    static func recordings(of work: ClassicalInfo, in songs: [MusicEntry],
                           excludingAlbum: String?) -> [ClioWorkRecording] {
        func key(_ s: String) -> String {
            ClassicalCatalogNumber.normalize(s).lowercased()
        }
        let wanted = key(work.work)
        var byRecording: [String: ClioWorkRecording] = [:]
        var order: [String] = []
        for song in songs {
            guard let c = song.classicalInfo, key(c.work) == wanted else { continue }
            if let a = work.composer, let b = c.composer, a.lowercased() != b.lowercased() { continue }
            if let excludingAlbum, song.album == excludingAlbum { continue }
            let id = song.album + "|" + song.artist
            if byRecording[id] == nil {
                byRecording[id] = ClioWorkRecording(album: song.album, performers: song.artist,
                                                    year: song.year, movements: [])
                order.append(id)
            }
            byRecording[id]?.movements.append(song)
        }
        return order.compactMap { byRecording[$0] }.map { r in
            var r = r
            r.movements.sort { ($0.classicalInfo?.movementNumber ?? .max) < ($1.classicalInfo?.movementNumber ?? .max) }
            return r
        }
    }
}
