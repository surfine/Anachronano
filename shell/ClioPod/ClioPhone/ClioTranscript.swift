import NanoOnWatchCore
import SwiftUI
import Translation

struct ClioTranscript: View {
    let episode: PodcastEpisode
    let playback: PlayerPlayback
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var editing: Bool
    @State private var query = ""
    @State private var showSearch = false
    @State private var following = true
    @State private var lineY: CGFloat?
    @State private var seekTick = 0
    @State private var language = ""
    /// The language is being downloaded: the page has to be there to ask.
    #if os(tvOS)
    @State private var fetching: Bool?
    #else
    @State private var fetching: TranslationSession.Configuration?
    #endif

    private var store: ClioTranscriptStore { .shared }
    private var job: ClioTranscriptJob? { store.job?.episode.id == episode.id ? store.job : nil }
    private var cues: [PodcastCue] { store.cues(for: episode.id) }
    private var translations: [Int: String] { store.translations }
    private var showingTranslation: Bool { store.wantsTranslation && !translations.isEmpty }
    private var translating: Bool { store.translating || fetching != nil }

    /// Said while the words at the listener's place are on their way.
    private var status: String? {
        #if DEBUG
        if ClioDebug.transcriptDemo { return nil }
        #endif
        guard let job else { return nil }
        switch job.phase {
        case .loading: return cues.isEmpty ? String(localized: "Loading transcript…") : nil
        case .preparing: return String(localized: "Preparing speech recognition…")
        case .idle, .listening:
            return job.isReady(at: player.nowPlaying?.elapsed ?? 0, ahead: 5) ? nil : String(localized: "Transcribing…")
        case .unavailable, .silent, .failed: return nil
        }
    }

    private var failure: String? {
        switch job?.phase {
        case .unavailable: String(localized: "Transcription is unavailable for this language or device")
        case .silent: String(localized: "No speech detected")
        case .failed(let reason): reason
        default: nil
        }
    }

    private var player: PlayerPodcastPlayer { playback.podcast }
    private var active: Int? {
        PodcastTranscript.activeIndex(in: cues, at: player.nowPlaying?.elapsed ?? 0)
    }

