import MusicKit
import NanoOnWatchCore
import SwiftUI
import LinkPresentation
import UIKit
import UniformTypeIdentifiers
import os

// Pass (遞) and Ice (冰), after Zune's Squirt (2026-12-20 decisions, see
// docs/cliopod/pass-design.html): hand someone a song, a line, a station, a
// podcast moment, an album, a playlist or an artist. Only a pointer travels;
// what you were handed waits as ice in Quickplay and melts after seven days.

extension UTType {
    static let clioPass = UTType(exportedAs: "me.aaronlau.cliopod.pass")
}

// MARK: - Ice

@MainActor
@Observable
final class ClioIce {
    static let shared = ClioIce()

    private(set) var box = IceBox()
    private static let key = "clioIce.v1"
    private let persists = !ClioDebug.isDemo

    private init() {
        guard persists, let data = UserDefaults.standard.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode(IceBox.self, from: data) else { return }
        box = saved
        box.melt()
    }

    var live: [IceBox.Ice] { box.live() }

    func receive(_ pass: PassPayload) {
        box.receive(pass)
        save()
    }

    func melt() {
        if box.melt() { save() }
    }

    func remove(_ ice: IceBox.Ice) {
        box.remove(ice.id)
        save()
    }

    /// Keep: it leaves Ice and is pinned to Quickplay (2026-12-20: Quickplay only,
    /// never the Apple Music library). False when Quickplay has no room.
    @discardableResult
    func keep(_ ice: IceBox.Ice) -> Bool {
        let quickplay = ClioQuickplay.shared
        let content = ClioPassBridge.content(for: ice.pass)
        guard quickplay.isPinned(content) || quickplay.canPin else { return false }
        quickplay.setPinned(content, true)
        remove(ice)
        return true
    }

    #if DEBUG
    func seedDemo() {
        guard box.items.isEmpty else { return }
        let now = Date()
        box.receive(PassPayload(kind: .song, id: "demo-lantern", title: "Lantern Street", subtitle: "Morning Rooms",
                                note: "副歌那句很像我們那天", sender: "小安"), at: now.addingTimeInterval(-86_400))
        box.receive(PassPayload(kind: .station, id: "demo-coast", title: "海線音樂台", subtitle: "FM 96.3",
                                sender: "阿哲"), at: now.addingTimeInterval(-4 * 86_400))
    }
    #endif

    private func save() {
        sendToWatch()
        guard persists, let data = try? JSONEncoder().encode(box) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    /// The watch shows Ice and can play it (2026-12-20: it cannot pass).
    func sendToWatch() {
        var live = box
        live.melt()
        ClioRuntime.shared.watchSync.transport.sendIce(live)
    }
}

// MARK: - Payload ⇄ app content

@MainActor
enum ClioPassBridge {
    static func musicEntry(_ p: PassPayload) -> MusicEntry {
        let kind: MusicEntryKind = switch p.kind {
        case .album: .album
        case .playlist: .playlist
        case .artist: .artist
        default: .song
        }
        return MusicEntry(id: p.id, kind: kind, title: p.title, artist: p.subtitle,
                          artworkTemplate: p.artwork, catalogID: p.id, isLibrary: false)
    }

    static func station(_ p: PassPayload) -> RadioStation {
        RadioStation(id: p.id, name: p.title, streamURL: p.stream ?? "",
                     fmFrequency: nil, logoURL: p.artwork.flatMap(URL.init(string:)))
    }

    static func content(for p: PassPayload) -> ClioQuickplayItem.Content {
        switch p.kind {
        case .song, .album, .playlist, .artist: .music(musicEntry(p))
        case .station: .station(station(p))
        case .episode: .podcast(feed: p.feed ?? p.id, title: p.subtitle, author: "",
                                artwork: p.artwork.flatMap(URL.init(string:)))
        }
    }

    static func artworkURL(_ p: PassPayload, side: Int = 600) -> URL? {
        guard let a = p.artwork else { return nil }
        return URL(string: a.replacingOccurrences(of: "{w}", with: "\(side)").replacingOccurrences(of: "{h}", with: "\(side)"))
    }
}

// MARK: - Making a pass

@MainActor
enum ClioPassMaker {
    static let nameKey = "clioPassName"

