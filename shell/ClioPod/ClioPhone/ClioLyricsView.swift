import NanoOnWatchCore
import NaturalLanguage
import SwiftUI
import Translation

/// Lyrics, behaving like the Music app's lyrics (layout from HomePlay 2.0's
/// `LyricsView.swift`), in ClioPod's light and type:
/// - the line being sung is sharp and white; the others let the light through
///   and blur more the farther they are, and move up one after another;
/// - a long instrumental break shows three dots that fill as it passes;
/// - tap a timed line to play from it;
/// - scrolling by hand clears the blur, and 3 seconds after the finger leaves
///   the view returns to the line being sung;
/// - lyrics without times are plain text that does not move.
/// Translation sits one size smaller under each original line.
///
/// Since 12-20 the lyrics are one of Now Playing's pages (`embedded`): no
/// light or back button of their own, laid out inside Now Playing's margins.
struct ClioLyricsView: View {
    /// Apple TV: the remote's focus among the shared rows.
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID
    let runtime: ClioRuntime
    let lyrics: TimedLyrics
    let source: ClioLyricsSource
    let palette: ClioLightPalette
    let sourceID: String
    let paused: Bool
    @Binding var isPresented: Bool
    var embedded = false
    /// On a table, read from a chair: the line being sung is large and at the
    /// top, the next ones follow it, and what was sung is gone.
    var stage = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var translations: [Int: String] = [:]
    /// Lyrics of classical music (an aria, a song cycle) are set in the serif face.
    private var classical: Bool { runtime.playback.nowPlaying?.isClassical ?? false }
    @AppStorage("clioTranslateLyrics") private var prefersTranslation = false
    @AppStorage("clioTranslateTarget") private var preferredTargetID = ""
    @State private var showingTranslation = false
    @State private var languages: ClioTranslationLanguages?
    @State private var targetLanguage: Locale.Language?
    /// The translation under way follows a tap, so a failure is worth a word.
    @State private var asked = false
    @State private var requestID = UUID()
    // Keep the exact line boundaries in the key so revised lyrics never reuse old line numbers.
    private struct TranslationKey: Hashable {
        let song: String
        let target: String
        let lines: [String]
    }
    private static var cache: [TranslationKey: [Int: String]] = [:]

    private static func saved(_ key: TranslationKey) -> [Int: String]? {
        if let known = cache[key] { return known }
        guard let words = ClioLyricsTranslationFiles.read([key.song, key.target] + key.lines) else { return nil }
        remember(words, key)
        return words
    }

    private static func remember(_ words: [Int: String], _ key: TranslationKey) {
        if cache.count >= 12, let first = cache.keys.first { cache[first] = nil }
        cache[key] = words
    }

    /// Returns cached on-device translations for the track when bilingual lyrics are enabled,
    /// so the watch can mirror them while controlling the iPhone.
    static func cachedTranslations(title: String, artist: String, album: String) -> [Int: String]? {
        guard UserDefaults.standard.bool(forKey: "clioTranslateLyrics") else { return nil }
        let song = [title, artist, album].joined(separator: "\u{1f}")
        return cache.first(where: { $0.key.song == song })?.value
    }
    private var translationKey: TranslationKey {
        let info = runtime.playback.nowPlaying
        let targetID = targetLanguage?.minimalIdentifier ?? (Locale.preferredLanguages.first ?? Locale.current.identifier)
        return TranslationKey(song: [info?.title, info?.artist, info?.album].compactMap { $0 }.joined(separator: "\u{1f}"),
                              target: targetID,
                              lines: lyrics.lines.map(\.text))
    }
    @State private var translating = false
    #if os(tvOS)
    @State private var configuration: Bool?
    #else
    @State private var configuration: TranslationSession.Configuration?
    #endif
    /// The language model at work on this song.
    @State private var modelTask: Task<Void, Never>?
    @State private var following = true
    @State private var lineY: CGFloat?
    @State private var scrollPhase = ScrollPhase.idle
    @State private var current = -1
    @State private var interludeLine: Int?
    @State private var seekTick = 0
    @State private var showSearch = false
    @State private var query = ""
    @FocusState private var searching: Bool

    /// Lines light up this much before their time: LRC times mark where the
    /// voice starts, and the eye needs a moment to reach the line.
    private static let lead: TimeInterval = 0.15
    /// Extra delay per line below the current one, so they move up in turn.
    private static let cascade: TimeInterval = 0.035

