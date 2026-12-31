import NanoOnWatchCore
import SwiftUI

// Going on where another device stopped. iPhone, iPad, iPhone Duo and Apple
// Watch each play on their own; the place of the last one is offered at the
// front of QuickPlay, and nothing happens until it is touched.

extension ClioRuntime {
    func startPlaces() {
        let shelf = ClioPlaceShelf.shared
        podcasts.onProgress = { feed, episode, state in
            shelf.note(feed: feed, episode: episode, position: state.resumePosition, played: state == .played)
        }
        shelf.onMarks = { [weak self] in self?.take($0) }
        shelf.playsNow = { [weak self] in self?.playback.nowPlaying?.isPlaying == true }
        shelf.start()
        let playback = self.playback
        // Once for each song, pause and seek, and once a minute between.
        struct Beat: Equatable { var title: String?; var artist: String?; var playing: Bool; var minute: Int }
        Task { [weak self] in
            let beats = Observations {
                let info = playback.nowPlaying
                return Beat(title: info?.title, artist: info?.artist, playing: info?.isPlaying ?? false,
                            minute: Int((info?.elapsed ?? 0) / 60))
            }
            var last: Beat?
            for await beat in beats where beat != last {
                last = beat
                // The queue arrives a moment after its first song.
                try? await Task.sleep(for: .seconds(1))
                self?.publishPlace()
            }
        }
    }

    func publishPlace() {
        // A song left paused from earlier is not news about this device.
        if playback.nowPlaying?.isPlaying == true { hasPlayedHere = true }
        guard hasPlayedHere, let place = placeHere() else { return }
        ClioPlaceShelf.shared.publish(place)
    }

    private func placeHere() -> ClioSpot? {
        guard let info = playback.nowPlaying else { return nil }
        let elapsed = playback.elapsedForDisplay(at: .now).rounded(.down)
        var pass: PassPayload
        var next: [ClioSpot.Track] = []
        switch playback.source {
        case .video: return nil
        case .radio:
            guard let station = radio.currentStation, station.streamURL.hasPrefix("http") else { return nil }
            pass = PassPayload(kind: .station, id: station.id, title: station.name,
                               artwork: station.logoURL?.absoluteString, stream: station.streamURL)
        case .podcast:
            guard let e = playback.podcast.episode, let feed = playback.podcast.subscriptionID else { return nil }
            let sub = podcasts.library.subscription(feed)
            pass = ClioPassMaker.episodePass(e, show: sub?.title ?? info.album, feed: feed,
                                             artwork: sub?.artworkURL, start: elapsed, sender: "")
        case .account, .imported:
            let entry = accounts.current.systemTrackEntry().flatMap { $0.title == info.title ? $0 : nil }
                ?? playback.currentSong.flatMap { $0.title == info.title ? $0 : nil }
            pass = PassPayload(kind: .song, id: entry.flatMap(Self.catalogID) ?? "", title: info.title,
                               subtitle: info.artist,
                               artwork: entry?.artworkTemplate ?? info.artworkURL.flatMap { $0.scheme == "https" ? $0.absoluteString : nil },
                               start: elapsed)
            next = playback.upNext(limit: ClioSpot.queueLimit).map {
                ClioSpot.Track(title: $0.title, artist: $0.artist, catalogID: Self.catalogID($0),
                                duration: $0.durationMs.map { Double($0) / 1000 })
            }
        }
        pass.sender = nil
        return ClioSpot(id: ClioPlaceShelf.deviceID, device: ClioPlaceShelf.device, pass: pass,
                         duration: playback.source == .radio || info.duration <= 0 ? nil : info.duration,
                         isPlaying: info.isPlaying, at: Date(), next: next)
    }

