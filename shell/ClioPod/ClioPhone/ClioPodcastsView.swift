import NanoOnWatchCore
import SwiftUI

/// Podcasts: dusk light by default; an episode with cover artwork uses the
/// cover light. Subscriptions and episodes are plain rows with square covers
/// and no separators; the speed and sleep controls are text, the corner glass
/// holds playback and −30 s.
struct ClioPodcastsView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.clioStackNamespace) private var stackNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.clioSlot) private var slot
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID
    /// Side by side, the episodes of one show are a page of their own.
    var showsEpisodes = false
    /// The audiobooks word's page: only the books in the library.
    var booksOnly = false

    @State private var searching = false
    @State private var deleting: PodcastSubscription?
    @State private var coverPalette: ClioLightPalette?
    @State private var coverSourceID = ClioLightName.dusk.rawValue

    private var podcasts: PlayerPodcastModel { runtime.podcasts }
    private var player: PlayerPodcastPlayer { runtime.playback.podcast }

    private var lightKey: String {
        let info = player.nowPlaying
        return "\(player.episode?.id ?? "none")|\(info?.title ?? "")|\(info?.artworkURL?.absoluteString ?? "")"
    }

    private var shownShow: PodcastSubscription? {
        let list = podcasts.library.sorted + podcasts.library.books
        return list.first { $0.id == runtime.podcastShow } ?? list.first
    }

    private var pageTitle: String {
        if showsEpisodes { return shownShow?.title ?? "" }
        return booksOnly ? String(localized: "audiobooks") : String(localized: "podcasts")
    }

    private var palette: ClioLightPalette {
        coverPalette ?? ClioLightName.dusk.palette
    }

    var body: some View {
        ZStack {
            ClioLight(palette: palette, sourceID: coverSourceID,
                      paused: player.episode != nil && !(player.nowPlaying?.isPlaying ?? false))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClioScreenTitle(title: pageTitle)
                        .clioMatched(id: showsEpisodes ? "clio-podcast-show" : (booksOnly ? "clio-word-audiobooks" : "clio-word-podcasts"),
                                     namespace: stackNamespace, reduceMotion: reduceMotion)
                        .padding(.top, slot?.short == true ? 0 : ClioLayout.titleBelowBar)
                    if showsEpisodes {
                        if let show = shownShow {
                            episodeList(show)
                                .padding(.leading, -12)
                        }
                    } else if booksOnly {
                        subscriptionsList
                            .padding(.top, ClioLayout.sectionGap)
                    } else {
                    // iPad: search on the left, subscriptions on the right.
                    ClioPageColumns {
                        searchBlock
                            .clioRise(index: 0)
                            .padding(.top, ClioLayout.titleGap)
                        if let message = podcasts.lastMessage, !message.isEmpty {
                            Text(message)
                                .font(ClioType.note13())
                                .clioOnLight(.glow)
                                .padding(.top, 12)
                        }
                    } secondary: {
                        subscriptionsList
                            .padding(.top, ClioLayout.sectionGap)
                    }
                    }
                }
                .padding(.leading, ClioLayout.leading)
                .padding(.trailing, ClioLayout.leading)
                .padding(.bottom, ClioLayout.sectionGap)
                .clioReadableMeasure(maxWidth: clioWideMeasure)
            }
            // The list of shows and a show's episodes are two pages side by
            // side and one on an upright iPhone, where an unfolded show's
            // episodes keep the place.
            .modifier(ClioKeepsRow(list: (slot == nil && runtime.podcastShow != nil) || showsEpisodes
                                       ? "episodes|\(shownShow?.id ?? "")" : "shows",
                                   places: runtime.places))
            .scrollIndicators(.hidden)
            // Beside the list of shows, the list has the button.
            .clioPageBar(title: pageTitle, showsTrailing: slot == nil || !showsEpisodes) {
                ClioToolbarOutputButton()
            }
        }
        .task {
            #if DEBUG
            if ClioDebug.isDemo { podcasts.seedClioDemoIfNeeded() }
            #endif
            await podcasts.refreshAll(manual: false)
        }
        .task(id: lightKey) { await loadCoverLight() }
        .confirmationDialog(String(localized: "Delete this book?"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { book in
            Button(String(localized: "Delete"), role: .destructive) { runtime.deleteBook(book) }
        } message: { _ in
            Text(String(localized: "The copy in ClioPod is deleted. The original file stays where it was."))
        }
    }

    private func loadCoverLight() async {
        guard player.episode != nil, let info = player.nowPlaying, let url = info.artworkURL else {
            coverPalette = nil
            coverSourceID = ClioLightName.dusk.rawValue
            return
        }
        let key = info.artworkURL?.absoluteString ?? info.title
        if let (data, _) = try? await URLSession.shared.data(from: url),
           let sampled = ClioLightSampler.palette(from: data, cacheKey: "podcast:" + key) {
            guard !Task.isCancelled else { return }
            coverPalette = sampled
            coverSourceID = "podcast:" + key
        } else {
            coverPalette = nil
            coverSourceID = ClioLightName.dusk.rawValue
        }
    }

    // MARK: Search and subscriptions

    private var searchBlock: some View {
        VStack(alignment: .leading, spacing: 12) {
            ClioInputField(placeholder: String(localized: "Search podcasts or paste a feed link"),
                           text: Bindable(runtime.drafts).podcastTerm) {
                submitSearch()
            }
            if searching {
                Text(String(localized: "…"))
                    .font(ClioType.secondary15())
                    .clioOnLight(.glow)
            }
            if !podcasts.searchResults.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(podcasts.searchResults.prefix(8)) { result in
                        let subscribed = podcasts.isSubscribed(result)
                        ClioListRow(title: result.title,
                                    subtitle: result.author,
                                    trailing: subscribed ? String(localized: "subscribed")
                                                         : String(localized: "subscribe"),
                                    coverSeed: ClioArtwork.seed(title: result.title, artist: result.author),
                                    coverURL: result.artworkURL,
                                    focusID: "podcastsearch:\(result.id)") {
                            guard !subscribed else { return }
                            Task { await podcasts.subscribe(result) }
                        }
                    }
                }
                // As far from the field as the subscriptions are.
                .padding(.top, ClioLayout.sectionGap - 12)
            } else if let error = podcasts.searchError, !error.isEmpty {
                Text(error)
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
            }
        }
    }

    private func submitSearch() {
        let text = runtime.drafts.podcastTerm.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
           ["http", "https", "feed", "itpc"].contains(scheme) {
            Task {
                await runtime.handleIncoming(url)
                runtime.drafts.podcastTerm = ""
            }
            return
        }
        searching = true
        Task {
            await podcasts.search(text)
            searching = false
        }
    }

    @ViewBuilder
    private var subscriptionsList: some View {
        let books = podcasts.library.books
        if !booksOnly {
            if podcasts.library.sorted.isEmpty {
                Text(String(localized: "No subscriptions yet"))
                    .font(ClioType.row22())
                    .clioOnLight(.glow)
            } else {
                rows(podcasts.library.sorted, prefix: "show")
            }
        }
        if !books.isEmpty {
            if !booksOnly {
                Text(String(localized: "audiobooks"))
                    .font(ClioType.largeRow30())
                    .clioOnLight(.focus)
                    .padding(.top, ClioLayout.sectionGap)
                    .padding(.bottom, 8)
                    .accessibilityAddTraits(.isHeader)
            }
            rows(books, prefix: "book")
        } else if booksOnly {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "No audiobooks yet"))
                    .font(ClioType.row22())
                    .clioOnLight(.glow)
                Text(String(localized: "Import an .m4b or an audiobook file in Settings."))
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
            }
        }
    }

    private func rows(_ list: [PodcastSubscription], prefix: String) -> some View {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(list.enumerated()), id: \.element.id) { index, sub in
                    VStack(alignment: .leading, spacing: 0) {
                        let latestDate = sub.episodes.compactMap(\.published).max()
                        let showSubtitle: String? = {
                            let parts = [
                                sub.author.isEmpty ? nil : sub.author,
                                latestDate.map(Self.relativeDate)
                            ].compactMap { $0 }
                            return parts.isEmpty ? nil : parts.joined(separator: "  ")
                        }()
                        ClioListRow(title: sub.title,
                                    subtitle: showSubtitle,
                                    trailing: sub.episodes.isEmpty ? nil : "\(sub.episodes.count)",
                                    coverSeed: ClioArtwork.seed(title: sub.title, artist: sub.author),
                                    coverURL: sub.artworkURL,
                                    focusID: "\(prefix):\(index)") {
                            withAnimation(ClioMotion.animation(reduceMotion: reduceMotion,
                                                              duration: ClioMotion.wordFadeDuration)) {
                                // Under its row, a second touch folds a show.
                                let folds = slot == nil && runtime.podcastShow == sub.id
                                runtime.podcastShow = folds ? nil : sub.id
                            }
                            if let slot { runtime.spread.reveal(slot.depth + 1, reduceMotion: reduceMotion) }
                        }
                        .clioLitRow(slot != nil && shownShow?.id == sub.id)
                        .clioPlaced(sub.id)
                        #if os(iOS)
                        .contextMenu {
                            #if !PUBLIC_EDITION
                            ClioPinMenuItem(content: .podcast(sub))
                            #endif
                            if sub.isBook {
                                Button(String(localized: "Delete Book"), systemImage: "trash", role: .destructive) { deleting = sub }
                            } else {
                                #if !PUBLIC_EDITION
                                ClioPassMenuItem(content: .podcast(sub))
                                #endif
                            }
                        }
                        #endif
                        .clioRise(index: index)
                        if slot == nil, runtime.podcastShow == sub.id {
                            episodeList(sub)
                            .padding(.top, 4)
                            .padding(.bottom, 12)
                        }
                    }
                }
            }
    }

    private func episodeList(_ sub: PodcastSubscription) -> some View {
        // A book reads from its first part; a show's newest comes first.
        let episodes = sub.isBook ? sub.episodes : Array(sub.episodes.reversed())
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(episodes.enumerated()), id: \.element.id) { index, episode in
                let isCurrent = runtime.playback.source == .podcast
                    && player.subscriptionID == sub.id && player.episode?.id == episode.id
                let isPlaying = isCurrent && player.nowPlaying?.isPlaying == true && !player.buffering
                episodeRow(episode, state: sub.state(of: episode.id), isPlaying: isPlaying) {
                    runtime.playPodcast(episode, in: sub.id)
                }
                .clioPlaced(episode.id)
                if index < episodes.count - 1 {
                    Rectangle()
                        .fill(.white.opacity(0.1))
                        .frame(height: 0.5)
                        .padding(.leading, 12)
                }
            }
        }
    }

    private func episodeRow(_ episode: PodcastEpisode,
                            state: EpisodeState,
                            isPlaying: Bool,
                            action: @escaping () -> Void) -> some View {
        let isPlayed = state == .played
        let snippet = Self.plainSummary(episode.summary)
        let dateText = episode.published.map(Self.relativeDate)
        let isFresh = episode.published.map { Date().timeIntervalSince($0) < 86_400 } == true && state == .unplayed

        return Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                if let dateText {
                    HStack(spacing: 6) {
                        if isFresh {
                            Circle()
                                .fill(.white)
                                .frame(width: 5, height: 5)
                        }
                        Text(dateText)
                            .font(ClioType.note13())
                            .clioOnLight(.glow)
                    }
                }
                Text(episode.title)
                    .font(ClioType.row22(episode.title))
                    .clioOnLight(isPlayed && !isPlaying ? .secondary : .focus)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if !snippet.isEmpty {
                    Text(snippet)
                        .font(ClioType.note13(snippet))
                        .clioOnLight(.secondary)
                        .lineLimit(2)
                        .lineSpacing(3)
                        .multilineTextAlignment(.leading)
                }
                episodeMetaPill(episode: episode, state: state, isPlaying: isPlaying)
                    .padding(.top, 4)
            }
            .environment(\.clioOnFocusPlate, tvFocusedID == "episode:\(episode.id)")
            .padding(.leading, 12)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .clioPressFadeStyle()
        #if os(tvOS)
        .modifier(ClioTVRowFocus(id: "episode:\(episode.id)", binding: tvRowFocus))
        #endif
    }

    private func episodeMetaPill(episode: PodcastEpisode, state: EpisodeState, isPlaying: Bool) -> some View {
        let duration = episode.duration ?? 0
        let remaining: TimeInterval? = {
            if case let .inProgress(pos) = state, duration > pos {
                return duration - pos
            }
            return nil
        }()
        let progressFraction: Double? = {
            if case let .inProgress(pos) = state, duration > 0 {
                return min(1, max(0, pos / duration))
            }
            return nil
        }()

        return HStack(spacing: 8) {
            HStack(spacing: 5) {
                if isPlaying {
                    Image(systemName: "waveform")
                        .font(.system(size: 11, weight: .semibold))
                        .symbolEffect(.variableColor.iterative, isActive: true)
                    Text(String(localized: "playing"))
                        .font(.system(size: 12, weight: .medium))
                } else if state == .played {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                    Text(duration > 0 ? Self.compactDuration(duration) : String(localized: "played"))
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10, weight: .semibold))
                    if let remaining {
                        Text(Self.compactDuration(remaining))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                    } else if duration > 0 {
                        Text(Self.compactDuration(duration))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                    } else {
                        Text(String(localized: "Play"))
                            .font(.system(size: 12, weight: .medium))
                    }
                }
            }
            .foregroundStyle(.white.opacity(state == .played && !isPlaying ? 0.65 : 0.95))
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(Capsule().fill(.white.opacity(isPlaying ? 0.24 : 0.13)))

            if let fraction = progressFraction, !isPlaying {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.18))
                        Capsule().fill(.white.opacity(0.75))
                            .frame(width: geo.size.width * fraction)
                    }
                }
                .frame(width: 44, height: 3)
            }
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private static func relativeDate(_ date: Date) -> String {
        let now = Date()
        let delta = now.timeIntervalSince(date)
        if delta >= 0 && delta < 7 * 86_400 {
            return relativeFormatter.localizedString(for: date, relativeTo: now)
        }
        let cal = Calendar.current
        if cal.component(.year, from: date) == cal.component(.year, from: now) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private static func compactDuration(_ seconds: TimeInterval) -> String {
        let totalMinutes = max(1, Int((seconds / 60).rounded()))
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if hours > 0 {
            return mins > 0 ? "\(hours)h \(mins)m" : "\(hours)h"
        }
        return "\(totalMinutes)m"
    }

    private static func plainSummary(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        let noTags = raw.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        let decoded = noTags
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        return decoded
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
