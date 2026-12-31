import MusicKit
import NanoOnWatchCore
import SwiftUI

/// Mixview, after Zune: the artist in the middle, the artists Apple Music
/// calls similar around them. Tap one and it moves to the middle: that is one
/// level deeper, like opening an album. Swipe right (or the back button) goes
/// one level up, with the artist before drawn underneath as the page slides.
struct ClioMixview: View {
    @Bindable var runtime: ClioRuntime
    let artistName: String
    let palette: ClioLightPalette
    let sourceID: String
    @Binding var isPresented: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pages: [ClioMixPage] = []

    var body: some View {
        let root = pages.first ?? ClioMixPage(name: DeviceMusicBackend.primaryArtist(artistName))
        NavigationStack(path: Binding(
            get: { pages.dropFirst().map(\.key) },
            set: { path in pages = Array(pages.prefix(path.count + 1)) }
        )) {
            screen(root)
                #if os(iOS)
                .toolbar(.hidden, for: .navigationBar)
                #endif
                .clioGrabber { isPresented = false }
                .navigationDestination(for: UUID.self) { key in
                    if let page = pages.first(where: { $0.key == key }) {
                        screen(page)
                            #if os(iOS)
                            .toolbar(.visible, for: .navigationBar)
                            #endif
                    }
                }
        }
        .task {
            guard pages.isEmpty else { return }
            pages = [root]
            await load(root.key, artistID: nil)
        }
    }

    private func screen(_ page: ClioMixPage) -> some View {
        ClioMixPageView(page: page, palette: palette, sourceID: sourceID,
                        onRecenter: push, onPlay: play, onRetry: { retry(page) })
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            #endif
    }

    private var animation: Animation? { ClioMotion.animation(reduceMotion: reduceMotion) }

    private func push(_ artist: MusicMixArtist) {
        let page = ClioMixPage(name: artist.name, center: artist)
        withAnimation(animation) { pages.append(page) }
        Task { await load(page.key, artistID: artist.id) }
    }

    private func retry(_ page: ClioMixPage) {
        guard let index = pages.firstIndex(where: { $0.key == page.key }) else { return }
        pages[index].state = .loading
        Task { await load(page.key, artistID: page.center?.id) }
    }

    private func play(_ songs: [MusicEntry], _ index: Int) {
        guard songs.indices.contains(index) else { return }
        runtime.play(songs, startAt: index)
        isPresented = false
    }

    private func load(_ key: UUID, artistID: String?) async {
        let result = await ClioMixSource.mix(runtime: runtime, artistID: artistID, name: artistName)
        guard let index = pages.firstIndex(where: { $0.key == key }) else { return }
        withAnimation(animation) {
            switch result {
            case .success(let mix):
                pages[index].center = mix.center
                pages[index].name = mix.center.name
                pages[index].similar = mix.similar
                pages[index].topSongs = mix.topSongs
                pages[index].state = .ready
            case .failure(let failure):
                pages[index].state = .failed(failure)
            }
        }
    }
}

/// One level of a Mixview.
struct ClioMixPage {
    enum State: Equatable {
        case loading
        case ready
        case failed(MusicMixFailure)
    }

    let key = UUID()
    var name: String
    var center: MusicMixArtist? = nil
    var similar: [MusicMixArtist] = []
    var topSongs: [MusicEntry] = []
    var state: State = .loading
}

/// Draws one level: the name as the page title, the circle, the top songs.
struct ClioMixPageView: View {
    let page: ClioMixPage
    let palette: ClioLightPalette
    let sourceID: String
    let onRecenter: (MusicMixArtist) -> Void
    let onPlay: ([MusicEntry], Int) -> Void
    let onRetry: () -> Void

    @State private var width: CGFloat = 402