    /// Library IDs differ from device to device; catalog IDs are all digits.
    private static func catalogID(_ entry: MusicEntry) -> String? {
        [entry.catalogID, entry.id].compactMap { $0 }.first { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// Plays on from where the other device was.
    func continuePlace(_ place: ClioSpot) async {
        let pass = place.pass
        switch pass.kind {
        case .station, .album, .playlist, .artist:
            await playPass(pass)
        case .episode:
            guard let feed = pass.feed, let sub = podcasts.library.subscription(feed),
                  let episode = sub.episodes.first(where: { $0.id == pass.id }) else {
                await playPass(pass)
                return
            }
            podcasts.take(position: pass.start ?? 0, played: false, episode: episode.id, in: feed)
            playPodcast(episode, in: feed)
        case .song:
            let first = ClioSpot.Track(title: pass.title, artist: pass.subtitle, catalogID: pass.id.isEmpty ? nil : pass.id,
                                        duration: place.duration)
            var entries = await entries(for: [first] + place.next)
            // The song itself must be found; the rest may have gaps.
            if entries.first?.title != first.title {
                guard let found = try? await accounts.current.search([first.title, first.artist].joined(separator: " ")).songs
                    .first(where: { Self.same($0.title, first.title) && (first.artist.isEmpty || Self.same($0.artist, first.artist)) }) else {
                    toast = String(localized: "\(pass.title) isn't in your library on this device.")
                    return
                }
                entries.insert(found, at: 0)
            }
            play(entries, startAt: 0)
            await seekSoon(pass.start)
        }
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
    }

    /// The songs as this device knows them: from the library, else from the
    /// catalog by number. A song neither has is left out.
    private func entries(for tracks: [ClioSpot.Track]) async -> [MusicEntry] {
        func key(_ title: String, _ artist: String) -> String {
            (title + "\u{1f}" + artist).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        }
        let songs = await allSongs()
        let library = Dictionary(songs.map { (key($0.title, $0.artist), $0) }, uniquingKeysWith: { a, _ in a })
        return tracks.compactMap { t in
            if let own = library[key(t.title, t.artist)] { return own }
            guard let id = t.catalogID else { return nil }
            return MusicEntry(id: id, kind: .song, title: t.title, artist: t.artist,
                              durationMs: t.duration.map { Int($0 * 1000) }, isLibrary: false)
        }
    }

    /// Episodes heard on another device: the newest position counts here too,
    /// except for the one in Now Playing.
    func take(_ marks: [ClioEpisodeMark]) {
        for mark in marks where playback.podcast.episode?.id != mark.episode || playback.nowPlaying?.isPlaying != true {
            guard let sub = podcasts.library.subscriptions.first(where: { $0.id == mark.feed })
                ?? URL(string: mark.feed).flatMap({ url in podcasts.library.subscriptions.first { PodcastLibrary.same($0.feedURL, url) } })
            else { continue }
            podcasts.take(position: mark.position, played: mark.played, episode: mark.episode, in: sub.id)
        }
    }
}

/// The place another device left, first in QuickPlay: its cover, and the
/// device it comes from.
struct ClioPlaceTile: View {
    let runtime: ClioRuntime
    let place: ClioSpot
    let side: CGFloat

    private var seed: String { ClioArtwork.seed(title: place.pass.title, artist: place.pass.subtitle) }

    private var symbol: String {
        switch place.device {
        case .iPhone: "iphone"
        case .iPad: "ipad"
        case .watch: "applewatch"
        }
    }

    var body: some View {
        Button {
            guard !ClioQuickplay.shared.pulling else { return }
            Task { await runtime.continuePlace(place) }
        } label: {
            Group {
                if let url = place.pass.artwork.flatMap({ URL(string: $0.replacingOccurrences(of: "{w}", with: "192")
                    .replacingOccurrences(of: "{h}", with: "192")) }) {
                    ClioURLCover(url: url, seed: seed)
                } else {
                    ClioCoverView(seed: seed)
                }
            }
            .frame(width: side, height: side)
            .overlay {
                LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom)
            }
            .overlay(alignment: .bottomLeading) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(6)
            }
            .clipShape(.rect(cornerRadius: ClioLayout.coverSmallRadius, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(ClioPressFade())
        .accessibilityLabel(Text(verbatim: [String(localized: "Continue"), place.pass.title, place.pass.subtitle,
                                            ClioPlaceText.detail(place)].filter { !$0.isEmpty }.joined(separator: ", ")))
        .accessibilityIdentifier("clio.continue")
    }
}