    var body: some View {
        Group {
            if embedded {
                content
            } else {
                content
                    .padding(.horizontal, ClioLayout.margin)
                    .padding(.top, 36)
                    .clioGrabber(top: 10) { dismiss() }
                    .onChange(of: player.episode) { if player.episode != episode { dismiss() } }
            }
        }
        .onAppear { store.pageOpened() }
        .onDisappear { store.pageClosed() }
        #if !os(tvOS)
        .translationTask(fetching) { @Sendable session in
            // Only the download needs the page; the words themselves are
            // translated as they come, page or no page.
            let result: Result<Void, any Error>
            do { try await session.prepareTranslation(); result = .success(()) } catch { result = .failure(error) }
            guard !Task.isCancelled else { return }
            await MainActor.run { fetched(result) }
        }
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !embedded { header }
            if !cues.isEmpty || status != nil {
                if showSearch && !cues.isEmpty {
                    ClioReadingSearch(placeholder: String(localized: "Search transcript"), query: $query, focus: $editing) {
                        query = ""
                        editing = false
                        withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) {
                            showSearch = false
                        }
                    }
                } else {
                    HStack(alignment: .center, spacing: 8) {
                        if let status {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                                Text(status)
                                    .font(ClioType.note13())
                                    .clioOnLight(.secondary)
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                        Spacer(minLength: 0)
                        if !cues.isEmpty {
                            ClioReadingTools(languages: store.languages, target: store.target, translating: translating,
                                             showing: showingTranslation, onSearch: {
                                withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) {
                                    showSearch = true
                                }
                                editing = true
                            }, onToggle: toggleTranslation, onChoose: chooseTarget)
                        }
                    }
                    .frame(minHeight: 36)
                }
            }
            if let failure {
                HStack(spacing: 12) {
                    Text(failure)
                        .font(ClioType.note13())
                        .clioOnLight(.secondary)
                    ClioTextToggle(title: String(localized: "Retry"), active: true) {
                        job?.restart(language: nil)
                    }
                }
            }
            if cues.isEmpty {
                Spacer(minLength: 0)
                if status == nil {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(String(localized: "No timed transcript available"))
                            .font(ClioType.row22())
                            .clioOnLight(.focus)
                        Text(String(localized: "Episodes are transcribed on this device as you listen. The first time, a language model may be downloaded."))
                            .font(ClioType.secondary15())
                            .clioOnLight(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 16) {
                            ForEach([("", String(localized: "Automatic")), ("zh-CN", "中文"), ("en-US", "English")], id: \.0) { code, label in
                                ClioTextToggle(title: label, active: language == code) {
                                    language = code
                                }
                            }
                        }
                        .padding(.top, 4)
                        ClioFilledButton(title: String(localized: "Transcribe"), systemName: "waveform") {
                            job?.restart(language: language.isEmpty ? nil : language)
                        }
                        .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
            } else {
                lines
            }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(String(localized: "Transcript")).font(ClioType.row22())
                Text(episode.title).font(ClioType.note13()).lineLimit(1).clioOnLight(.secondary)
            }
            Spacer()
            Button { playback.togglePodcastPlayback() } label: {
                Image(systemName: player.nowPlaying?.isPlaying == true ? "pause.fill" : "play.fill")
                    .frame(width: 44, height: 44)
            }
            .foregroundStyle(.white)
            .accessibilityIdentifier("transcript.transport")
            .accessibilityLabel(player.nowPlaying?.isPlaying == true ? Text(String(localized: "Pause")) : Text(String(localized: "Play")))
        }
    }

    private var lines: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                let current = active
                let indices = cues.indices.filter { query.isEmpty || cues[$0].text.localizedStandardContains(query) }
                ZStack(alignment: .bottom) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: ClioReadingLayout.spacing) {
                            ForEach(indices, id: \.self) { i in
                                let isCurrent = current == i
                                // By hand or while searching, every line reads the same.
                                let dim = isCurrent ? 1 : (following && query.isEmpty ? ClioReadingLayout.opacity(i, current: current ?? -1) : 0.85)
                                Button {
                                    if playback.source != .podcast || player.nowPlaying?.isPlaying != true {
                                        playback.togglePodcastPlayback()
                                    }
                                    player.seek(to: cues[i].start)
                                    seekTick += 1
                                    editing = false
                                    query = ""
                                    following = true
                                    withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
                                        proxy.scrollTo(i, anchor: ClioReadingLayout.anchor)
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(ClioTime.playback(cues[i].start))
                                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                                            .opacity(0.7)
                                        Text(cues[i].text)
                                            .font(ClioType.row22(cues[i].text))
                                            .lineSpacing(4)
                                            .multilineTextAlignment(.leading)
                                        if showingTranslation, let trans = translations[i], !trans.isEmpty {
                                            Text(trans)
                                                .font(ClioType.secondary15(trans))
                                                .lineSpacing(3)
                                                .multilineTextAlignment(.leading)
                                                .opacity(isCurrent ? 0.9 : 0.7)
                                        }
                                    }
                                    .clioOnLight(isCurrent ? .focus : .glow)
                                    .opacity(dim)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .clioReportsLine(isCurrent, to: $lineY)
                                .id(i)
                                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                            }
                        }
                        .padding(.top, query.isEmpty ? geo.size.height * ClioReadingLayout.topRoom : 8)
                        .padding(.bottom, geo.size.height * ClioReadingLayout.bottomRoom)
                        .frame(width: geo.size.width, alignment: .leading)
                    }
                    .scrollIndicators(.hidden)
                    .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                    .modifier(ClioTranscriptBarFade(on: embedded))
                    .overlay {
                        if indices.isEmpty {
                            Text(String(localized: "No matches"))
                                .font(ClioType.secondary15())
                                .clioOnLight(.secondary)
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onScrollPhaseChange { _, phase in if phase == .interacting { following = false } }
                    .sensoryFeedback(.impact(weight: .light), trigger: seekTick)
                    .onChange(of: current, initial: true) {
                        guard let current, following, query.isEmpty else { return }
                        withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
                            proxy.scrollTo(current, anchor: ClioReadingLayout.anchor)
                        }
                    }
                    .modifier(ClioReadingLanding(size: geo.size, lineY: lineY,
                                                 wanted: { following && query.isEmpty && current != nil },
                                                 scroll: { if let current { proxy.scrollTo(current, anchor: ClioReadingLayout.anchor) } }))
                    .onChange(of: query) {
                        following = query.isEmpty
                        if let i = query.isEmpty ? current : indices.first { proxy.scrollTo(i, anchor: .top) }
                    }

                    if !following && query.isEmpty {
                        Button {
                            following = true
                            if let current {
                                withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) {
                                    proxy.scrollTo(current, anchor: ClioReadingLayout.anchor)
                                }
                            }
                        } label: {
                            Text(String(localized: "Follow playback"))
                                .font(ClioType.note13())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 34)
                                .glassEffect(.regular.interactive(), in: .capsule)
                        }
                        .buttonStyle(ClioPressFade())
                        .padding(.bottom, 16)
                        .transition(.opacity)
                    }
                }
            }
        }
    }

    // MARK: Translation

    private func toggleTranslation() {
        guard let languages = store.languages, let target = store.target, !translating else { return }
        if store.wantsTranslation, !translations.isEmpty {
            withAnimation(ClioMotion.animation(reduceMotion: reduceMotion, duration: ClioMotion.wordFadeDuration)) {
                store.setTranslation(false)
            }
        } else {
            start(languages, target)
        }
    }

    private func chooseTarget(_ language: Locale.Language) {
        guard let languages = store.languages else { return }
        store.setTarget(language)
        start(languages, language)
    }

    private func start(_ languages: ClioTranslationLanguages, _ target: Locale.Language) {
        store.setTranslation(true)
        if !languages.isInstalled(target) {
            #if !os(tvOS)
            if #available(iOS 26.4, *) {
                fetching = TranslationSession.Configuration(source: languages.source, target: target, preferredStrategy: .highFidelity)
            } else {
                fetching = TranslationSession.Configuration(source: languages.source, target: target)
            }
            #endif
        }
    }

    private func fetched(_ result: Result<Void, any Error>) {
        fetching = nil
        switch result {
        case .success: Task { await store.languagesChanged() }
        case .failure(let error):
            store.setTranslation(false)
            if !ClioLineTranslator.wasDeclined(error) {
                ClioRuntime.shared.toast = String(localized: "Translation unavailable. Try again later.")
            }
        }
    }
}

/// Embedded in Now Playing, transcript lines fade cleanly under the top pivot
/// and bottom 5-key transport bar, matching `ClioLyricsView`.
private struct ClioTranscriptBarFade: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.clioBarFade() } else { content }
    }
}