    var body: some View {
        ZStack {
            ClioLight(palette: palette, sourceID: sourceID)
            GeometryReader { geo in
                let isWide = geo.size.width > geo.size.height && geo.size.width >= 600
                if isWide {
                    let leftWidth = min(440, max(280, geo.size.width * 0.44))
                    let rightWidth = max(240, geo.size.width - leftWidth - ClioLayout.leading - ClioLayout.margin)
                    let fit = min(rightWidth, geo.size.height - 40)
                    let r = min(fit * 0.33, 148)
                    let centerSide = min(124, max(82, fit * 0.30))
                    let satScale = min(1.0, max(0.68, fit / 370))

                    HStack(alignment: .center, spacing: 16) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                ClioScreenTitle(title: page.name)
                                    .padding(.top, 28)
                                Text(String(localized: "Similar artists"))
                                    .font(ClioType.secondary15())
                                    .clioOnLight(.secondary)
                                    .padding(.top, 4)
                                ClioEditorialNotesSection(
                                    kind: .artist(id: page.center?.id, name: page.name),
                                    inkColor: .white
                                )
                                .padding(.top, 10)
                                status
                                    .padding(.top, 10)
                                songs
                                    .padding(.top, 14)
                            }
                            .padding(.leading, ClioLayout.leading)
                            .padding(.bottom, 28)
                        }
                        .scrollIndicators(.hidden)
                        .frame(width: leftWidth)

                        stageView(ringRadius: r, centerSide: centerSide, satelliteScale: satScale,
                                  boxWidth: rightWidth, boxHeight: geo.size.height - 32)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                            .padding(.trailing, ClioLayout.margin)
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ClioScreenTitle(title: page.name)
                                .padding(.top, ClioLayout.titleTop)
                                .padding(.trailing, ClioLayout.margin)
                            ClioEditorialNotesSection(
                                kind: .artist(id: page.center?.id, name: page.name),
                                inkColor: .white
                            )
                            .padding(.top, 8)
                            .padding(.trailing, ClioLayout.margin)
                            Text(String(localized: "Similar artists"))
                                .font(ClioType.secondary15())
                                .clioOnLight(.secondary)
                                .padding(.top, 4)
                            stageView(ringRadius: ringRadius, centerSide: 132, satelliteScale: 1.0,
                                      boxWidth: stageWidth, boxHeight: page.similar.isEmpty ? 172 : ringRadius * 2 + 120)
                                .padding(.top, 16)
                            status
                            songs
                        }
                        .padding(.leading, ClioLayout.leading)
                        .padding(.bottom, ClioLayout.contentBottom)
                    }
                    .scrollIndicators(.hidden)
                    .scrollEdgeEffectStyle(.soft, for: .top)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    // MARK: The circle

    private var ringRadius: CGFloat { min(width * 0.34, 150) }
    private var stageWidth: CGFloat { width - ClioLayout.leading - ClioLayout.margin }
    private static let satelliteSides: [CGFloat] = [84, 68, 76, 68, 84, 72]

    private func stageView(ringRadius: CGFloat, centerSide: CGFloat, satelliteScale: CGFloat,
                           boxWidth: CGFloat, boxHeight: CGFloat) -> some View {
        ZStack {
            Button { onPlay(page.topSongs, 0) } label: {
                circle(name: page.name, artwork: page.center?.artwork, side: centerSide)
            }
            .buttonStyle(ClioPressFade())
            .disabled(page.topSongs.isEmpty)
            .accessibilityLabel(Text(page.name))
            .accessibilityHint(page.topSongs.isEmpty ? Text("") : Text(String(localized: "Plays this artist's top songs")))
            ForEach(Array(page.similar.enumerated()), id: \.element.id) { index, artist in
                let side = Self.satelliteSides[index % Self.satelliteSides.count] * satelliteScale
                let angle = Angle.degrees(Double(index) * 360 / Double(max(page.similar.count, 1)) - 90)
                Button { onRecenter(artist) } label: {
                    VStack(spacing: 4) {
                        circle(name: artist.name, artwork: artist.artwork, side: side)
                        Text(artist.name)
                            .font(ClioType.note13(artist.name))
                            .clioOnLight(.secondary)
                            .lineLimit(1)
                            .frame(width: 96 * satelliteScale)
                    }
                }
                .buttonStyle(ClioPressFade())
                .offset(x: ringRadius * cos(angle.radians), y: ringRadius * sin(angle.radians) + 8)
                .clioTransition(.opacity.combined(with: .scale(scale: 0.6)))
                .accessibilityLabel(Text(artist.name))
                .accessibilityHint(Text(String(localized: "Puts this artist in the middle")))
            }
        }
        .frame(width: boxWidth, height: boxHeight)
    }