    static var senderName: String {
        get { UserDefaults.standard.string(forKey: nameKey) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: nameKey) }
    }

    enum Failure: Error {
        case notInAppleMusic, privatePlaylist, nothingPlaying
    }

    /// The storefront, asked for once per launch.
    private static var storefrontCode: String?

    private static func storefront() async -> String? {
        if let storefrontCode { return storefrontCode }
        let code = try? await MusicDataRequest.currentCountryCode
        storefrontCode = code
        return code
    }

    /// Catalog IDs already found by searching, by kind, title and artist, so
    /// a song playing now is searched for once (prefetched as it starts).
    private static var searched: [String: String] = [:]

    /// Looks up what Now Playing would pass, so a touch and hold on the title
    /// finds the catalog ID and storefront already known.
    static func prefetchNowPlaying(runtime: ClioRuntime) async {
        _ = await nowPlayingPass(runtime: runtime)
    }

    /// A catalog ID for something in your library: the catalog ID MusicKit gave,
    /// else a catalog search for the same title and artist.
    private static func catalogID(_ entry: MusicEntry, runtime: ClioRuntime) async -> String? {
        // Demo songs are not in the catalog: a stand-in ID, and no Apple Music link (see `webLink`).
        if ClioDebug.isDemo { return "demo-" + String(ClioArtwork.hash(entry.title + entry.artist) % 1_000_000) }
        if let id = entry.catalogID, !id.isEmpty { return id }
        if !entry.isLibrary, !entry.id.isEmpty, !ImportedSongLibrary.isImportedID(entry.id) { return entry.id }
        let key = "\(entry.kind)|\(entry.title)|\(entry.artist)"
        if let id = searched[key] { return id }
        let term = [entry.title, entry.kind == .artist ? "" : entry.artist].filter { !$0.isEmpty }.joined(separator: " ")
        guard !term.isEmpty, let found = try? await runtime.accounts.current.search(term) else { return nil }
        func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        let pool: [MusicEntry] = switch entry.kind {
        case .song: found.songs
        case .album: found.albums
        case .artist: found.artists
        case .playlist: found.playlists
        }
        let match = pool.first { same($0.title, entry.title) && (entry.kind == .artist || entry.artist.isEmpty || same($0.artist, entry.artist)) }
            ?? (entry.kind == .song ? pool.first { same($0.title, entry.title) } : nil)
        let id = match.map { $0.catalogID ?? $0.id }
        if let id { searched[key] = id }
        return id
    }

    static func pass(for content: ClioQuickplayItem.Content, runtime: ClioRuntime,
                     start: Double? = nil, lyric: String? = nil) async -> Result<PassPayload, Failure> {
        let sender = senderName
        switch content {
        case .music(let entry):
            if entry.kind == .playlist, entry.isLibrary, entry.catalogID == nil {
                return .failure(.privatePlaylist)
            }
            // The storefront is asked for alongside the catalog look-up.
            async let code = storefront()
            guard let id = await catalogID(entry, runtime: runtime) else { return .failure(.notInAppleMusic) }
            let kind: PassPayload.Kind = switch entry.kind {
            case .song: .song
            case .album: .album
            case .playlist: .playlist
            case .artist: .artist
            }
            return .success(PassPayload(kind: kind, id: id, title: entry.title, subtitle: entry.artist,
                                        artwork: entry.artworkTemplate, storefront: await code,
                                        start: start, lyric: lyric, sender: sender))
        case .station(let station):
            let freq = station.fmFrequency.map { String(format: "FM %.1f", $0) } ?? ""
            return .success(PassPayload(kind: .station, id: station.id, title: station.name, subtitle: freq,
                                        artwork: station.logoURL?.absoluteString, sender: sender,
                                        stream: station.streamURL))
        case .podcast(let feed, let title, _, let artwork):
            // A show: hand over its newest episode, from the start.
            guard let sub = runtime.podcasts.library.subscription(feed),
                  let newest = sub.episodes.max(by: { ($0.published ?? .distantPast) < ($1.published ?? .distantPast) })
            else { return .failure(.nothingPlaying) }
            return .success(episodePass(newest, show: title, feed: feed, artwork: artwork, start: nil, sender: sender))
        }
    }

