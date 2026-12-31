import NanoOnWatchCore
import SwiftUI

/// Home: the words radio, music, podcasts, videos, photos, memos, clock, fitness
/// and settings are the whole interface, in the listener's own order
/// (`ClioHomeOrder`). Each word has its own light; the word
/// crossing the reading line becomes white (500) while the others are glow (400).
struct ClioHomeView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.clioStackNamespace) private var stackNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif

    @State private var activeWord: ClioHomeWord = .music
    /// Global y of the dock's top (Quickplay and mini player) and of the word
    /// stack's bottom. On a short screen (iPhone Duo) the dock covers the
    /// lower words: they scroll clear of it and fade out above it.
    @State private var dockTop: CGFloat = .infinity
    @State private var stackBottom: CGFloat = 0

    private var dockCover: CGFloat { max(0, stackBottom - dockTop) }

    #if SELF_EDITION && NANO_QEMU
    /// The reading line is on the emulator's word.
    @State private var readsEmulator = false
    #endif

    private var words: [ClioStackWord] {
        #if SELF_EDITION && NANO_QEMU
        var words = ClioHomeOrder.shared.words.map { ClioStackWord(id: $0.rawValue, title: $0.title) }
        let at = words.firstIndex { $0.id == ClioHomeWord.settings.rawValue } ?? words.endIndex
        words.insert(ClioStackWord(id: BodyFirmware.wordID, title: FirmwareText.emulator), at: at)
        return words
        #else
        ClioHomeOrder.shared.words.map { ClioStackWord(id: $0.rawValue, title: $0.title) }
        #endif
    }

    private var selectedID: String {
        #if SELF_EDITION && NANO_QEMU
        if readsEmulator { return BodyFirmware.wordID }
        #endif
        return activeWord.rawValue
    }

    /// An iPhone on its side shows Home alone only in the largest text sizes.
    /// The words then need all of its height; QuickPlay is back upright.
    private var low: Bool {
        #if os(iOS)
        verticalSizeClass == .compact
        #else
        false
        #endif
    }

    /// The mini player under the stack (see `ClioRootView`); QuickPlay sits above it.
    @Environment(\.clioMiniPlayerHeight) private var miniPlayerHeight

    var body: some View {
        ZStack {
            ClioHomeLight(runtime: runtime, word: activeWord,
                          covered: runtime.showNowPlaying || !runtime.navigationPath.isEmpty)
            if ClioHomeOrder.shared.isArranging {
                ClioHomeArrange()
                    .padding(.bottom, miniPlayerHeight)
                    .transition(.opacity)
            } else {
                compactLayout
                    .transition(.opacity)
            }
        }
        // The word that was lit may have been put away.
        .onChange(of: ClioHomeOrder.shared.isArranging) { _, now in
            let words = ClioHomeOrder.shared.words
            if !now, !words.contains(activeWord) { activeWord = words[0] }
        }
        // A book removed puts the audiobooks word away while it is lit.
        .onChange(of: ClioHomeOrder.shared.words) { _, words in
            if !words.contains(activeWord) { activeWord = words[0] }
        }
        .onAppear {
            let words = ClioHomeOrder.shared.words
            if !words.contains(activeWord) { activeWord = words[0] }
        }
    }

    private var compactLayout: some View {
        ClioWordStack(words: words,
                      selectedID: selectedID,
                      topPadding: low ? ClioLayout.margin : ClioLayout.titleTop,
                      bottomPadding: max(ClioLayout.contentBottom, dockCover + 24),
                      matchedNamespace: stackNamespace,
                      matchedPrefix: "clio-word-",
                      away: ClioTurnstile.shared.wordsAway) { word in
            // Letting go of a held word would open it over the arranging.
            #if SELF_EDITION && NANO_QEMU
            if word.id == BodyFirmware.wordID {
                if !ClioHomeOrder.shared.isArranging { BodyFirmware.shared.open() }
                return
            }
            #endif
            guard let entry = ClioHomeWord(rawValue: word.id), !ClioHomeOrder.shared.isArranging else { return }
            open(entry)
        } onReadingChange: { id in
            #if SELF_EDITION && NANO_QEMU
            readsEmulator = id == BodyFirmware.wordID
            #endif
            if let id, let word = ClioHomeWord(rawValue: id) {
                activeWord = word
            }
        }
        .opacity(ClioZoom.shared.homeShown)
        .clioArrangesHome()
        .mask {
            VStack(spacing: 0) {
                Color.black
                if dockCover > 0 {
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: ClioLayout.bottomFade)
                    Color.clear.frame(height: dockCover)
                }
            }
        }
        #if os(iOS)
        // Swipe left goes one page on, as it does where pages stand side by
        // side: the lit word opens.
        .gesture(ClioHorizontalPan(accepts: { $0 < 0 }, onChanged: { _ in }, onEnded: { value in
            guard value.translation.width < -24,
                  ClioGesture.project(x: value.translation.width, v: value.velocity.width) < -96 else { return }
            #if SELF_EDITION && NANO_QEMU
            if readsEmulator { return BodyFirmware.shared.open() }
            #endif
            open(activeWord)
        }))
        #endif
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY } action: { stackBottom = $0 }
        .overlay(alignment: .bottom) {
            #if !PUBLIC_EDITION
            Group {
                if low { Color.clear.frame(height: 0) } else { ClioQuickplayRow(runtime: runtime) }
            }
            .padding(.bottom, miniPlayerHeight > 0 ? miniPlayerHeight + 8 : ClioLayout.cornerInsetY + 8)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { dockTop = $0 }
            #endif
        }
    }

    private func open(_ word: ClioHomeWord) {
        #if SELF_EDITION && NANO_QEMU
        readsEmulator = false
        #endif
        activeWord = word
        ClioTurnstile.shared.open(word.title) { runtime.route = word.route }
        switch word {
        case .podcasts: Task { await runtime.podcasts.refreshAll(manual: false) }
        default: break
        }
    }
}