    var body: some View {
        ZStack {
            if !embedded {
                ClioLight(palette: palette, sourceID: sourceID, paused: paused)
            }
            VStack(alignment: .leading, spacing: 6) {
                if lyrics.instrumental {
                    instrumentalNote
                } else {
                    if embedded {
                        if showSearch {
                            ClioReadingSearch(placeholder: String(localized: "Search lyrics"), query: $query, focus: $searching) {
                                query = ""
                                searching = false
                                withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) {
                                    showSearch = false
                                }
                            }
                        } else {
                            ClioReadingTools(languages: languages, target: targetLanguage, translating: translating,
                                             showing: showingTranslation, onSearch: {
                                withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) {
                                    showSearch = true
                                }
                                searching = true
                            }, onToggle: toggleTranslation, onChoose: chooseTarget)
                        }
                    }
                    lineList
                }
            }
        }
        .toolbar {
            if !embedded {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    translateButton
                }
                #else
                ToolbarItem(placement: .primaryAction) {
                    translateButton
                }
                #endif
            }
        }
        .foregroundStyle(.white)
        .sensoryFeedback(.impact(weight: .light), trigger: seekTick)
        .task(id: lyrics) { await checkTranslation() }
        .task(id: lyrics) { await trackLines() }
        #if !os(tvOS)
        .translationTask(configuration) { @Sendable [key = translationKey, id = requestID, source = languages?.source] session in
            do {
                let out = try await ClioLineTranslator.translate(key.lines, from: source, with: session)
                await MainActor.run {
                    guard requestID == id, key == translationKey else { return }
                    finish(out, for: key)
                    configuration = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                let declined = ClioLineTranslator.wasDeclined(error)
                await MainActor.run {
                    guard requestID == id, key == translationKey else { return }
                    translationFailed(quietly: declined)
                }
            }
        }
        #endif
    }

    /// The page of its own (not embedded): the same control on corner glass.
    @ViewBuilder
    private var translateButton: some View {
        if let languages, let targetLanguage {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                ClioGlassCapsuleButton(systemName: "translate",
                                       title: translating ? String(localized: "Translating…")
                                        : (showingTranslation ? String(localized: "original")
                                           : String(localized: "translation"))) {
                    toggleTranslation()
                }
                if languages.targets.count > 1 {
                    ClioTranslationTargetMenu(languages: languages, target: targetLanguage,
                                              active: showingTranslation, onChoose: chooseTarget)
                }
            }
            .disabled(translating)
        }
    }

    // MARK: Lines

    private var lineList: some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visibleIndices: [Int] = {
            guard !q.isEmpty else { return Array(lyrics.lines.indices) }
            return lyrics.lines.indices.filter { i in
                lyrics.lines[i].text.localizedStandardContains(q)
                    || (translations[i]?.localizedStandardContains(q) == true)
            }
        }()
        return GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    // Not lazy: a song has tens of lines, and a lazy stack guesses
                    // the heights of the ones not drawn, so opening on a late line
                    // landed in the wrong place.
                    VStack(alignment: .leading, spacing: ClioReadingLayout.spacing) {
                        ForEach(visibleIndices, id: \.self) { index in
                            let line = lyrics.lines[index]
                            if q.isEmpty, interludeLine == index {
                                ClioLyricsInterlude(lyrics: lyrics, playback: runtime.playback, lead: Self.lead)
                                    .id("interlude")
                                    .clioTransition(.opacity.combined(with: .scale(scale: 0.6, anchor: .leading)))
                            }
                            row(index, line)
                                .clioReportsLine(index == current, to: $lineY)
                                .id(index)
                        }
                        if q.isEmpty { ownTimingNote }
                        if q.isEmpty, source == .lrclib {
                            Text(String(localized: "Lyrics from LRCLIB"))
                                .font(ClioType.note13())
                                .clioOnLight(.glow)
                                .padding(.top, 28)
                        }
                    }
                    .padding(.leading, embedded ? 0 : ClioLayout.leading)
                    .padding(.trailing, embedded ? 8 : 28)
                    .padding(.top, q.isEmpty ? (lyrics.isSynced ? geo.size.height * (embedded ? ClioReadingLayout.topRoom : 0.28) : (embedded ? 12 : 32)) : 8)
                    .padding(.bottom, geo.size.height * (stage ? 0.85 : ClioReadingLayout.bottomRoom))
                    // Exactly the width given: nothing behind may widen the
                    // lines past the margins (12-20, text ran to the edge).
                    .frame(width: geo.size.width, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                .modifier(ClioLyricsBarFade(on: embedded))
                .overlay {
                    if !q.isEmpty, visibleIndices.isEmpty {
                        Text(String(localized: "No matches"))
                            .font(ClioType.secondary15())
                            .clioOnLight(.secondary)
                    }
                }
                .onScrollPhaseChange { _, phase in
                    scrollPhase = phase
                    if phase == .tracking || phase == .interacting {
                        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion,
                                                           duration: ClioMotion.wordFadeDuration)) {
                            following = false
                        }
                    }
                }
                .task(id: scrollPhase) {
                    guard lyrics.isSynced, !following, scrollPhase == .idle else { return }
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
                        following = true
                        scrollToCurrent(proxy)
                    }
                }
                .onChange(of: current) { _, _ in
                    guard following else { return }
                    withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
                        scrollToCurrent(proxy)
                    }
                }
                .onChange(of: lyrics.isSynced) { _, timed in
                    // The times came while it was open.
                    if timed { following = true }
                }
                .onChange(of: interludeLine) { _, _ in
                    guard following else { return }
                    withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
                        scrollToCurrent(proxy)
                    }
                }
                .onAppear {
                    // Opens on the line being sung, sharp from the first frame.
                    if lyrics.isSynced {
                        let t = runtime.playback.elapsedForDisplay(at: Date()) + Self.lead
                        current = lyrics.index(at: t)
                        interludeLine = lyrics.interlude(at: t)?.beforeLine
                    }
                    scrollToCurrent(proxy)
                }
                .modifier(ClioReadingLanding(size: geo.size, lineY: lineY,
                                             wanted: { following && lyrics.isSynced && current >= 0 && interludeLine == nil },
                                             scroll: { scrollToCurrent(proxy) }))
            }
        }
    }

    /// Keeps the line being sung (or the interlude dots) a third of the way
    /// down, or at the top on a table.
    private func scrollToCurrent(_ proxy: ScrollViewProxy) {
        guard lyrics.isSynced else { return }
        let anchor = stage ? UnitPoint(x: 0, y: 0.08) : ClioReadingLayout.anchor
        if interludeLine != nil {
            proxy.scrollTo("interlude", anchor: anchor)
        } else {
            proxy.scrollTo(max(0, current), anchor: anchor)
        }
    }

    @ViewBuilder
    private func row(_ index: Int, _ line: TimedLyrics.Line) -> some View {
        if line.text.isEmpty {
            // A stanza break (plain) or an instrumental break (timed): space only.
            Color.clear.frame(height: lyrics.isSynced ? 0 : 10)
        } else {
            let look = look(for: index)
            VStack(alignment: .leading, spacing: 4) {
                Text(line.text)
                    .font(ClioType.lyric(line.text, current: true, classical: classical, size: stage ? 54 : 30))
                    .tracking(ClioType.lyricTracking(line.text))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                // Translated, the meaning is in the translation already.
                if let t = showingTranslation ? translations[index] : ClioBopomofo.note(line.text, simplified: ClioType.simplifiedInterface) {
                    Text(t)
                        .font(stage ? ClioType.row22(t) : ClioType.secondary15(t))
                        .opacity(look.bright ? 0.9 : 0.7)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            .clioOnLight(look.bright ? .focus : .glow)
            .opacity(look.opacity)
            .blur(radius: look.blur)
            .scaleEffect(look.scale, anchor: .leading)
            .animation(lineAnimation(index), value: current)
            .animation(ClioMotion.animation(reduceMotion: reduceMotion,
                                            duration: ClioMotion.wordFadeDuration), value: following)
            .contentShape(Rectangle())
            .onTapGesture {
                ClioLyricLineTip().invalidate(reason: .actionPerformed)
                play(from: index)
            }
            // The tip anchors on the whole row so it sits centred with the
            // page margin on both sides; taps still land only on the line.
            .frame(maxWidth: .infinity, alignment: .leading)
            // On the line being sung, only for lyrics that can be played from.
            .popoverTip(lyrics.isSynced && index == max(0, current)
                        ? ClioTips.nowPlaying.currentTip as? ClioLyricLineTip : nil,
                        arrowEdge: .top)
            .tipViewStyle(ClioTipStyle())
            .contextMenu {
                #if os(iOS) && !PUBLIC_EDITION
                if !lyrics.lines[index].text.isEmpty {
                    Button(String(localized: "Pass This Line"), systemImage: "hand.point.up.left") {
                        ClioLyricLineTip().invalidate(reason: .actionPerformed)
                        ClioPassComposer.shared.composeNowPlaying(lyric: lyrics.lines[index])
                    }
                }
                #endif
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(lyrics.isSynced ? .isButton : [])
            .accessibilityHint(lyrics.isSynced ? String(localized: "Plays from this line.") : "")
        }
    }

    private struct Look { var bright: Bool; var opacity: Double; var blur: CGFloat; var scale: CGFloat }

    private func look(for index: Int) -> Look {
        guard lyrics.isSynced else { return Look(bright: true, opacity: 1, blur: 0, scale: 1) }
        if index == current, interludeLine == nil { return Look(bright: true, opacity: 1, blur: 0, scale: 1) }
        let distance = current < 0 ? index + 1 : abs(index - current)
        // Scrolling by hand: every line readable.
        guard following, !reduceMotion else {
            return Look(bright: false, opacity: index < current ? 0.7 : 0.85, blur: 0, scale: 1)
        }
        if stage { return Look(bright: false, opacity: index < current ? 0 : distance == 1 ? 0.68 : 0.5, blur: 0, scale: 1) }
        let blur = CGFloat(min(distance, 4)) * 1.1
        let opacity = ClioReadingLayout.opacity(index, current: current)
        return Look(bright: false, opacity: opacity, blur: blur, scale: 0.96)
    }

    /// Lines below the current one start moving slightly later, one after another.
    private func lineAnimation(_ index: Int) -> Animation? {
        guard !reduceMotion else { return ClioMotion.reduced }
        let steps = max(0, min(index - current, 8))
        return ClioMotion.readingLine.delay(Double(steps) * Self.cascade)
    }

    /// This device found the times. When it got them wrong, the lyrics can stand still.
    @ViewBuilder private var ownTimingNote: some View {
        if let info = runtime.playback.nowPlaying,
           let follows = ClioLyricsStore.shared.followsOwnTiming(title: info.title, artist: info.artist, duration: info.duration) {
            VStack(alignment: .leading, spacing: 0) {
                if follows {
                    Text(String(localized: "This device found the times by listening to the song."))
                        .font(ClioType.note13())
                        .clioOnLight(.glow)
                }
                Button {
                    ClioLyricsStore.shared.followOwnTiming(!follows, title: info.title, artist: info.artist, duration: info.duration)
                } label: {
                    Text(follows ? String(localized: "Keep the lyrics still") : String(localized: "Follow the song"))
                        .font(ClioType.secondary15(""))
                        .clioOnLight(.focus)
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                }
                .clioPressFadeStyle()
                .modifier(ClioTVRowFocus(id: "np:follow", binding: tvRowFocus))
                // The system's focus plate is light: the word on it is ink.
                .environment(\.clioOnFocusPlate, tvFocusedID == "np:follow")
                .accessibilityIdentifier("clio.ownTiming")
            }
            .padding(.top, 28)
        }
    }

    private var instrumentalNote: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Instrumental"))
                .font(ClioType.lyric(String(localized: "Instrumental"), current: true, classical: classical))
                .clioOnLight(.focus)
            Text(String(localized: "Lyrics from LRCLIB"))
                .font(ClioType.note13())
                .clioOnLight(.glow)
        }
        .padding(.leading, embedded ? 0 : ClioLayout.leading)
        .padding(.top, embedded ? 40 : 120)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Playback

    private func play(from index: Int) {
        guard let t = lyrics.lines[index].time else { return }
        runtime.playback.seek(to: t)
        seekTick += 1
        withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
            following = true
            current = index
        }
    }

    private func trackLines() async {
        guard lyrics.isSynced else { return }
        while !Task.isCancelled {
            let t = runtime.playback.elapsedForDisplay(at: Date()) + Self.lead
            let index = lyrics.index(at: t)
            let dots = lyrics.interlude(at: t)?.beforeLine
            if index != current || dots != interludeLine {
                withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
                    current = index
                    interludeLine = dots
                }
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    // MARK: Translation

    private func checkTranslation() async {
        requestID = UUID()
        modelTask?.cancel()
        configuration = nil
        translating = false
        translations = [:]
        showingTranslation = false
        languages = nil
        targetLanguage = nil
        asked = false
        guard !lyrics.instrumental, !lyrics.text.isEmpty,
              let found = await ClioTranslationLanguages.find(for: lyrics.text) else { return }
        let target = found.preferred(preferredTargetID)
        languages = found
        targetLanguage = target
        if prefersTranslation, found.isInstalled(target) || ClioLyricsTranslator.canTranslate(from: found.source, to: target)
            || Self.saved(translationKey) != nil { startTranslation() }
    }

    private func toggleTranslation() {
        guard languages != nil, !translating else { return }
        prefersTranslation = !showingTranslation
        asked = true
        if prefersTranslation { startTranslation() }
        else { showingTranslation = false }
    }

    private func chooseTarget(_ language: Locale.Language) {
        preferredTargetID = language.minimalIdentifier
        targetLanguage = language
        translations = [:]
        configuration = nil
        modelTask?.cancel()
        guard showingTranslation || prefersTranslation else { return }
        prefersTranslation = true
        asked = true
        startTranslation()
    }

    private func startTranslation() {
        guard let languages, let targetLanguage else { return }
        if let cached = Self.saved(translationKey) {
            translations = cached
            showingTranslation = true
        } else {
            translating = true
            requestID = UUID()
            if ClioLyricsTranslator.canTranslate(from: languages.source, to: targetLanguage) {
                translateWithModel(from: languages.source, to: targetLanguage, installed: languages.isInstalled(targetLanguage))
            } else {
                #if !os(tvOS)
                if #available(iOS 26.4, *) {
                    configuration = TranslationSession.Configuration(source: languages.source, target: targetLanguage, preferredStrategy: .highFidelity)
                } else {
                    configuration = TranslationSession.Configuration(source: languages.source, target: targetLanguage)
                }
                #endif
            }
        }
    }

    /// Stanza after stanza appears as it is ready. Whatever stops the model,
    /// the system's translation takes over from the start.
    private func translateWithModel(from source: Locale.Language, to target: Locale.Language, installed: Bool) {
        let id = requestID, key = translationKey, info = runtime.playback.nowPlaying
        let simplified = source.minimalIdentifier.lowercased().contains("hant") != true
        let lines = key.lines.map { ClioBopomofo.plain($0, simplified: simplified) }
        modelTask = Task {
            do {
                let out = try await ClioLyricsTranslator.translate(lines, title: info?.title ?? "", artist: info?.artist ?? "", to: target) { part in
                    guard requestID == id, key == translationKey else { return }
                    show(part)
                }
                guard requestID == id, key == translationKey else { return }
                finish(out, for: key)
            } catch {
                guard !Task.isCancelled, requestID == id, key == translationKey else { return }
                translations = [:]
                // A download question may only follow a tap.
                if asked || installed {
                    #if !os(tvOS)
                    if #available(iOS 26.4, *) {
                        configuration = TranslationSession.Configuration(source: source, target: target, preferredStrategy: .highFidelity)
                    } else {
                        configuration = TranslationSession.Configuration(source: source, target: target)
                    }
                    #endif
                } else {
                    translationFailed(quietly: true)
                }
            }
        }
    }

    private func show(_ words: [Int: String]) {
        translations = words
        guard !showingTranslation else { return }
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion, duration: ClioMotion.wordFadeDuration)) {
            showingTranslation = true
        }
    }

    private func finish(_ words: [Int: String], for key: TranslationKey) {
        Self.remember(words, key)
        ClioLyricsTranslationFiles.write(words, [key.song, key.target] + key.lines)
        show(words)
        translating = false
    }

    private func translationFailed(quietly: Bool) {
        if asked { prefersTranslation = false }
        showingTranslation = false
        translating = false
        configuration = nil
        if asked, !quietly { runtime.toast = String(localized: "Translation unavailable. Try again later.") }
    }
}

/// The Music app's interlude: three dots that fill one after another as the
/// break passes and breathe while it lasts.
struct ClioLyricsInterlude: View {
    let lyrics: TimedLyrics
    let playback: PlayerPlayback
    let lead: TimeInterval
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: false)) { context in
            let t = playback.elapsedForDisplay(at: context.date) + lead
            let progress = lyrics.interlude(at: t)?.progress ?? 1
            let breath = reduceMotion ? 1 : 1 + 0.06 * sin(context.date.timeIntervalSinceReferenceDate * 2 * .pi / 2.4)
            HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { i in
                    let fill = min(1, max(0, progress * 3 - Double(i)))
                    Circle()
                        .fill(.white.opacity(0.3 + 0.7 * fill))
                        .frame(width: 12, height: 12)
                }
            }
            .scaleEffect(breath, anchor: .leading)
            .frame(height: 36, alignment: .leading)
        }
        .accessibilityLabel(String(localized: "Instrumental break"))
    }
}

/// Embedded in Now Playing, the lines fade under its bars (F10).
private struct ClioLyricsBarFade: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.clioBarFade() } else { content }
    }
}