    static func episodePass(_ e: PodcastEpisode, show: String, feed: String, artwork: URL?,
                            start: Double?, sender: String) -> PassPayload {
        PassPayload(kind: .episode, id: e.id, title: e.title, subtitle: show,
                    artwork: (e.imageURL ?? artwork)?.absoluteString, start: start, sender: sender,
                    stream: e.enclosureURL.absoluteString, feed: feed)
    }

    /// What Now Playing shows, from where it is (a podcast keeps its second;
    /// a lyric line keeps its time and words).
    static func nowPlayingPass(runtime: ClioRuntime, lyric: TimedLyrics.Line? = nil) async -> Result<PassPayload, Failure> {
        let playback = runtime.playback
        switch playback.source {
        case .radio:
            guard let station = runtime.radio.currentStation else { return .failure(.nothingPlaying) }
            return await pass(for: .station(station), runtime: runtime)
        case .podcast:
            guard let e = playback.podcast.episode, let feed = playback.podcast.subscriptionID else { return .failure(.nothingPlaying) }
            let sub = runtime.podcasts.library.subscription(feed)
            let at = playback.podcast.nowPlaying?.elapsed
            return .success(episodePass(e, show: sub?.title ?? playback.podcast.nowPlaying?.album ?? "", feed: feed,
                                        artwork: sub?.artworkURL, start: at.map { $0.rounded(.down) }, sender: senderName))
        case .video:
            return .failure(.nothingPlaying)
        case .account, .imported:
            guard let info = playback.musicNowPlaying else { return .failure(.nothingPlaying) }
            let entry = runtime.accounts.current.systemTrackEntry().flatMap { $0.title == info.title ? $0 : nil }
                ?? MusicEntry(id: "", kind: .song, title: info.title, artist: info.artist, album: info.album, isLibrary: true)
            var result = await pass(for: .music(entry), runtime: runtime,
                                    start: lyric?.time, lyric: lyric?.text)
            if case .success(var p) = result, p.artwork == nil {
                p.artwork = info.artworkURL?.absoluteString
                result = .success(p)
            }
            return result
        }
    }
}

// MARK: - Shelf for Messages

/// Fills the Messages extension's list when ClioPod goes to the background:
/// now playing first, then Quickplay. Catalog look-ups are kept, so a song is
/// searched for once.
@MainActor
enum ClioPassShelfWriter {
    private static var found: [String: PassPayload] = [:]
    private static var running = false

    static func refresh() {
        guard !running else { return }
        running = true
        let app = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        task = app.beginBackgroundTask { app.endBackgroundTask(task) }
        Task {
            defer {
                running = false
                app.endBackgroundTask(task)
            }
            let runtime = ClioRuntime.shared
            var passes: [PassPayload] = []
            if case .success(let p) = await ClioPassMaker.nowPlayingPass(runtime: runtime) { passes.append(p) }
            let quickplay = ClioQuickplay.shared
            for item in (quickplay.pins + quickplay.history).prefix(ClioPassShelf.limit) {
                if let cached = found[item.id] {
                    passes.append(cached)
                } else if case .success(let p) = await ClioPassMaker.pass(for: item.content, runtime: runtime) {
                    found[item.id] = p
                    passes.append(p)
                }
            }
            let sender = ClioPassMaker.senderName
            var seen = Set<String>()
            let shelf = passes.compactMap { p -> PassPayload? in
                guard seen.insert(p.kind.rawValue + p.id).inserted else { return nil }
                var q = p
                q.sender = sender.isEmpty ? nil : sender
                q.sent = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
                return q
            }
            ClioPassShelf.writeShelf(shelf)
        }
    }
}

// MARK: - Playing a pass

extension ClioRuntime {
    /// Plays what someone handed you, from your own services.
    func playPass(_ p: PassPayload) async {
        switch p.kind {
        case .song where p.id == ClioSpot.byName:
            // From the watch, which knows a song by its name only.
            var song = p
            song.id = ""
            await continuePlace(ClioSpot(id: "", device: .watch, pass: song, isPlaying: false, at: Date()))
        case .song:
            play([ClioPassBridge.musicEntry(p)], startAt: 0)
            await seekSoon(p.start)
        case .album, .playlist:
            let songs = await ClioCatalog.songs(in: p)
            guard !songs.isEmpty else { toast = String(localized: "Apple Music can't play this here."); return }
            play(songs, startAt: 0)
        case .artist:
            let songs = await ClioCatalog.topSongs(artistID: p.id)
            guard !songs.isEmpty else { toast = String(localized: "Apple Music can't play this here."); return }
            openMixview = true
            play(songs, startAt: 0)
        case .station:
            guard p.stream != nil else { return }
            playRadio(ClioPassBridge.station(p))
            route = .radio
        case .episode:
            guard let stream = p.stream.flatMap(URL.init(string:)) else { return }
            let episode = PodcastEpisode(id: p.id, title: p.title, enclosureURL: stream)
            playPodcast(episode, in: p.feed ?? p.id)
            await seekSoon(p.start)
        }
    }