/// Home's light: the playing cover's behind `music`, a word's own light
/// behind the others. Shared by the one-page Home and the row of pages.
struct ClioHomeLight: View {
    let runtime: ClioRuntime
    let word: ClioHomeWord
    let covered: Bool
    @State private var lightPalette = ClioLightName.dawn.palette
    @State private var lightSourceID = ClioLightName.dawn.rawValue

    private var lightKey: String {
        let np = runtime.playback.musicNowPlaying
        return [
            word.rawValue,
            np?.title ?? "",
            np?.artist ?? "",
            np?.album ?? "",
            np?.artworkURL?.absoluteString ?? "",
            runtime.playback.localArtwork != nil ? "art" : "noart",
        ].joined(separator: "|")
    }

    /// While a song plays and the word follows the cover, the Now Playing
    /// light, fainter and slower; a word with its own light keeps it. With
    /// nothing playing the light holds still.
    var body: some View {
        Group {
        if let info = runtime.playback.musicNowPlaying, presetLight(for: word) == nil {
            ClioNowPlayingBackdrop(info: info,
                                   localArtwork: debugArtwork ?? runtime.playback.localArtwork,
                                   artwork: runtime.systemArtwork,
                                   palette: lightPalette,
                                   sourceID: lightSourceID,
                                   paused: !info.isPlaying,
                                   home: true,
                                   covered: covered)
        } else {
            ClioLight(palette: lightPalette, sourceID: lightSourceID,
                      showsBokeh: runtime.playback.musicNowPlaying != nil)
        }
        }
        .task(id: lightKey) { await refreshLight() }
    }

