#if !os(tvOS)
import CoreSpotlight
#endif
import NanoOnWatchCore
import SwiftUI

// Moments (此刻), after "Save This Moment" in AI System 6's Soundscape
// (2026-12-20 decisions J3–J6): "save this moment" on Now Playing, or the
// bookmark on the watch, keeps the song or episode at that second with the
// line being sung and the light it was heard in. The light is named on
// Soundscape's sensory field ("Ice Lake, Sunday night"). Moments wait in
// Quickplay after Ice and do not melt; one line of your own can be added later.

@MainActor
@Observable
final class ClioMoments {
    static let shared = ClioMoments()

    private(set) var box = MomentBox()
    private static let key = "clioMoments.v1"
    /// Demo runs never write to the real store.
    private let persists = !ClioDebug.isDemo

    private init() {
        guard persists, let data = UserDefaults.standard.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode(MomentBox.self, from: data) else { return }
        box = saved
        ClioMomentShelf.save(saved.moments)
    }

    var moments: [ClioMoment] { box.moments }

    func add(_ moment: ClioMoment) {
        box.add(moment)
        save()
        ClioMomentSpotlight.index(moment)
    }

    func remove(_ moment: ClioMoment) {
        box.remove(id: moment.id)
        save()
        ClioMomentSpotlight.remove(id: moment.id)
    }

    func setSentence(_ sentence: String, for moment: ClioMoment) {
        box.setSentence(sentence, id: moment.id)
        save()
    }

    #if DEBUG
    func seedDemo(_ moments: [ClioMoment]) {
        guard box.moments.isEmpty else { return }
        box = MomentBox(moments: moments)
        ClioMomentShelf.save(box.moments)
    }
    #endif

    private func save() {
        guard persists, let data = try? JSONEncoder().encode(box) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
        ClioMomentShelf.save(box.moments)
    }
}

// MARK: - Names

enum ClioMomentText {
    /// English names of the field's cells; the catalog carries the translations.
    private static let names: [String: String] = [
        "deep_sea": "Deep Sea", "ink_blue": "Ink Blue", "graphite": "Graphite", "type_metal": "Type Metal",
        "pulse": "Pulse", "ochre": "Ochre", "ember": "Ember",
        "indigo": "Indigo", "whetstone": "Whetstone", "night_sail": "Night Sail", "charcoal": "Charcoal",
        "sealing_wax": "Sealing Wax", "brass": "Brass", "rust": "Rust",
        "ice_lake": "Ice Lake", "celadon": "Celadon", "glass": "Glass", "inkstone": "Inkstone",
        "kraft": "Kraft", "resin": "Resin", "amber": "Amber",
        "steel": "Steel", "slate": "Slate", "lead": "Lead", "standard": "Standard",
        "hemp": "Hemp", "leather": "Leather", "honey": "Honey",
        "snow_blue": "Snow Blue", "washed_blue": "Washed Blue", "thin_smoke": "Thin Smoke", "linen": "Linen",
        "bone": "Bone", "warm_wood": "Warm Wood", "hay": "Hay",
        "thin_ice": "Thin Ice", "cold_mist": "Cold Mist", "moonlight": "Moonlight", "xuan_paper": "Xuan Paper",
        "oat": "Oat", "sunlight": "Sunlight", "dusk": "Dusk",
        "frost": "Frost", "breath": "Breath", "mica": "Mica", "chalk": "Chalk",
        "eggshell": "Eggshell", "fine_sand": "Fine Sand", "almond": "Almond",
    ]

    static func cellName(_ cell: ClioField.Cell) -> String {
        let english = names[cell.key] ?? cell.key
        return String(localized: String.LocalizationValue(english))
    }

    static func dayPart(_ part: ClioDayPart) -> String {
        switch part {
        case .earlyMorning: String(localized: "early morning")
        case .morning: String(localized: "morning")
        case .midday: String(localized: "midday")
        case .afternoon: String(localized: "afternoon")
        case .evening: String(localized: "evening")
        case .night: String(localized: "night")
        case .lateNight: String(localized: "late night")
        }
    }

    /// "Ice Lake, Winter Solstice night" / 「冰湖，冬至夜」 on a solar term,
    /// otherwise "Ice Lake, Sunday night" / 「冰湖，週日夜」.
    static func name(_ moment: ClioMoment) -> String {
        let cjk = Locale.current.language.languageCode == .chinese
        let dayLabel: String
        if let term = ClioSolarTerm.term(on: moment.created) {
            dayLabel = term.localizedName(locale: .current)
        } else {
            dayLabel = moment.created.formatted(.dateTime.weekday(cjk ? .abbreviated : .wide))
        }
        let part = dayPart(moment.dayPart())
        return String(localized: "\(cellName(moment.cell)), \(dayLabel) \(part)",
                      comment: "A saved moment: the light's name, then the solar term or weekday and part of the day.")
    }