    func seekSoon(_ start: Double?) async {
        guard let start, start > 1 else { return }
        try? await Task.sleep(for: .seconds(1.2))
        playback.seek(to: start)
    }

    /// A ClioPod pass link or `.cliopass` file. True when it was one.
    func receivePass(from url: URL) -> Bool {
        var pass = PassPayload.from(url: url)
        if pass == nil, url.isFileURL, url.pathExtension.lowercased() == "cliopass" {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            pass = (try? Data(contentsOf: url)).flatMap(PassPayload.decode(data:))
        }
        guard let pass else { return false }
        ClioIce.shared.receive(pass)
        #if SELF_EDITION
        if let passShown {
            passShown(pass)
            return true
        }
        #endif
        showNowPlaying = false
        route = .home
        toast = pass.sender.map { String(localized: "\($0) passed you \(pass.title).") }
            ?? String(localized: "Someone passed you \(pass.title).")
        return true
    }
}

enum ClioCatalog {
    static func songs(in p: PassPayload) async -> [MusicEntry] {
        do {
            switch p.kind {
            case .album:
                var r = MusicCatalogResourceRequest<Album>(matching: \.id, equalTo: MusicItemID(p.id))
                r.properties = [.tracks]
                guard let album = try await r.response().items.first else { return [] }
                return (album.tracks ?? []).compactMap { track in
                    guard case .song(let s) = track else { return nil }
                    return entry(s)
                }
            case .playlist:
                var r = MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(p.id))
                r.properties = [.tracks]
                guard let list = try await r.response().items.first else { return [] }
                return (list.tracks ?? []).compactMap { track in
                    guard case .song(let s) = track else { return nil }
                    return entry(s)
                }
            default:
                return []
            }
        } catch {
            return []
        }
    }

    static func topSongs(artistID: String) async -> [MusicEntry] {
        var r = MusicCatalogResourceRequest<Artist>(matching: \.id, equalTo: MusicItemID(artistID))
        r.properties = [.topSongs]
        guard let artist = try? await r.response().items.first else { return [] }
        return (artist.topSongs ?? []).map(entry)
    }

    private static func entry(_ s: Song) -> MusicEntry {
        MusicEntry(id: s.id.rawValue, kind: .song, title: s.title, artist: s.artistName,
                   album: s.albumTitle ?? "", durationMs: s.duration.map { Int($0 * 1000) },
                   artworkTemplate: s.artwork?.url(width: 1000, height: 1000)?.absoluteString
                       .replacingOccurrences(of: "1000x1000", with: "{w}x{h}"),
                   catalogID: s.id.rawValue, isLibrary: false)
    }
}

// MARK: - Composer

/// One pass being written: the sheet's model.
struct ClioPassDraft: Identifiable {
    let id = UUID()
    var pass: PassPayload
}

@MainActor
@Observable
final class ClioPassComposer {
    static let shared = ClioPassComposer()
    var draft: ClioPassDraft?
    var busy = false

    // Timing from the press to the sheet, for Instruments (os_signpost
    // "Pass") and the log (F4, 2026-12-21).
    private static let log = Logger(subsystem: "me.aaronlau.ClioPod", category: "pass")
    private static let signposter = OSSignposter(logger: log)
    @ObservationIgnored private var pressedAt: ContinuousClock.Instant?
    @ObservationIgnored private var interval: OSSignpostIntervalState?

    private func mark(_ step: StaticString) {
        guard let pressedAt else { return }
        let d = ContinuousClock.now - pressedAt
        let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        Self.signposter.emitEvent(step)
        Self.log.info("pass \(step, privacy: .public) +\(Int(ms.rounded()), privacy: .public) ms")
    }

