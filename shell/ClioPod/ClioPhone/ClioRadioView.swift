import NanoOnWatchCore
import SwiftUI

/// Radio: the stations the listener added, "add station" in the top-right glass
/// capsule, play/pause bottom-right and tag bottom-left. The light is dusk in the
/// daytime and night from 18:00 to 05:59. Ice blue is used only for the live dot.
///
/// ClioPod brings no stations and names no place to find them: App Review
/// rejects station directories under Guideline 5.2.3 (docs/cliopod/review-rules.md).
struct ClioRadioView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.clioStackNamespace) private var stackNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @Environment(\.openURL) private var openURL
    /// Apple TV: the remote's focus among the shared rows.
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    private var radio: PlayerRadio { runtime.radio }

    private var stations: [RadioStation] {
        var seen = Set<String>()
        var out: [RadioStation] = []
        for s in radio.state.localStations + radio.state.presets where seen.insert(s.id).inserted {
            out.append(s)
        }
        return out
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let preset = ClioClockLight.radioPreset(for: context.date)
            ZStack {
                ClioLight(palette: preset.palette,
                          sourceID: preset.rawValue,
                          paused: radio.isOn && radio.isPaused,
                          wash: radio.isTagging ? .listening : nil)
                content
            }
        }
        #if !os(iOS)
        // The phone presents the form from ClioFrontHost; the Mac and TV
        // sheets it from Radio itself.
        .sheet(isPresented: Binding(get: { runtime.drafts.addsStation },
                                    set: { runtime.drafts.addsStation = $0 })) {
            ClioAddStationView(runtime: runtime)
        }
        #endif
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ClioScreenTitle(title: String(localized: "radio"))
                    .clioMatched(id: "clio-word-radio",
                                 namespace: stackNamespace, reduceMotion: reduceMotion)
                    .padding(.top, ClioLayout.titleBelowBar)
                if radio.isOn || (radio.currentStation != nil && radio.state.isPlaying) {
                    activeBlock
                        .padding(.top, ClioLayout.sectionGap)
                }
                // iPad: stations on the left, tagged songs beside them;
                // iPhone keeps tagged songs above the stations.
                ClioPageColumns(secondaryFirstWhenStacked: true) {
                    stationList
                        .padding(.top, ClioLayout.sectionGap)
                } secondary: {
                    if !radio.state.taggedSongs.isEmpty {
                        taggedList
                            .padding(.top, ClioLayout.sectionGap)
                    }
                }
            }
            .padding(.leading, ClioLayout.leading)
            .padding(.trailing, ClioLayout.leading)
            .padding(.bottom, ClioLayout.sectionGap)
            .clioReadableMeasure(maxWidth: clioWideMeasure)
        }
        .modifier(ClioKeepsRow(list: "radio", places: runtime.places))
        .scrollIndicators(.hidden)
        #if os(iOS)
        .clioPageBar(title: String(localized: "radio")) {
            // Opens from the button itself (F7, 2026-12-21). A popover, not a
            // Menu: a Menu cannot hold a text field.
            Button {
                runtime.drafts.addsStation = true
            } label: {
                Label(String(localized: "Add station"), systemImage: "plus")
            }
        }
        #else
        .clioPageBar(title: String(localized: "radio"))
        .overlay(alignment: .topTrailing) {
            ClioGlassCapsuleButton(systemName: "plus", title: String(localized: "Add station"), keepsTitle: true,
                                   focusID: "radio:add") {
                runtime.drafts.addsStation = true
            }
            .padding(.trailing, ClioLayout.leading)
            .padding(.top, ClioLayout.titleBelowBar)
        }
        #endif
        .clioBottomBar {
            VStack(alignment: .leading, spacing: 12) {
            if let line = runtime.drafts.radioLine {
                Text(line)
                    .font(ClioType.secondary15())
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.white.opacity(0.18), lineWidth: 0.75)
                    )
                    .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                    .transition(.opacity)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            // With no station there is nothing to play or tag.
            if !stations.isEmpty || radio.currentStation != nil {
            HStack {
                ClioGlassCapsuleButton(systemName: "waveform",
                                       title: radio.isTagging ? String(localized: "listening…") : String(localized: "tag"),
                                       focusID: "radio:tag") {
                    Task { await tag() }
                }
                .sensoryFeedback(.success, trigger: radio.state.taggedSongs.count,
                                 // Now Playing over this page answers for itself.
                                 condition: { $1 > $0 && !runtime.showNowPlaying })
                .disabled(!radio.isPlaying || radio.isTagging)
                .accessibilityHint(Text(String(localized: "Finds the song that is playing and keeps it in Tagged songs")))
                Spacer()
                ClioGlassIconButton(systemName: (radio.isOn && !radio.isPaused) ? "pause.fill" : "play.fill",
                                    label: (radio.isOn && !radio.isPaused) ? String(localized: "pause")
                                                                           : String(localized: "play"),
                                    focusID: "radio:play") {
                    if radio.currentStation == nil, let first = stations.first {
                        runtime.playRadio(first)
                    } else if radio.isOn { radio.togglePause() } else { radio.turnOn() }
                }
            }
            }
            }
            .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: runtime.drafts.radioLine)
        }
    }

    // MARK: Tagging

    private func tag() async {
        guard let outcome = await radio.tagCurrentSong() else { return }
        let message: String
        switch outcome {
        case .added(let song):
            message = String(format: String(localized: "Tagged “%@” by %@."), song.title, song.artist)
        case .alreadyTagged(let song):
            message = String(format: String(localized: "“%@” is already in Tagged songs."), song.title)
        case .notRecognised:
            message = String(localized: "Couldn't tell what's playing. Try again once the song has played a little longer.")
        }
        runtime.radioSays(message)
    }

    /// "20:51" today, "Yesterday", or the date.
    private func when(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return String(localized: "Yesterday") }
        return date.formatted(.dateTime.month().day())
    }

    private func openTagged(_ song: RadioSong) {
        if song.appleMusicID != nil {
            Task { await runtime.playback.playTaggedRadioSong(song) }
        } else {
            searchAppleMusic(song)
        }
    }

    /// A song known only from the station's own text: look it up in Apple Music.
    private func searchAppleMusic(_ song: RadioSong) {
        var parts = URLComponents(string: "https://music.apple.com/search")!
        parts.queryItems = [URLQueryItem(name: "term", value: "\(song.title) \(song.artist)")]
        if let url = parts.url { openURL(url) }
    }

    private func addToLibrary(_ song: RadioSong) {
        guard let id = song.appleMusicID else { return }
        Task {
            let backend = runtime.accounts.current
            if backend.access != .ready { await backend.authorize() }
            do {
                try await backend.addCatalogSongToLibrary(id)
                runtime.radioSays(String(format: String(localized: "Added “%@” to your library."), song.title))
            } catch {
                runtime.radioSays(String(localized: "Couldn't add it to your library. Try again in a moment."))
            }
        }
    }

    private var activeBlock: some View {
        let station = radio.currentStation
        let playing = radio.isOn && !radio.isPaused
        return VStack(alignment: .leading, spacing: 8) {
            if let station {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(station.name)
                        .font(ClioType.largeRow30(station.name))
                        .clioOnLight(.focus)
                        .lineLimit(1)
                    if radio.isOn {
                        if playing { ClioLiveDot() }
                        Text(playing ? "LIVE" : String(localized: "paused"))
                            .font(ClioType.note13())
                            .clioOnLight(playing ? .focus : .glow)
                    }
                }
            }
            if let song = radio.song {
                Text("\(song.title) — \(song.artist)")
                    .font(ClioType.secondary15())
                    .clioOnLight(.secondary)
                    .lineLimit(1)
            }
            if let frequency = station?.fmFrequency {
                Text(String(format: "FM %.1f MHz", frequency))
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
                    .monospacedDigit()
            }
        }
    }

    private var taggedList: some View {
        let songs = radio.state.taggedSongs
        let showAllTags = runtime.drafts.showsAllTags
        let shown = showAllTags ? songs : Array(songs.prefix(Self.tagsShown))
        return VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "tagged songs"))
                .font(ClioType.secondary15())
                .clioOnLight(.glow)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(shown.enumerated()), id: \.element.id) { index, song in
                ClioListRow(title: song.title,
                            subtitle: song.artist,
                            secondSubtitle: "\(song.station)  \(when(song.date))",
                            trailing: song.appleMusicID == nil ? String(localized: "search") : nil,
                            trailingIsAction: true,
                            focusID: "radio:tag:\(index)") {
                    openTagged(song)
                }
                .accessibilityHint(Text(song.appleMusicID == nil ? String(localized: "Searches Apple Music for this song")
                                                                 : String(localized: "Plays it from Apple Music")))
                #if os(iOS)
                .contextMenu {
                    if song.appleMusicID != nil {
                        Button(String(localized: "Play from Apple Music"), systemImage: "play") { openTagged(song) }
                        Button(String(localized: "Add to Library"), systemImage: "plus") { addToLibrary(song) }
                    } else {
                        Button(String(localized: "Search Apple Music"), systemImage: "magnifyingglass") { searchAppleMusic(song) }
                    }
                    Button(String(localized: "Remove from Tagged"), systemImage: "trash", role: .destructive) {
                        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { radio.untag(song) }
                    }
                }
                #endif
                .transition(.opacity)
                .clioRise(index: index)
            }
            if songs.count > Self.tagsShown {
                ClioTextToggle(title: showAllTags ? String(localized: "show fewer")
                                                  : String(format: String(localized: "show all %lld"), songs.count),
                               focusID: "radio:tags") {
                    withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { runtime.drafts.showsAllTags.toggle() }
                }
            }
        }
    }

    private static let tagsShown = 3

    private var stationList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if stations.isEmpty {
                VStack(alignment: .leading, spacing: 16) {
                    Text(String(localized: "No stations yet"))
                        .font(ClioType.row22())
                        .clioOnLight(.glow)
                    Text(String(localized: "Paste a station's stream link, or import a playlist file you have."))
                        .font(ClioType.secondary15())
                        .clioOnLight(.secondary)
                    ClioFilledButton(title: String(localized: "Add station"), systemName: "plus", focusID: "radio:add") {
                        runtime.drafts.addsStation = true
                    }
                }
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(stations.enumerated()), id: \.element.id) { index, station in
                        let playingThis = radio.currentStation?.id == station.id && radio.isOn && !radio.isPaused
                        HStack(alignment: .center, spacing: 8) {
                            if playingThis { ClioLiveDot() }
                            ClioListRow(title: station.name, subtitle: subtitle(for: station),
                                        coverSeed: station.id,
                                        coverURL: station.logoURL, coverIsLogo: true,
                                        focusID: "radio:station:\(index)") {
                                runtime.playRadio(station)
                            }
                            #if os(iOS)
                            .contextMenu {
                                #if !PUBLIC_EDITION
                                ClioPinMenuItem(content: .station(station))
                                ClioPassMenuItem(content: .station(station))
                                #endif
                                Button(String(localized: "Remove station"), systemImage: "trash", role: .destructive) {
                                    withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { runtime.removeStation(station) }
                                }
                            }
                            #endif
                        }
                        .clioPlaced(station.id)
                        .clioRise(index: index)
                    }
                }
            }
        }
    }

    private func subtitle(for station: RadioStation) -> String {
        if let demo = ClioRadioDemo.subtitle(stationName: station.name) { return demo }
        let freq = station.fmFrequency.map { String(format: "FM %.1f", $0) } ?? ""
        // Some HLS streams report their codec as "UNKNOWN": say nothing then.
        let codec = [station.codec.uppercased() == "UNKNOWN" ? "" : station.codec, station.bitrate > 0 ? "\(station.bitrate) kbps" : ""]
            .filter { !$0.isEmpty }.joined(separator: "  ")
        return [freq, codec].filter { !$0.isEmpty }.joined(separator: "  ")
    }
}

enum ClioRadioDemo {
    static func subtitle(stationName: String) -> String? {
        switch stationName {
        case "城南廣播", "Metro Talk": String(localized: "News & Talk")
        case "海線音樂台", "Night Owl Radio": String(localized: "Pop music")
        case "山城之音": String(localized: "Public radio")
        case "Coastline FM": String(localized: "National")
        default: nil
        }
    }
}