    private func circle(name: String, artwork: Artwork?, side: CGFloat) -> some View {
        ClioArtworkCover(artwork: artwork,
                         seed: ClioArtwork.seed(title: name, artist: name),
                         cornerRadius: side / 2)
            .frame(width: side, height: side)
    }

    // MARK: Status and top songs

    @ViewBuilder
    private var status: some View {
        let message: String? = switch page.state {
        case .loading: String(localized: "Loading…")
        case .ready: page.similar.isEmpty ? String(localized: "Apple Music lists no similar artists for this artist.") : nil
        case .failed(.noAccess):
            String(localized: "ClioPod can't use Apple Music. Turn it on in Settings > Privacy & Security > Media & Apple Music.")
        case .failed(.notFound): String(localized: "Apple Music doesn't have this artist.")
        case .failed(.failed): String(localized: "Couldn't reach Apple Music. Try again in a moment.")
        }
        if let message {
            VStack(alignment: .leading, spacing: 12) {
                Text(message)
                    .font(ClioType.body17())
                    .clioOnLight(.glow)
                    .fixedSize(horizontal: false, vertical: true)
                if case .failed(.failed) = page.state {
                    ClioFilledButton(title: String(localized: "Retry"), systemName: "arrow.clockwise", action: onRetry)
                }
            }
            .padding(.trailing, ClioLayout.margin)
            .padding(.bottom, 24)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private var songs: some View {
        if !page.topSongs.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Text(String(localized: "Top songs"))
                    .font(ClioType.secondary15())
                    .clioOnLight(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 4)
                ForEach(Array(page.topSongs.enumerated()), id: \.element.id) { index, song in
                    ClioListRow(title: song.title, subtitle: song.album, classical: song.isClassical) {
                        onPlay(page.topSongs, index)
                    }
                }
            }
            .padding(.trailing, ClioLayout.margin)
            .transition(.opacity)
        }
    }
}

/// Where a Mixview comes from: the Apple Music catalog, or in demo runs the
/// demo library (no catalog in the simulator).
@MainActor
enum ClioMixSource {
    static func isAvailable(_ runtime: ClioRuntime) -> Bool {
        if ClioDebug.isDemo { return true }
        return runtime.accounts.current is DeviceMusicBackend
    }

    static func mix(runtime: ClioRuntime, artistID: String?, name: String) async -> Result<MusicMix, MusicMixFailure> {
        #if DEBUG
        if ClioDebug.isDemo { return .success(await demoMix(runtime: runtime, artistID: artistID, name: name)) }
        #endif
        guard let backend = runtime.accounts.current as? DeviceMusicBackend else { return .failure(.noAccess) }
        return await backend.mix(artistID: artistID, name: name)
    }

    #if DEBUG
    private static func demoMix(runtime: ClioRuntime, artistID: String?, name: String) async -> MusicMix {
        let songs = await runtime.allSongs()
        var names: [String] = []
        for song in songs where !song.artist.isEmpty && !names.contains(song.artist) { names.append(song.artist) }
        let centerName = artistID ?? DeviceMusicBackend.primaryArtist(name)
        let others = names.filter { $0 != centerName }
        let fill = ["Harbor Lights", "Paper Kites", "North Window", "Glass Orchard", "Low Tide", "Quiet Engines"]
        let similar = (others + fill.filter { !others.contains($0) }).prefix(6)
            .map { MusicMixArtist(id: $0, name: $0, artwork: nil) }
        let top = songs.filter { $0.artist == centerName }.prefix(5)
        return MusicMix(center: MusicMixArtist(id: centerName, name: centerName, artwork: nil),
                        similar: Array(similar), topSongs: Array(top.isEmpty ? songs.prefix(5) : top))
    }
    #endif
}