    private func pressed() {
        pressedAt = .now
        interval = Self.signposter.beginInterval("Pass")
        Self.log.info("pass pressed")
    }

    /// The sheet is on screen: the end of the timing.
    func sheetAppeared() {
        mark("sheet")
        if let interval { Self.signposter.endInterval("Pass", interval) }
        interval = nil
        pressedAt = nil
    }

    func compose(_ content: ClioQuickplayItem.Content) {
        Task { await present(ClioPassMaker.pass(for: content, runtime: .shared)) }
    }

    func composeNowPlaying(lyric: TimedLyrics.Line? = nil) {
        pressed()
        // Felt and seen at once; the look-up may still take a moment.
        ClioHaptics.tap()
        busy = true
        mark("feedback")
        Task { await present(ClioPassMaker.nowPlayingPass(runtime: .shared, lyric: lyric)) }
    }

    private func present(_ result: Result<PassPayload, ClioPassMaker.Failure>) async {
        busy = false
        switch result {
        case .success(let pass):
            if pressedAt == nil { ClioHaptics.tap() }
            mark("ready")
            draft = ClioPassDraft(pass: pass)
        case .failure(.privatePlaylist):
            ClioRuntime.shared.toast = String(localized: "Only playlists that are on Apple Music can be passed.")
        case .failure(.notInAppleMusic):
            ClioRuntime.shared.toast = String(localized: "Couldn't find this on Apple Music, so it can't be passed.")
        case .failure(.nothingPlaying):
            ClioRuntime.shared.toast = String(localized: "Nothing to pass.")
        }
        if draft == nil {
            if let interval { Self.signposter.endInterval("Pass", interval) }
            interval = nil
            pressedAt = nil
        }
    }
}

enum ClioHaptics {
    @MainActor static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}

/// "Pass", for the context menu of anything that can be passed.
struct ClioPassMenuItem: View {
    let content: ClioQuickplayItem.Content

    var body: some View {
        Button(String(localized: "Pass"), systemImage: "hand.point.up.left") {
            ClioPassComposer.shared.compose(content)
        }
    }
}

/// The sheet: the card as it will be sent, a line to add, who it is from.
struct ClioPassSheet: View {
    let draft: ClioPassDraft
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var name = ClioPassMaker.senderName
    @State private var artwork: UIImage?
    @FocusState private var focused: Bool

    private var pass: PassPayload {
        var p = draft.pass
        let n = String(note.prefix(PassPayload.noteLimit)).trimmingCharacters(in: .whitespacesAndNewlines)
        p.note = n.isEmpty ? nil : n
        let s = name.trimmingCharacters(in: .whitespacesAndNewlines)
        p.sender = s.isEmpty ? nil : String(s.prefix(40))
        return p
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ClioPassCard(pass: pass, artwork: artwork)
                        .aspectRatio(ClioPassCard.aspect, contentMode: .fit)
                        .clipShape(ConcentricRectangle(corners: .concentric, isUniform: true))
                        .accessibilityElement(children: .combine)
                    VStack(alignment: .leading, spacing: 8) {
                        TextField(String(localized: "Add a line (optional)"), text: $note, axis: .vertical)
                            .lineLimit(1...3)
                            .focused($focused)
                            .onChange(of: note) { _, v in
                                if v.count > PassPayload.noteLimit { note = String(v.prefix(PassPayload.noteLimit)) }
                            }
                        Divider()
                        TextField(String(localized: "Your name"), text: $name)
                            .textContentType(.givenName)
                        Text("Your name is printed on this card only. It goes to no server.")
                            .font(ClioType.note13())
                            .foregroundStyle(.secondary)
                    }
                    .font(ClioType.body17())
                }
                .padding(ClioLayout.margin)
            }
            .navigationTitle(String(localized: "Pass"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Pass to…")) { share() }
                        .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.large])
        .onAppear { ClioPassComposer.shared.sheetAppeared() }
        .task {
            guard let url = ClioPassBridge.artworkURL(draft.pass) else { return }
            if let (data, _) = try? await URLSession.shared.data(from: url) { artwork = UIImage(data: data) }
        }
    }

    static func webLink(_ p: PassPayload) -> URL? {
        p.id.hasPrefix("demo-") ? nil : p.webURL
    }

    private func share() {
        let p = pass
        if !name.isEmpty { ClioPassMaker.senderName = name }
        var items: [Any] = []
        let image = ClioPassCard.render(p, artwork: artwork)
        if let image { items.append(image) }
        if let web = Self.webLink(p) { items.append(web) }
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(ClioPassCard.fileName(p)).appendingPathExtension("cliopass")
        if (try? p.fileData().write(to: file, options: .atomic)) != nil {
            items.append(ClioPassShareItem(file: file, title: p.title, card: image))
        }
        let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, completed, _, _ in
            guard completed else { return }
            dismiss()
            // Passed to ClioPod itself (its share extension queues the file):
            // take it now rather than at the next return to the front.
            Task {
                try? await Task.sleep(for: .milliseconds(400))
                await ClioRuntime.shared.drainShared()
            }
        }
        ClioShareSheet.present(sheet)
    }
}