    /// Debug builds only: `-clioDemoArt <file>`, as in Now Playing.
    private var debugArtwork: ClioImage? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "clioDemoArt").flatMap { ClioDebug.demoArt(at: $0) }
        #else
        nil
        #endif
    }

    private func refreshLight() async {
        if let preset = presetLight(for: word) {
            lightPalette = preset.palette
            lightSourceID = preset.rawValue
            return
        }
        // Music follows the playing cover when there is one.
        guard let info = runtime.playback.musicNowPlaying else {
            lightPalette = ClioLightName.dawn.palette
            lightSourceID = ClioLightName.dawn.rawValue
            return
        }
        let seed = ClioArtwork.seed(title: info.title, artist: info.artist, album: info.album)
        let trackID: String = {
            if let song = runtime.playback.currentSong, !song.id.isEmpty { return song.id }
            return "track:\(seed)"
        }()
        var palette: ClioLightPalette?
        if let local = runtime.playback.localArtwork {
            palette = ClioLightSampler.palette(from: local, cacheKey: trackID)
        }
        if palette == nil, let url = info.artworkURL, url.scheme?.hasPrefix("http") == true,
           let (data, _) = try? await URLSession.shared.data(from: url) {
            palette = ClioLightSampler.palette(from: data, cacheKey: trackID)
        }
        if palette == nil { palette = runtime.systemArtworkPalette(trackID: trackID) }
        guard !Task.isCancelled else { return }
        if let palette {
            lightPalette = palette
            lightSourceID = trackID
        } else {
            lightPalette = ClioLightSampler.palette(seed: seed, cacheKey: seed)
            lightSourceID = "track:\(seed)"
        }
    }

    /// The preset light for a home word, or nil for music (which follows the
    /// cover). Radio and clock follow the time of day.
    private func presetLight(for word: ClioHomeWord) -> ClioLightName? {
        switch word {
        case .radio: ClioClockLight.radioPreset(for: Date())
        case .music: nil
        case .podcasts: .dusk
        case .audiobooks: .dusk
        case .videos: .night
        case .photos: .dawn
        case .memos: .mist
        case .clock: ClioClockLight.clockPreset(for: Date())
        case .fitness: .dawn
        case .settings: .mist
        }
    }
}

/// Home as the first of several pages: its words fill the height. The
/// lit word's page stands beside it, so touching a word changes that page.
struct ClioSpreadHome: View {
    let runtime: ClioRuntime
    @Environment(\.clioSlot) private var slot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if ClioHomeOrder.shared.isArranging {
            ClioHomeArrange(rowHeight: slot?.rowHeight ?? 58).transition(.opacity)
        } else {
            words.transition(.opacity)
        }
    }

    private var words: some View {
        let spread = runtime.spread
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(ClioHomeOrder.shared.words) { word in
                    #if SELF_EDITION && NANO_QEMU
                    if word == .settings {
                        ClioSpreadWord(title: FirmwareText.emulator, lit: false, height: slot?.rowHeight ?? 58,
                                       focusID: "word:\(BodyFirmware.wordID)") {
                            guard !ClioHomeOrder.shared.isArranging else { return }
                            BodyFirmware.shared.open()
                        }
                    }
                    #endif
                    ClioSpreadWord(title: word.title, lit: spread.word == word,
                                   height: slot?.rowHeight ?? 58,
                                   focusID: "word:\(word.rawValue)") {
                        guard !ClioHomeOrder.shared.isArranging else { return }
                        let again = spread.word == word
                        withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.curve(0.30)) {
                            spread.word = word
                            runtime.route = word.route
                        }
                        // A second touch goes on, as swiping left does.
                        if again { spread.reveal(min(2, spread.total - 1), reduceMotion: reduceMotion) }
                    }
                }
            }
            .padding(.top, ClioLayout.spreadContentTop)
            // On its side an iPhone has no room for a bar over the words: they
            // start two rows higher, still on the lines of the next page.
            .padding(.top, slot.map { $0.short ? max(0, $0.barBottom - 2 * $0.rowHeight) : ClioLayout.titleBelowBar } ?? 0)
            .padding(.horizontal, ClioLayout.leading)
            .clioArrangesHome()
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .clioPageBar(title: "")
        #if os(iOS)
        .toolbar(slot?.short == true ? .hidden : .automatic, for: .navigationBar)
        #endif
        #if !os(tvOS)
        .sensoryFeedback(.selection, trigger: spread.word)
        #endif
    }
}