    /// The line being sung, or what played.
    static func detail(_ moment: ClioMoment) -> String {
        moment.pass.lyric ?? moment.pass.title
    }
}

// MARK: - Saving and playing

extension ClioRuntime {
    /// Now Playing can be kept as a moment when it has a position: a song or an episode.
    var canSaveMoment: Bool {
        #if PUBLIC_EDITION
        false
        #else
        guard playback.nowPlaying != nil else { return false }
        switch playback.source {
        case .account, .imported, .podcast: return true
        case .radio, .video: return false
        }
        #endif
    }

    /// Keeps what plays now. Returns the moment, or nil when nothing can be kept.
    @discardableResult
    func saveMoment(lyrics given: TimedLyrics? = nil) async -> ClioMoment? {
        guard canSaveMoment, let info = playback.nowPlaying else { return nil }
        let elapsed = playback.elapsedForDisplay(at: .now)
        let light = ClioLightStore.load().flatMap { ClioLightPalette(hexStops: $0.stops) }
            ?? ClioLightName.dawn.palette
        let moment: ClioMoment
        switch playback.source {
        case .podcast:
            #if os(iOS)
            guard let e = playback.podcast.episode, let feed = playback.podcast.subscriptionID else { return nil }
            let sub = podcasts.library.subscription(feed)
            let pass = ClioPassMaker.episodePass(e, show: sub?.title ?? info.album, feed: feed,
                                                 artwork: sub?.artworkURL, start: elapsed.rounded(.down), sender: "")
            moment = ClioMoment(pass: pass, light: light)
            #else
            return nil
            #endif
        default:
            #if os(iOS)
            let lyrics = given ?? watchSync.remote.lyricsProvider?(info)
            #else
            let lyrics = given
            #endif
            let at = ClioMomentStart.start(elapsed: elapsed, lyrics: lyrics)
            let entry = playback.currentSong.flatMap { $0.title == info.title ? $0 : nil }
                ?? accounts.current.systemTrackEntry().flatMap { $0.title == info.title ? $0 : nil }
            let pass = PassPayload(kind: .song, id: entry?.id ?? info.title, title: info.title, subtitle: info.artist,
                                   artwork: entry?.artworkTemplate ?? info.artworkURL?.absoluteString,
                                   start: at.start, lyric: at.lyric)
            moment = ClioMoment(pass: pass, entry: entry, light: light)
        }
        ClioMoments.shared.add(moment)
        return moment
    }

    /// The watch asked: nil keeps what the iPhone plays; a request keeps what
    /// the watch played by itself, found again in the iPhone's library.
    func saveMoment(fromWatch request: WatchMomentRequest?) async {
        let saved: ClioMoment?
        if let request {
            let entry = await librarySong(title: request.title, artist: request.artist)
            let start: Double = {
                if let t = request.lyricTime, request.elapsed - t <= 15 { return max(0, t) }
                return request.elapsed
            }().rounded(.down)
            let seed = ClioArtwork.seed(title: request.title, artist: request.artist, album: request.album)
            let pass = PassPayload(kind: .song, id: entry?.id ?? request.title, title: request.title,
                                   subtitle: request.artist, artwork: entry?.artworkTemplate,
                                   start: start, lyric: request.lyric)
            let moment = ClioMoment(pass: pass, entry: entry,
                                    light: ClioLightSampler.palette(seed: seed, cacheKey: seed))
            ClioMoments.shared.add(moment)
            saved = moment
        } else {
            saved = await saveMoment()
        }
        if let saved {
            toast = String(localized: "Saved from your watch: \(ClioMomentText.name(saved)).")
        }
    }

    /// Back to that second, with that line.
    func playMoment(_ moment: ClioMoment) async {
        guard moment.pass.kind == .song else {
            #if os(iOS)
            await playPass(moment.pass)
            #endif
            return
        }
        var entry = moment.entry
        if entry == nil || entry?.id.isEmpty == true {
            entry = await librarySong(title: moment.pass.title, artist: moment.pass.subtitle)
        }
        guard let entry else {
            toast = String(localized: "\(moment.pass.title) isn't in your library anymore.")
            return
        }
        play([entry], startAt: 0)
        if let start = moment.pass.start, start > 1 {
            try? await Task.sleep(for: .seconds(1.2))
            playback.seek(to: start)
        }
    }