/// The pass file, with the card as the share sheet's preview.
final class ClioPassShareItem: NSObject, UIActivityItemSource {
    let file: URL
    let title: String
    let card: UIImage?

    init(file: URL, title: String, card: UIImage?) {
        self.file = file
        self.title = title
        self.card = card
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { file }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? { file }

    func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
        let meta = LPLinkMetadata()
        meta.title = title
        meta.originalURL = file
        if let card {
            meta.imageProvider = NSItemProvider(object: card)
            meta.iconProvider = NSItemProvider(object: card)
        }
        return meta
    }
}

enum ClioShareSheet {
    @MainActor static func present(_ controller: UIViewController) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              var top = scene.keyWindow?.rootViewController else { return }
        while let next = top.presentedViewController { top = next }
        controller.popoverPresentationController?.sourceView = top.view
        top.present(controller, animated: true)
    }
}

// MARK: - Ice in Quickplay

/// A tile of ice: the item frosted over, with what is left of its seven days
/// as a line that shortens.
struct ClioIceTile: View {
    @Bindable var runtime: ClioRuntime
    let ice: IceBox.Ice
    let side: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let now = Date()
        Button {
            guard !ClioQuickplay.shared.pulling else { return }
            Task { await runtime.playPass(ice.pass) }
        } label: {
            ZStack(alignment: .bottom) {
                cover
                    .frame(width: side, height: side)
                    .overlay {
                        RoundedRectangle(cornerRadius: ClioLayout.coverSmallRadius, style: .continuous)
                            .fill(.white.opacity(0.18))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: ClioLayout.coverSmallRadius, style: .continuous)
                            .strokeBorder(.white.opacity(0.55), lineWidth: 1)
                    }
                Capsule()
                    .fill(.white.opacity(0.25))
                    .frame(height: 3)
                    .overlay(alignment: .leading) {
                        Capsule().fill(.white)
                            .frame(width: (side - 12) * ice.remaining(now: now), height: 3)
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 5)
            }
            .frame(width: side, height: side)
            .contentShape(.rect)
        }
        .buttonStyle(ClioPressFade())
        .contextMenu {
            Button(String(localized: "Keep"), systemImage: "pin") {
                withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) {
                    if !ClioIce.shared.keep(ice) {
                        runtime.toast = String(localized: "QuickPlay is full. Unpin something first.")
                    }
                }
            }
            Button(String(localized: "Let It Melt"), systemImage: "drop", role: .destructive) {
                withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { ClioIce.shared.remove(ice) }
            }
        } preview: {
            ClioPassCard(pass: ice.pass, artwork: nil)
                .frame(width: 270, height: 337.5)
        }
        .accessibilityLabel(Text(label(now)))
        .accessibilityHint(Text(String(localized: "Plays it. Touch and hold to keep it.")))
    }

    @ViewBuilder private var cover: some View {
        if let url = ClioPassBridge.artworkURL(ice.pass, side: 200) {
            ClioURLCover(url: url, seed: ice.pass.key, logo: ice.pass.kind == .station)
        } else {
            ClioCoverView(seed: ice.pass.key)
        }
    }

    private func label(_ now: Date) -> String {
        let days = ice.daysLeft(now: now)
        return ice.pass.sender.map { String(localized: "\(ice.pass.title), from \($0). Melts in \(days) days.") }
            ?? String(localized: "\(ice.pass.title), passed to you. Melts in \(days) days.")
    }
}
