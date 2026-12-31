import MusicKit
import NanoOnWatchCore
import SwiftUI

/// Now Playing's third page, "up next" (12-20 decision H3):
/// - songs: what plays after this one;
/// - radio: what this station just played, newest first; tap one to tag it;
/// - podcasts: the episode's chapters (tap to jump), then the show's next episodes.
struct ClioUpNextPage: View {
    let runtime: ClioRuntime
    /// A song is held by its handle: pulling down must not close the page.
    var holding: Binding<Bool> = .constant(false)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Apple TV: the remote's focus among the rows of this page.
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    private var playback: PlayerPlayback { runtime.playback }

    var body: some View {
        switch playback.source {
        case .account, .imported: songList
        default: otherList
        }
    }

    private var otherList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                switch playback.source {
                case .radio: radioRows
                case .podcast: podcastRows
                case .video: note(String(localized: "Nothing comes after this video."))
                case .account, .imported: EmptyView()
                }
            }
            .padding(.top, 20)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .clioBarFade()
        .foregroundStyle(.white)
    }

    // MARK: Songs

    /// Songs to come, shuffled or not. A tap plays one now, the handle moves it,
    /// a swipe takes it away (F9b, 2026-12-21; handle 2026-12-24: a long press
    /// opens the menu, which kept the rows from being picked up).
    /// A queue made outside ClioPod cannot be read: the page says so and offers
    /// to go on from here with one that can.
    private var songList: some View {
        let next = playback.upNext(limit: 100)
        let editing = playback.upNextEditing
        let editable = editing == .available && !next.isEmpty
        return ClioReorderList(items: ClioUpNextItem.items(next), isEnabled: editable, holding: holding) { from, to in
            playback.moveUpNext(from: [from], to: to)
        } header: {
            switch editing {
            case .foreignQueue:
                takeOver(String(localized: "This music was started outside ClioPod. Apple doesn't let other apps see what plays next."),
                         button: String(localized: "Go on with this album"),
                         after: String(localized: "The songs queued in Music are replaced. This one keeps playing."))
            case .systemShuffle:
                takeOver(String(localized: "Shuffle was turned on outside ClioPod, so the order can't be shown."),
                         button: String(localized: "Shuffle in ClioPod"),
                         after: String(localized: "The songs get a new order you can see and change."))
            case .available, .hidden:
                if next.isEmpty { note(String(localized: "Nothing is queued after this song.")) }
            }
        } row: { index, item in
            songRow(item.song, index: editable ? index : nil, count: next.count)
                #if !os(tvOS)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if editable {
                        Button(String(localized: "Remove"), systemImage: "minus.circle", role: .destructive) {
                            remove(index)
                        }
                    }
                }
                #endif
        }
        .contentMargins(.top, 20, for: .scrollContent)
        .contentMargins(.bottom, 40, for: .scrollContent)
        .scrollIndicators(.hidden)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .clioBarFade()
        .foregroundStyle(.white)
    }

    @State private var takingOver = false

    private func takeOver(_ text: String, button: String, after: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            note(text)
            Button {
                takingOver = true
                Task {
                    await playback.takeOverQueue()
                    takingOver = false
                }
            } label: {
                Text(button)
                    .font(ClioType.row22(button))
                    .clioOnLight(.focus)
                    .clioRowTarget()
            }
            .clioPressWordStyle()
            .clioTVFocusRow("upnext:takeover", tvRowFocus, tvFocusedID)
            .disabled(takingOver)
            Text(after)
                .font(ClioType.note13(after))
                .clioOnLight(.glow)
        }
    }

    private func remove(_ index: Int) {
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { playback.removeUpNext(at: [index]) }
    }

    // MARK: Radio

    @ViewBuilder
    private var radioRows: some View {
        let radio = runtime.radio
        let station = radio.currentStation
        let played = Array(radio.state.history.filter { song in
            station.map { song.stationID == $0.id || song.station == $0.name } ?? true
        }.prefix(15))
        if played.isEmpty {
            note(String(localized: "Songs this station plays show up here."))
        } else {
            section(String(localized: "played on this station"))
            // Not by the song's own ID: stations repeat songs, and a lazy list
            // leaves a row blank when two share one. The time tells them apart.
            ForEach(played, id: \.self) { song in
                let tagged = radio.state.taggedSongs.contains { $0.id == song.id }
                Button {
                    guard !tagged else { return }
                    radio.tag(song)
                } label: {
                    row(title: song.title,
                        subtitle: tagged ? String(format: String(localized: "%@, tagged"), song.artist) : song.artist,
                        trailing: tagged ? "tag.fill" : "tag")
                }
                .clioPressWordStyle()
                .clioTVFocusRow("upnext:radio:\(song.id)", tvRowFocus, tvFocusedID)
                .accessibilityHint(tagged ? Text("") : Text(String(localized: "Tags this song.")))
                .sensoryFeedback(.success, trigger: tagged)
            }
        }
    }

    // MARK: Podcasts

    @ViewBuilder
    private var podcastRows: some View {
        let player = playback.podcast
        let chapters = player.chapters
        let current = PodcastTransport.chapterIndex(at: playback.elapsedForDisplay(at: .now), in: chapters)
        if !chapters.isEmpty {
            section(String(localized: "chapters"))
            ForEach(Array(chapters.enumerated()), id: \.offset) { index, chapter in
                Button {
                    playback.seek(to: chapter.start)
                } label: {
                    row(title: chapter.title, subtitle: ClioTime.playback(chapter.start),
                        bright: index == current)
                }
                .clioPressWordStyle()
                .clioTVFocusRow("upnext:chapter:\(index)", tvRowFocus, tvFocusedID)
                .accessibilityAddTraits(index == current ? .isSelected : [])
            }
        }
        let next = nextEpisodes
        if !next.isEmpty {
            section(String(localized: "next episodes"))
                .padding(.top, chapters.isEmpty ? 0 : 16)
            ForEach(next, id: \.id) { episode in
                Button {
                    if let id = player.subscriptionID { runtime.playPodcast(episode, in: id) }
                } label: {
                    row(title: episode.title,
                        subtitle: episode.published.map { $0.formatted(date: .abbreviated, time: .omitted) } ?? "")
                }
                .clioPressWordStyle()
                .clioTVFocusRow("upnext:episode:\(episode.id)", tvRowFocus, tvFocusedID)
            }
        }
        if chapters.isEmpty && next.isEmpty {
            note(String(localized: "This is the newest episode, and it has no chapters."))
        }
    }

    /// The show's episodes after this one, the order ⏭ goes in.
    private var nextEpisodes: [PodcastEpisode] {
        let player = playback.podcast
        guard let e = player.episode, let id = player.subscriptionID,
              let s = player.model.library.subscription(id),
              let i = s.episodes.firstIndex(where: { $0.id == e.id }) else { return [] }
        return Array(s.episodes.dropFirst(i + 1).prefix(3))
    }

    // MARK: Pieces

    private func section(_ title: String) -> some View {
        Text(title)
            .font(ClioType.note13())
            .clioOnLight(.glow)
            .padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(title: String, subtitle: String, trailing: String? = nil, bright: Bool = true,
                     classical: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(ClioType.row22(title, classical: classical))
                    .clioOnLight(bright ? .focus : .glow)
                    .lineLimit(2)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(ClioType.secondary15(subtitle, classical: classical))
                        .clioOnLight(.glow)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let trailing {
                Image(systemName: trailing)
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 10)
        .clioRowTarget()
        .accessibilityElement(children: .combine)
    }

    /// A song to come, with its cover as in the mini player (F9a, 2026-12-21).
    /// Held, it shows the song and offers what ClioPod can do with any song:
    /// pass it, pin it to Home. Songs ClioPod imported use the same row.
    /// `index` is set when the row can be moved and removed (F9b).
    private func songRow(_ song: MusicEntry, index: Int? = nil, count: Int = 0) -> some View {
        let seed = ClioArtwork.seed(title: song.title, artist: song.artist, album: song.album)
        let artwork = (runtime.accounts.current as? DeviceMusicBackend)?.artwork(for: song)
        return Button {
            if let index { withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { playback.playUpNext(at: index) } }
        } label: { HStack(spacing: 12) {
            ClioArtworkCover(artwork: artwork, seed: seed)
                .frame(width: 44, height: 44)
            // Movements of one work differ only in the movement: it goes first,
            // where a long title does not cut it off.
            if let work = song.classicalInfo, let movement = work.shortMovement {
                row(title: movement, subtitle: work.work, classical: true)
            } else {
                row(title: song.title, subtitle: song.artist, classical: song.isClassical)
            }
        } }
        .clioPressWordStyle()
        .clioTVFocusRow(index.map { "upnext:song:\($0)" } ?? "upnext:song:none", tvRowFocus, tvFocusedID)
        .disabled(index == nil)
        .accessibilityIdentifier("upnext.song")
        #if os(iOS)
        .contentShape(.contextMenuPreview, .rect(cornerRadius: 12))
        #endif
        .accessibilityElement(children: .combine)
        .modifier(ClioUpNextRowActions(index: index, count: count, playback: playback))
        .contextMenu {
            #if os(iOS)
            ClioSongMenuItems(entry: song, runtime: runtime)
            #endif
            if let index, index > 0 {
                Button(String(localized: "Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward") {
                    withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { playback.moveUpNext(from: [index], to: 0) }
                }
            }
            if let index {
                Button(String(localized: "Remove from Up Next"), systemImage: "minus.circle", role: .destructive) {
                    remove(index)
                }
            }
        } preview: {
            ClioUpNextSongPreview(song: song, artwork: artwork, seed: seed)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(ClioType.body17(text))
            .clioOnLight(.glow)
            .padding(.top, 8)
    }
}

/// The song as a long press shows it: the cover large, then its names.
/// A classical movement names its composer and work.
private struct ClioUpNextSongPreview: View {
    let song: MusicEntry
    let artwork: Artwork?
    let seed: String

    var body: some View {
        let work = song.classicalInfo
        let classical = work != nil
        VStack(alignment: .leading, spacing: 4) {
            ClioArtworkCover(artwork: artwork, seed: seed, cornerRadius: ClioLayout.coverLargeRadius)
                .frame(width: 248, height: 248)
                .padding(.bottom, 10)
            Text(song.title)
                .font(ClioType.row22(song.title, classical: classical))
                .lineLimit(2)
            if let work {
                if let composer = work.composer, !composer.isEmpty {
                    Text(composer).font(ClioType.secondary15(composer, classical: true))
                }
                if work.work != song.title {
                    Text(work.work).font(ClioType.note13(work.work, classical: true)).foregroundStyle(.secondary)
                }
            } else if !song.artist.isEmpty {
                Text(song.artist).font(ClioType.secondary15(song.artist))
            }
            if !song.album.isEmpty {
                Text(song.album)
                    .font(ClioType.note13(song.album, classical: classical))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .foregroundStyle(.white)
        .padding(16)
        .frame(width: 280, alignment: .leading)
        .background(Color(white: 0.12))
    }
}

extension View {
    /// For a ScrollView that runs under Now Playing's bars (F10, 2026-12-21):
    /// lines fade out as they pass under the page titles and the controls, on
    /// top of the system's soft edge, so no row's words sit legibly behind a
    /// control's words.
    func clioBarFade() -> some View { modifier(ClioBarFade()) }
}

private struct ClioBarFade: ViewModifier {
    /// How far the lines reach under each bar, fading, and how far inside
    /// the frame they are already fading.
    private static let under: (top: CGFloat, bottom: CGFloat) = (0, 0)
    private static let inside: (top: CGFloat, bottom: CGFloat) = (36, 36)
    @State private var height: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            // The frame ends where the bars begin; the scroll view draws on
            // under them, so the mask reaches past the frame too.
            .mask {
                let total = max(1, height + Self.under.top + Self.under.bottom)
                LinearGradient(stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: (Self.under.top + Self.inside.top) / total),
                    .init(color: .black, location: max(0, (Self.under.top + height - Self.inside.bottom) / total)),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom)
                .padding(.top, -Self.under.top)
                .padding(.bottom, -Self.under.bottom)
            }
    }
}

/// VoiceOver's way to rearrange up next: move up, move down, remove (F9b).
private struct ClioUpNextRowActions: ViewModifier {
    let index: Int?
    let count: Int
    let playback: PlayerPlayback

    func body(content: Content) -> some View {
        if let index {
            content
                .accessibilityAction(named: Text(String(localized: "Move up"))) {
                    guard index > 0 else { return }
                    playback.moveUpNext(from: [index], to: index - 1)
                }
                .accessibilityAction(named: Text(String(localized: "Move down"))) {
                    guard index + 1 < count else { return }
                    playback.moveUpNext(from: [index], to: index + 2)
                }
                .accessibilityAction(named: Text(String(localized: "Remove from Up Next"))) {
                    playback.removeUpNext(at: [index])
                }
        } else {
            content
        }
    }
}

/// Play Next and Play Last, for a song, an album or a playlist held in a list.
/// Not offered when what plays has no queue it could join.
struct ClioQueueMenuItems: View {
    let entry: MusicEntry
    let playback: PlayerPlayback

    var body: some View {
        if playback.canEnqueue(entry) {
            Button(String(localized: "Play Next"), systemImage: "text.line.first.and.arrowtriangle.forward") {
                playback.enqueue([entry], next: true)
            }
            Button(String(localized: "Play Last"), systemImage: "text.line.last.and.arrowtriangle.forward") {
                playback.enqueue([entry], next: false)
            }
        }
    }
}

/// A song to come. A song queued twice is two rows.
struct ClioUpNextItem: Identifiable, Equatable {
    let id: String
    let song: MusicEntry

    static func items(_ songs: [MusicEntry]) -> [ClioUpNextItem] {
        var seen: [String: Int] = [:]
        return songs.map { song in
            let n = seen[song.id, default: 0]
            seen[song.id] = n + 1
            return ClioUpNextItem(id: "\(song.id)#\(n)", song: song)
        }
    }
}

/// Rows with a handle at the end, as in Music: held, the row follows the finger
/// at once, the others make room, and the list scrolls when it nears an edge.
struct ClioReorderList<Item: Identifiable & Equatable, Header: View, Row: View>: View where Item.ID == String {
    let items: [Item]
    let isEnabled: Bool
    var holding: Binding<Bool> = .constant(false)
    /// Where the row was and, as a list's move counts, where it goes.
    let move: (Int, Int) -> Void
    @ViewBuilder let header: () -> Header
    @ViewBuilder let row: (Int, Item) -> Row

    /// The order while a row is held.
    @State private var draft: [Item]?
    @State private var held: String?
    /// The finger in the visible part, and where on the row it holds.
    @State private var finger: CGFloat = 0
    @State private var grip: CGFloat = 0
    @State private var frames: [String: CGRect] = [:]
    @State private var offset: CGFloat = 0
    @State private var height: CGFloat = 0
    @State private var contentHeight: CGFloat = 0
    @State private var position = ScrollPosition()
    @State private var picks = 0
    @State private var steps = 0
    /// The queue changed under the hand: this drag is over, though the finger is still down.
    @State private var ignoring = false
    @GestureState private var isHolding = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var settling: Animation { reduceMotion ? ClioMotion.reduced : ClioMotion.snappy }

    private static var content: String { "clio.reorder.content" }
    private static var visible: String { "clio.reorder.visible" }

    /// The middle of the held row, in the list.
    private var middle: CGFloat { finger + offset - grip }

    var body: some View {
        let shown = draft ?? items
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header()
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
                        let isHeld = held == item.id
                        HStack(spacing: 0) {
                            row(index, item)
                            if isEnabled { handle(item) }
                        }
                        .offset(y: isHeld ? middle - (frames[item.id]?.midY ?? middle) : 0)
                        .scaleEffect(isHeld ? 1.02 : 1)
                        // Measured outside the offset: inside it, the row would
                        // chase its own position.
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.content)) } action: { frames[item.id] = $0 }
                        .zIndex(isHeld ? 1 : 0)
                        // A row out of sight has no place that counts.
                        .onDisappear { frames[item.id] = nil }
                        .transition(.opacity)
                    }
                }
            }
            .coordinateSpace(.named(Self.content))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .coordinateSpace(.named(Self.visible))
        #if !os(tvOS)
        .clioSwipeActionsContainer()
        #endif
        .scrollPosition($position)
        .scrollDisabled(held != nil)
        .onScrollGeometryChange(for: [CGFloat].self) { g in
            [g.contentOffset.y, g.containerSize.height, g.contentSize.height]
        } action: { _, now in
            offset = now[0]
            height = now[1]
            contentHeight = now[2]
            if held != nil { settle() }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: picks)
        .sensoryFeedback(.selection, trigger: steps)
        .task(id: held) { await scrollAtEdges() }
        .onChange(of: isHolding) { _, now in
            holding.wrappedValue = now
            guard !now else { return }
            if ignoring { ignoring = false } else { drop() }
        }
        .onDisappear { holding.wrappedValue = false }
        // The queue changed under the hand (the next song began): let go.
        .onChange(of: items) {
            guard held != nil else { return }
            draft = nil
            held = nil
            ignoring = true
        }
    }

    private func handle(_ item: Item) -> some View {
        Image(systemName: "line.3.horizontal")
            .font(ClioType.secondary15())
            .clioOnLight(.glow)
            .frame(width: 44)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            #if !os(tvOS)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.visible))
                    .updating($isHolding) { _, state, _ in state = true }
                    .onChanged { value in
                        guard !ignoring else { return }
                        finger = min(max(0, value.location.y), height)
                        if held == nil {
                            guard let frame = frames[item.id] else { return }
                            draft = items
                            grip = value.startLocation.y + offset - frame.midY
                            withAnimation(settling) { held = item.id }
                            picks += 1
                        }
                        settle()
                    }
            )
            #endif
            // VoiceOver moves a row with its actions.
            .accessibilityHidden(true)
    }

    /// The held row takes the place of a neighbour once past its middle.
    private func settle() {
        guard let held, var order = draft, let i = order.firstIndex(where: { $0.id == held }) else { return }
        var to = i
        while to + 1 < order.count, let next = frames[order[to + 1].id], middle > next.midY { to += 1 }
        while to <= i, to > 0, let before = frames[order[to - 1].id], middle < before.midY { to -= 1 }
        guard to != i else { return }
        order.insert(order.remove(at: i), at: to)
        withAnimation(settling) { draft = order }
        steps += 1
    }

    private func drop() {
        guard let held, let order = draft,
              let from = items.firstIndex(where: { $0.id == held }), let to = order.firstIndex(where: { $0.id == held }) else {
            self.held = nil
            draft = nil
            return
        }
        if from != to { move(from, to > from ? to + 1 : to) }
        withAnimation(settling) {
            self.held = nil
            draft = nil
        }
    }

    private func scrollAtEdges() async {
        guard held != nil else { return }
        let edge: CGFloat = 70
        while !Task.isCancelled, held != nil {
            let speed: CGFloat = finger < edge ? finger - edge : finger > height - edge ? finger - (height - edge) : 0
            if speed != 0 {
                let y = min(max(0, offset + max(-12, min(12, speed / 5))), max(0, contentHeight - height))
                if y != offset { position.scrollTo(y: y) }
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
    }
}