    private func librarySong(title: String, artist: String) async -> MusicEntry? {
        guard let songs = try? await accounts.current.library(.song) else { return nil }
        func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        return songs.first { same($0.title, title) && (artist.isEmpty || same($0.artist, artist)) }
            ?? songs.first { same($0.title, title) }
    }
}

// MARK: - Quickplay tile

/// A moment in Quickplay: its own light, the cover, and the light's name.
struct ClioMomentTile: View {
    @Bindable var runtime: ClioRuntime
    let moment: ClioMoment
    let side: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            guard !ClioQuickplay.shared.pulling else { return }
            Task { await runtime.playMoment(moment) }
        } label: {
            ZStack(alignment: .bottomLeading) {
                ClioMomentLight(moment: moment)
                cover
                    .frame(width: side * 0.5, height: side * 0.5)
                    .clipShape(.rect(cornerRadius: 6, style: .continuous))
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Text(ClioMomentText.cellName(moment.cell))
                    .font(ClioType.note13())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 5)
            }
            .frame(width: side, height: side)
            .clipShape(.rect(cornerRadius: ClioLayout.coverSmallRadius, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(ClioPressFade())
        .contextMenu {
            Button(String(localized: "Write a Line"), systemImage: "pencil") {
                runtime.front.line = moment.sentence ?? ""
                runtime.front.moment = moment
            }
            Button(String(localized: "Delete"), systemImage: "trash", role: .destructive) {
                withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { ClioMoments.shared.remove(moment) }
            }
        } preview: {
            ClioMomentCard(moment: moment)
                .frame(width: 280, height: 220)
        }
        .accessibilityLabel(Text([ClioMomentText.name(moment), ClioMomentText.detail(moment), moment.sentence ?? ""]
            .filter { !$0.isEmpty }.joined(separator: ", ")))
        .accessibilityHint(Text(String(localized: "Plays from that moment. Touch and hold to write a line or delete it.")))
    }

    @ViewBuilder private var cover: some View {
        if let url = ClioPassBridge.artworkURL(moment.pass, side: 120) {
            ClioURLCover(url: url, seed: moment.pass.title, cornerRadius: 6)
        } else {
            ClioCoverView(seed: ClioArtwork.seed(title: moment.pass.title, artist: moment.pass.subtitle))
        }
    }
}

/// Indexes saved moments in Spotlight so searching a cell name or solar term finds them.
@MainActor
enum ClioMomentSpotlight {
    static let domain = "me.aaronlau.ClioPod.moments"

    static func index(_ moment: ClioMoment) {
        #if !os(tvOS)
        guard !ClioDebug.isDemo else { return }
        let attrs = CSSearchableItemAttributeSet(contentType: .text)
        attrs.title = ClioMomentText.name(moment)
        attrs.contentDescription = [moment.pass.lyric, moment.pass.title, moment.pass.subtitle, moment.sentence]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "  ")
        let item = CSSearchableItem(uniqueIdentifier: moment.id, domainIdentifier: domain, attributeSet: attrs)
        CSSearchableIndex.default().indexSearchableItems([item]) { _ in }
        #endif
    }

    static func remove(id: String) {
        #if !os(tvOS)
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [id]) { _ in }
        #endif
    }
}

/// The moment's own light, top to bottom.
struct ClioMomentLight: View {
    let moment: ClioMoment

    var body: some View {
        let stops = (moment.palette ?? ClioLightName.dawn.palette).stops
        LinearGradient(stops: zip(stops, ClioLightPalette.stopPositions).map {
            .init(color: Color(red: $0.red, green: $0.green, blue: $0.blue), location: $1)
        }, startPoint: .top, endPoint: .bottom)
    }
}

/// Touch and hold a moment: its name, what played, the line and your own line.
struct ClioMomentCard: View {
    let moment: ClioMoment

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            ClioMomentLight(moment: moment)
            VStack(alignment: .leading, spacing: 6) {
                Text(ClioMomentText.name(moment))
                    .font(ClioType.note13())
                    .foregroundStyle(.white.opacity(0.75))
                if let lyric = moment.pass.lyric {
                    Text(lyric)
                        .font(ClioType.row22(lyric))
                        .foregroundStyle(.white)
                        .lineLimit(3)
                }
                Text([moment.pass.title, moment.pass.subtitle].filter { !$0.isEmpty }.joined(separator: ", "))
                    .font(ClioType.secondary15())
                    .foregroundStyle(.white.opacity(moment.pass.lyric == nil ? 1 : 0.75))
                    .lineLimit(2)
                if let sentence = moment.sentence {
                    Text(sentence)
                        .font(ClioType.secondary15(sentence))
                        .italic()
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .padding(.top, 4)
                }
            }
            .padding(16)
        }
    }
}
