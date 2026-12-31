import MusicKit
import NanoOnWatchCore
import os
import SwiftUI
import Translation
#if canImport(UIKit)
import UIKit
#endif

/// MusicKit metadata displayed on the Booklet colophon page (only fields with values).
struct ClioBookletColophon: Equatable {
    var releaseDate: Date? = nil
    var recordLabelName: String? = nil
    var copyright: String? = nil
    var upc: String? = nil
    var audioVariants: [String] = []

    var isEmpty: Bool {
        releaseDate == nil
            && (recordLabelName?.isEmpty ?? true)
            && (copyright?.isEmpty ?? true)
            && (upc?.isEmpty ?? true)
            && audioVariants.isEmpty
    }
}

/// A continuous lyrics reader, or paged works and credits for classical albums.
/// Paper and ink come strictly from the cover artwork's `backgroundColor` and
/// `primaryTextColor` — no gold, leather, paper textures, or cover overlays.
struct ClioBookletView: View {
    let albumTitle: String
    let artistName: String
    let songs: [MusicEntry]
    let lyricsBySongID: [String: String]
    let colophon: ClioBookletColophon
    var catalogAlbumID: String? = nil
    var initialPageID: Int = 0
    /// The song playing now, marked in a classical album's contents.
    var currentSongID: String? = nil
    let paperColor: Color
    let inkColor: Color
    let inkUIColor: ClioPlatformColor
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentPageID: Int? = 0
    @State private var loadedColophon: ClioBookletColophon? = nil

    private var effectiveColophon: ClioBookletColophon {
        loadedColophon ?? colophon
    }

    private var isCJK: Bool {
        let sample = ([albumTitle, artistName] + songs.map(\.title) + Array(lyricsBySongID.values.prefix(2)))
            .joined(separator: "\n")
        return ClioLyricsLanguage.isVerticalPreferred(sample)
    }

    /// Every string the Booklet draws in its Ming font.
    private var bookletText: String {
        ([albumTitle, artistName] + songs.map(\.title) + Array(lyricsBySongID.values)).joined(separator: "\n")
    }

    /// A classical album's movements, grouped under their works. Nil for an
    /// album with no work of two or more movements.
    private var classicalSections: [ClassicalSection<MusicEntry>]? {
        let sections = ClassicalGrouping.sections(songs, info: { $0.classicalInfo })
        return sections.contains { $0.info != nil } ? sections : nil
    }

    private var lyricsStore: ClioLyricsStore { ClioLyricsStore.shared }

    @State private var expansion: [String: Bool] = [:]

    var body: some View {
        NavigationStack {
            ZStack {
                paperColor.ignoresSafeArea()

                GeometryReader { geo in
                    if geo.size.width > geo.size.height && geo.size.width >= 600 {
                        spread(width: geo.size.width)
                    } else if classicalSections != nil {
                        classicalBooklet
                    } else {
                        lyricsReader
                    }
                }
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            #endif
            .clioGrabber(top: 10, color: inkColor) { dismiss() }
            .foregroundStyle(inkColor)
            // Redraw every page when the full Booklet fonts arrive.
            .id(ClioBookletFontPack.shared.revision)
            .task(id: bookletText) {
                await ClioBookletFontPack.shared.ensureCoverage(for: bookletText)
            }
            .task {
                if initialPageID != 0 { currentPageID = initialPageID }
                guard loadedColophon == nil else { return }
                let fetched = await ClioBookletColophonLoader.load(
                    albumID: catalogAlbumID,
                    albumTitle: albumTitle,
                    artistName: artistName,
                    seed: colophon
                )
                if !fetched.isEmpty { loadedColophon = fetched }
            }
        }
    }

    // MARK: - Reader

    /// Two facing pages, for landscape and iPad: the album on the left, its
    /// tracks (or works and movements) on the right.
    private func spread(width: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    readerHeader
                        .padding(.bottom, 4)
                    editorialNotes
                    if !effectiveColophon.isEmpty {
                        colophonRows
                            .padding(.top, 12)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        Text(verbatim: "ClioPod \(ClioSettingsView.version) (\(ClioSettingsView.build))")
                            .font(ClioBookletFont.swiftUIFont(size: 16, bold: true))
                            .foregroundStyle(inkColor.opacity(0.68))
                        clioColophonRows
                    }
                    .padding(.top, 28)
                }
                .padding(.horizontal, 28)
                .padding(.top, 36)
                .padding(.bottom, 32)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            .frame(width: min(400, max(260, width * 0.42)))

            Rectangle()
                .fill(inkColor.opacity(0.12))
                .frame(width: 1)
                .padding(.vertical, 24)

            ScrollViewReader { proxy in
                ScrollView {
                    Group {
                        if let sections = classicalSections {
                            VStack(alignment: .leading, spacing: 0) { classicalContents(sections) }
                        } else {
                            LazyVStack(alignment: .leading, spacing: 14) {
                                ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                                    songRow(index: index, song: song)
                                        .padding(.top, index == 0 ? 0 : 18)
                                        .id(song.id)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 36)
                    .padding(.bottom, 32)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollIndicators(.hidden)
                .task(id: songs.map(\.id)) { await showCurrentSong(proxy) }
            }
            .frame(maxWidth: .infinity)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private var editorialNotes: some View {
        ClioEditorialNotesSection(
            kind: .album(id: catalogAlbumID, title: albumTitle, artist: artistName),
            inkColor: inkColor
        )
    }

    /// Opens at the song playing now, unless it is the first one.
    private func showCurrentSong(_ proxy: ScrollViewProxy) async {
        guard let currentSongID, songs.first?.id != currentSongID else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        proxy.scrollTo(currentSongID, anchor: .top)
    }

    private var lyricsReader: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    readerHeader
                        .padding(.bottom, 8)
                    editorialNotes
                        .padding(.bottom, 8)
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        songRow(index: index, song: song)
                            .padding(.top, 20)
                            .id(song.id)
                    }
                    if !effectiveColophon.isEmpty { colophonPage }
                    clioColophonPage
                }
                .padding(.horizontal, 28)
                .padding(.top, 44)
                .padding(.bottom, 32)
                .clioReadableMeasure(maxWidth: 640, alignment: .center)
            }
            .scrollIndicators(.hidden)
            .environment(\.layoutDirection, .leftToRight)
            .task(id: songs.map(\.id)) { await showCurrentSong(proxy) }
        }
    }

    private var readerHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(albumTitle)
                .font(ClioBookletFont.swiftUIFont(size: 27, bold: true))
                .lineSpacing(5)
                .foregroundStyle(inkColor)
            if !artistName.isEmpty {
                Text(artistName)
                    .font(ClioBookletFont.swiftUIFont(size: 16))
                    .foregroundStyle(inkColor.opacity(0.68))
            }
        }
    }

    private func songRow(index: Int, song: MusicEntry) -> some View {
        let isCurrent = song.id == currentSongID
        let embedded = lyricsBySongID[song.id].flatMap { $0.isEmpty ? nil : $0 }
        let state = lyricsStore.state(title: song.title, artist: song.artist,
                                      duration: duration(song), embedded: embedded)
        let lines = lyricLines(state)
        let hasLyrics = !lines.isEmpty
        let canCollapse = lines.count > 3
        let isExpanded = expansion[song.id] ?? false
        let visibleLines = Array(isExpanded ? lines[...] : lines.prefix(3))

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text("\(index + 1)")
                    .font(ClioBookletFont.swiftUIFont(size: 15))
                    .foregroundStyle(inkColor.opacity(0.5))
                    .monospacedDigit()
                    .frame(minWidth: 24, alignment: .trailing)
                Text(song.title)
                    .font(ClioBookletFont.swiftUIFont(size: 19, bold: isCurrent))
                    .lineSpacing(4)
                    .foregroundStyle(inkColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if hasLyrics {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(visibleLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(ClioBookletFont.swiftUIFont(size: 16.5))
                            .lineSpacing(3)
                            .foregroundStyle(inkColor.opacity(0.86))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.leading, 36)
            } else if state == .loading {
                Text(verbatim: "…")
                    .font(ClioBookletFont.swiftUIFont(size: 16.5))
                    .foregroundStyle(inkColor.opacity(0.55))
                    .padding(.leading, 36)
            }
            if canCollapse {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        expansion[song.id] = !isExpanded
                    }
                } label: {
                    Text(isExpanded ? String(localized: "Collapse") : String(localized: "Full lyrics"))
                        .font(ClioBookletFont.swiftUIFont(size: 14.5, bold: true))
                        .foregroundStyle(inkColor.opacity(0.72))
                        .padding(.vertical, 6)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .padding(.leading, 36)
            }
        }
        .modifier(VisibleLyricsRequest(songID: song.id) {
            guard state == nil, lyricsStore.online, !lyricsStore.offline,
                  !song.artist.isEmpty else { return }
            #if DEBUG
            Logger(subsystem: "ClioPod", category: "Booklet").info("Visible row \(index) requested lyrics")
            #endif
            lyricsStore.request(title: song.title, artist: song.artist, duration: duration(song), album: albumTitle)
        })
    }

    // The first layout can briefly show the top of the album before the
    // reader scrolls to the current song. Cancel requests for those rows.
    private struct VisibleLyricsRequest: ViewModifier {
        let songID: String
        let request: () -> Void
        @State private var visible = false

        func body(content: Content) -> some View {
            content
                .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
                .task(id: visible ? songID : nil) {
                    guard visible else { return }
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    guard visible, !Task.isCancelled else { return }
                    request()
                }
        }
    }

    private func duration(_ song: MusicEntry) -> TimeInterval {
        if let durationMs = song.durationMs, durationMs > 0 { return TimeInterval(durationMs) / 1000 }
        return 0
    }

    private func lyricLines(_ state: ClioLyricsStore.State?) -> [String] {
        guard case .ready(let lyrics, _)? = state else { return [] }
        return lyrics.lines.map { $0.text.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: - Classical pages

    private var classicalBooklet: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    contentsPage(proxy: proxy)
                        .containerRelativeFrame(.horizontal)
                        .id(0)

                    colophonPage
                        .containerRelativeFrame(.horizontal)
                        .id(songs.count + 1)

                    clioColophonPage
                        .containerRelativeFrame(.horizontal)
                        .id(songs.count + 2)
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .scrollPosition(id: $currentPageID)
            .onAppear {
                // Also runs when the fonts switch and the pages are
                // rebuilt: stay on the page the reader is on.
                let target = (currentPageID ?? 0) != 0 ? currentPageID ?? 0 : initialPageID
                if target != 0 {
                    currentPageID = target
                    proxy.scrollTo(target, anchor: .center)
                }
            }
            .environment(\.layoutDirection, isCJK ? .rightToLeft : .leftToRight)
            // No close button: the sheet is pulled down to close, and
            // the grabber says so (F8, 2026-12-21).
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        scrollTo(0, with: proxy)
                    } label: {
                        Label(String(localized: "Contents"), systemImage: "list.bullet")
                    }
                }
            }
        }
    }

    // MARK: - Pages

    private func contentsPage(proxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(albumTitle)
                .font(ClioBookletFont.swiftUIFont(size: 32, bold: true))
                .foregroundStyle(inkColor)
                .padding(.top, 20)
            if !artistName.isEmpty {
                Text(artistName)
                    .font(ClioBookletFont.swiftUIFont(size: 17))
                    .foregroundStyle(inkColor.opacity(0.72))
                    .padding(.top, 4)
            }

            ScrollView {
                // A plain stack: the contents are short, and a lazy one kept a
                // song's row from the plain list when the classical one replaced it.
                VStack(alignment: .leading, spacing: 0) {
                    editorialNotes
                        .padding(.top, 20)
                    Text(String(localized: "Contents"))
                        .font(ClioBookletFont.swiftUIFont(size: 15, bold: true))
                        .foregroundStyle(inkColor.opacity(0.6))
                        .padding(.top, 8)
                        .padding(.bottom, 10)
                    if let sections = classicalSections {
                        classicalContents(sections)
                    }

                    if !effectiveColophon.isEmpty {
                        Button {
                            scrollTo(songs.count + 1, with: proxy)
                        } label: {
                            HStack(spacing: 14) {
                                Text(" ")
                                    .frame(width: 24)
                                Text(String(localized: "Colophon"))
                                    .font(ClioBookletFont.swiftUIFont(size: 17))
                                    .foregroundStyle(inkColor.opacity(0.7))
                                Spacer()
                            }
                            .padding(.vertical, 14)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollIndicators(.hidden)

            pageNumberFooter(1)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 20)
        .clioReadableMeasure(maxWidth: 640, alignment: .center)
        .environment(\.layoutDirection, .leftToRight)
    }

    /// Works with their movements (I, II, III…), other tracks by number; the
    /// movement playing now is set bold with a dot. Nothing here is sung text.
    @ViewBuilder
    private func classicalContents(_ sections: [ClassicalSection<MusicEntry>]) -> some View {
        ForEach(sections) { section in
            if let work = section.info {
                VStack(alignment: .leading, spacing: 2) {
                    Text(work.work)
                        .font(ClioBookletFont.swiftUIFont(size: 20, bold: true))
                        .foregroundStyle(inkColor)
                    if let composer = work.composer {
                        Text(composer)
                            .font(ClioBookletFont.swiftUIFont(size: 14))
                            .foregroundStyle(inkColor.opacity(0.62))
                    }
                }
                .padding(.top, 14)
                .padding(.bottom, 4)
                ForEach(section.items, id: \.id) { song in
                    let c = song.classicalInfo
                    contentsLine(number: c?.movementNumber.map { ClioClassicalText.roman($0) } ?? "",
                                 title: c?.movementName ?? song.title,
                                 current: song.id == currentSongID)
                }
            } else {
                ForEach(Array(section.items.enumerated()), id: \.element.id) { offset, song in
                    contentsLine(number: "\(section.id + offset + 1)", title: song.title,
                                 current: song.id == currentSongID)
                        .padding(.top, 10)
                }
            }
        }
    }

    private func contentsLine(number: String, title: String, current: Bool) -> some View {
        HStack(spacing: 14) {
            Text(number)
                .font(ClioBookletFont.swiftUIFont(size: 15))
                .foregroundStyle(inkColor.opacity(0.55))
                .frame(width: 30, alignment: .trailing)
            Text(title)
                .font(ClioBookletFont.swiftUIFont(size: 18, bold: current))
                .foregroundStyle(inkColor)
            Spacer(minLength: 8)
            if current {
                Circle().fill(inkColor).frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityValue(current ? Text(String(localized: "Now Playing")) : Text(verbatim: ""))
    }

    private var colophonPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(albumTitle)
                .font(ClioBookletFont.swiftUIFont(size: 28, bold: true))
                .foregroundStyle(inkColor)
                .padding(.top, 36)
            if !artistName.isEmpty {
                Text(artistName)
                    .font(ClioBookletFont.swiftUIFont(size: 16))
                    .foregroundStyle(inkColor.opacity(0.68))
                    .padding(.top, 4)
            }

            colophonRows
            .padding(.top, 32)

            Spacer()
            if classicalSections != nil { pageNumberFooter(songs.count + 2) }
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 20)
        .clioReadableMeasure(maxWidth: 640, alignment: .center)
        .environment(\.layoutDirection, .leftToRight)
    }

    /// The last page of every Booklet: ClioPod's own colophon.
    private var clioColophonPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: "ClioPod")
                .font(ClioBookletFont.swiftUIFont(size: 28, bold: true))
                .foregroundStyle(inkColor)
                .padding(.top, 36)
            Text(verbatim: "\(ClioSettingsView.version) (\(ClioSettingsView.build))")
                .font(ClioBookletFont.swiftUIFont(size: 16))
                .foregroundStyle(inkColor.opacity(0.68))
                .padding(.top, 4)

            ScrollView {
                clioColophonRows
                .padding(.top, 32)
            }
            .scrollIndicators(.hidden)

            if classicalSections != nil { pageNumberFooter(songs.count + 3) }
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 20)
        .clioReadableMeasure(maxWidth: 640, alignment: .center)
        .environment(\.layoutDirection, .leftToRight)
    }

    private var colophonRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            let c = effectiveColophon
            if let date = c.releaseDate {
                colophonRow(label: String(localized: "Release date"),
                            value: date.formatted(date: .long, time: .omitted))
            }
            if let label = c.recordLabelName, !label.isEmpty {
                colophonRow(label: String(localized: "Record label"), value: label)
            }
            if let copyright = c.copyright, !copyright.isEmpty {
                colophonRow(label: String(localized: "Copyright"), value: copyright)
            }
            if let upc = c.upc, !upc.isEmpty {
                colophonRow(label: String(localized: "UPC"), value: upc)
            }
            if !c.audioVariants.isEmpty {
                colophonRow(label: String(localized: "Audio quality"),
                            value: c.audioVariants.joined(separator: "  "))
            }
        }
    }

    private var clioColophonRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(ClioColophon.rows) { row in
                let isThanks = row.id == ClioColophon.rows.last?.id
                colophonRow(label: row.label,
                            value: row.value,
                            linkTitle: isThanks ? "tondal.rcex.live" : nil,
                            linkURL: isThanks ? ClioColophon.tondal : nil)
            }
        }
    }

    private func colophonRow(label: String, value: String, linkTitle: String? = nil, linkURL: URL? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(label)
                .font(ClioBookletFont.swiftUIFont(size: 14))
                .foregroundStyle(inkColor.opacity(0.58))
                .frame(width: 96, alignment: .leading)
            VStack(alignment: .leading, spacing: 6) {
                Text(value)
                    .font(ClioBookletFont.swiftUIFont(size: 15))
                    .foregroundStyle(inkColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let linkTitle, let linkURL {
                    Link(destination: linkURL) {
                        Text(verbatim: linkTitle)
                            .font(ClioBookletFont.swiftUIFont(size: 14))
                            .underline()
                            .foregroundStyle(inkColor.opacity(0.68))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Rectangle().fill(inkColor.opacity(0.16)).frame(height: 0.5)
        }
    }

    private func pageNumberFooter(_ page: Int) -> some View {
        HStack {
            if isCJK {
                Text(Self.chineseNumeral(page))
                    .font(ClioBookletFont.swiftUIFont(size: 12))
                    .foregroundStyle(inkColor.opacity(0.55))
                Spacer()
            } else {
                Spacer()
                Text("\(page)")
                    .font(ClioBookletFont.swiftUIFont(size: 12))
                    .foregroundStyle(inkColor.opacity(0.55))
                    .monospacedDigit()
            }
        }
        .padding(.top, 8)
    }

    private func scrollTo(_ id: Int, with proxy: ScrollViewProxy) {
        if reduceMotion {
            currentPageID = id
            proxy.scrollTo(id, anchor: .center)
        } else {
            withAnimation(ClioMotion.animation(reduceMotion: false)) {
                currentPageID = id
                proxy.scrollTo(id, anchor: .center)
            }
        }
    }

    private static func chineseNumeral(_ n: Int) -> String {
        let digits = ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]
        if n <= 0 { return "\(n)" }
        if n < 10 { return digits[n] }
        if n == 10 { return "十" }
        if n < 20 { return "十" + digits[n - 10] }
        if n < 100 {
            let tens = n / 10, ones = n % 10
            return digits[tens] + "十" + (ones == 0 ? "" : digits[ones])
        }
        return "\(n)"
    }
}

/// Fetches full MusicKit catalog Album metadata for the Booklet colophon page,
/// merging non-empty values onto any seed metadata passed by the caller.
@MainActor
enum ClioBookletColophonLoader {
    private static var cache: [String: ClioBookletColophon] = [:]

    static func load(albumID: String?, albumTitle: String, artistName: String,
                     seed: ClioBookletColophon) async -> ClioBookletColophon {
        let key = (albumID?.isEmpty == false ? albumID! : "\(albumTitle)|\(artistName)")
        if let cached = cache[key] { return merge(seed: seed, remote: cached) }
        #if DEBUG
        if ClioDebug.isDemo { return seed }
        #endif
        guard MusicAuthorization.currentStatus == .authorized else { return seed }

        var album: Album?
        if let albumID, !albumID.isEmpty, Int64(albumID) != nil {
            var req = MusicCatalogResourceRequest<Album>(matching: \.id, equalTo: MusicItemID(albumID))
            req.properties = [.audioVariants]
            album = try? await req.response().items.first
        }
        if album == nil, !albumTitle.isEmpty {
            let term = artistName.isEmpty ? albumTitle : "\(albumTitle) \(artistName)"
            var search = MusicCatalogSearchRequest(term: term, types: [Album.self])
            search.limit = 3
            if let found = try? await search.response().albums.first(where: {
                $0.title.compare(albumTitle, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
            }) ?? nil {
                album = try? await found.with([.audioVariants])
            }
        }
        guard let album else { return seed }
        let variants: [String] = (album.audioVariants ?? []).compactMap { v in
            switch v {
            case .lossless: String(localized: "Lossless")
            case .highResolutionLossless: String(localized: "Hi-Res Lossless")
            case .dolbyAtmos: String(localized: "Dolby Atmos")
            case .dolbyAudio: String(localized: "Dolby Audio")
            default: nil
            }
        }
        let remote = ClioBookletColophon(
            releaseDate: album.releaseDate,
            recordLabelName: album.recordLabelName,
            copyright: album.copyright,
            upc: album.upc,
            audioVariants: variants
        )
        cache[key] = remote
        return merge(seed: seed, remote: remote)
    }

    private static func merge(seed: ClioBookletColophon, remote: ClioBookletColophon) -> ClioBookletColophon {
        ClioBookletColophon(
            releaseDate: remote.releaseDate ?? seed.releaseDate,
            recordLabelName: remote.recordLabelName ?? seed.recordLabelName,
            copyright: remote.copyright ?? seed.copyright,
            upc: remote.upc ?? seed.upc,
            audioVariants: remote.audioVariants.isEmpty ? seed.audioVariants : remote.audioVariants
        )
    }
}

// MARK: - Apple Music Official Editorial Notes (Albums & Artists)

/// Fetches official Apple Music editorial notes via `api.music.apple.com` with
/// an explicit `?l=` language parameter independent of the iOS system language,
/// plus on-device `Translation` fallback when Apple only published English notes.
struct ClioEditorialNotesSection: View {
    enum Kind: Hashable {
        case album(id: String?, title: String, artist: String)
        case artist(id: String?, name: String)
    }

    let kind: Kind
    let inkColor: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("clioEditorialLanguage") private var preferredLang =
        EditorialNotesMatch.defaultLanguage(preferred: Locale.preferredLanguages.first)
    @State private var note: ClioEditorialNote?
    @State private var expanded = false
    @State private var translatedText: String?
    @State private var translating = false
    #if os(tvOS)
    @State private var translationConfig: Bool?
    #else
    @State private var translationConfig: TranslationSession.Configuration?
    #endif

    private static let languages: [(code: String, short: String, label: String)] = [
        ("zh-Hans-CN", "简", "简体中文"),
        ("zh-Hant-TW", "繁", "繁體中文"),
        ("en-US", "EN", "English"),
        ("ja-JP", "日", "日本語"),
    ]

    private var currentLangMeta: (code: String, short: String, label: String) {
        Self.languages.first { $0.code == preferredLang } ?? Self.languages[0]
    }

    private var displayParagraphs: [AttributedString] {
        let raw = translatedText ?? note?.text ?? ""
        return Self.parseParagraphs(raw)
    }

    private var needsFallbackTranslation: Bool {
        #if os(tvOS)
        // Apple TV has no system translator.
        return false
        #else
        guard let note, translatedText == nil else { return false }
        return !EditorialNotesMatch.isReadable(note.returnedLanguage, for: preferredLang)
        #endif
    }

    var body: some View {
        Group {
            if let note, !note.text.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(String(localized: "Editorial Notes"))
                            .font(ClioType.note13())
                            .fontWeight(.semibold)
                            .foregroundStyle(inkColor.opacity(0.65))
                        Spacer(minLength: 8)
                        if needsFallbackTranslation {
                            Button {
                                startFallbackTranslation()
                            } label: {
                                Text(translating ? String(localized: "Translating…") : String(localized: "translation"))
                                    .font(ClioType.note13())
                                    .underline(true, color: inkColor.opacity(0.45))
                                    .foregroundStyle(inkColor.opacity(0.8))
                            }
                            .buttonStyle(.plain)
                            .disabled(translating)
                        }
                        Menu {
                            ForEach(Self.languages, id: \.code) { lang in
                                Button {
                                    preferredLang = lang.code
                                } label: {
                                    if lang.code == preferredLang {
                                        Label(lang.label, systemImage: "checkmark")
                                    } else {
                                        Text(lang.label)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 2) {
                                Text(currentLangMeta.short)
                                    .font(ClioType.note13())
                                    .foregroundStyle(inkColor.opacity(0.8))
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(inkColor.opacity(0.55))
                            }
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        let paras = displayParagraphs
                        if expanded {
                            ForEach(Array(paras.enumerated()), id: \.offset) { _, p in
                                Text(p)
                                    .font(ClioType.secondary15())
                                    .lineSpacing(5)
                                    .foregroundStyle(inkColor.opacity(0.88))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } else if let first = paras.first {
                            Text(first)
                                .font(ClioType.secondary15())
                                .lineSpacing(5)
                                .foregroundStyle(inkColor.opacity(0.88))
                                .lineLimit(4)
                        }
                    }

                    if displayParagraphs.count > 1 || (note.text.count > 140) {
                        Button {
                            withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { expanded.toggle() }
                        } label: {
                            Text(expanded ? String(localized: "Less") : String(localized: "More"))
                                .font(ClioType.note13())
                                .underline(true, color: inkColor.opacity(0.45))
                                .foregroundStyle(inkColor.opacity(0.75))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 8)
            }
        }
        .task(id: "\(kind.hashValue)|\(preferredLang)") {
            translatedText = nil
            translationConfig = nil
            translating = false
            let loaded = await ClioEditorialNotesLoader.load(kind: kind, language: preferredLang)
            // The page or the language moved on while this was loading.
            guard !Task.isCancelled else { return }
            note = loaded
        }
        #if !os(tvOS)
        .translationTask(translationConfig) { @Sendable [sourceText = note?.text ?? ""] session in
            guard !sourceText.isEmpty else { return }
            let clean = Self.stripHTML(sourceText)
            let paras = clean.components(separatedBy: "\n\n").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let reqs = paras.enumerated().map { TranslationSession.Request(sourceText: $0.element, clientIdentifier: "\($0.offset)") }
            do {
                try await session.prepareTranslation()
                let responses = try await session.translations(from: reqs)
                let joined = responses.map(\.targetText).joined(separator: "\n\n")
                await MainActor.run {
                    translatedText = joined
                    translating = false
                    translationConfig = nil
                }
            } catch {
                await MainActor.run {
                    translating = false
                    translationConfig = nil
                }
            }
        }
        #endif
    }

    private func startFallbackTranslation() {
        guard let note, !translating else { return }
        translating = true
        let targetID = preferredLang.hasPrefix("zh-Hant") ? "zh-Hant"
            : preferredLang.hasPrefix("zh-Hans") ? "zh-Hans"
            : String(preferredLang.prefix(2))
        #if !os(tvOS)
        translationConfig = TranslationSession.Configuration(
            source: Locale.Language(identifier: note.returnedLanguage),
            target: Locale.Language(identifier: targetID)
        )
        #else
        translating = false
        #endif
    }

    nonisolated private static func stripHTML(_ html: String) -> String {
        html
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</p>\\s*<p>", with: "\n\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseParagraphs(_ raw: String) -> [AttributedString] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "<br\\s*/?>\\s*<br\\s*/?>", with: "\n\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "</p>\\s*<p>", with: "\n\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
        let blocks = normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return blocks.map { block in
            let md = block
                .replacingOccurrences(of: "<i>", with: "*", options: .caseInsensitive)
                .replacingOccurrences(of: "</i>", with: "*", options: .caseInsensitive)
                .replacingOccurrences(of: "<em>", with: "*", options: .caseInsensitive)
                .replacingOccurrences(of: "</em>", with: "*", options: .caseInsensitive)
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            return (try? AttributedString(markdown: md)) ?? AttributedString(stripHTML(block))
        }
    }
}

struct ClioEditorialNote: Equatable {
    let text: String
    let returnedLanguage: String
}

@MainActor
private enum ClioEditorialNotesLoader {
    private static var cache: [String: ClioEditorialNote] = [:]

    static func load(kind: ClioEditorialNotesSection.Kind, language: String) async -> ClioEditorialNote? {
        let cacheKey = "\(kind.hashValue)|\(language)"
        if let hit = cache[cacheKey] { return hit }

        guard let token = try? await ClioMusicToken.shared.developerToken(options: []),
              !token.isEmpty else { return nil }
        let userStorefront = ((try? await MusicDataRequest.currentCountryCode) ?? "us").lowercased()
        let preferredStorefronts = storefronts(for: language, userStorefront: userStorefront)

        let resourceType: String
        let directID: String?
        let searchTerm: String
        switch kind {
        case let .album(id, title, artist):
            resourceType = "albums"
            directID = id.flatMap { isCatalogNumericID($0) ? $0 : nil }
            searchTerm = "\(title) \(artist)"
        case let .artist(id, name):
            resourceType = "artists"
            directID = id.flatMap { isCatalogNumericID($0) ? $0 : nil }
            searchTerm = name
        }

        // Storefronts of the chosen language first, then the US English note.
        // A note in some other language is kept as a last resort: it is shown
        // under its real language, with a translation offered.
        var other: ClioEditorialNote?
        var knownID = directID
        var attempts = preferredStorefronts.map { (storefront: $0, language: language) }
        if language != "en-US" { attempts.append(("us", "en-US")) }
        for attempt in attempts {
            if Task.isCancelled { return nil }
            var ids: [String] = []
            if let directID { ids.append(directID) }
            // An album's ID often differs between storefronts, so a missing
            // note is looked for by name as well.
            if directID == nil || resourceType == "albums",
               let found = await searchCatalogID(kind: kind, type: resourceType, term: searchTerm,
                                                 storefront: attempt.storefront, token: token),
               !ids.contains(found) {
                ids.append(found)
                knownID = knownID ?? found
            }
            if ids.isEmpty, let knownID { ids.append(knownID) }
            for id in ids {
                guard let text = await fetchEditorial(type: resourceType, id: id, storefront: attempt.storefront,
                                                      language: attempt.language, token: token) else { continue }
                let actual = EditorialNotesMatch.language(of: text) ?? attempt.language
                let note = ClioEditorialNote(text: text, returnedLanguage: actual)
                if EditorialNotesMatch.isReadable(actual, for: attempt.language) {
                    cache[cacheKey] = note
                    return note
                }
                other = other ?? note
            }
        }
        if let other { cache[cacheKey] = other }
        return other
    }

    private static func storefronts(for language: String, userStorefront: String) -> [String] {
        var list: [String]
        if language.hasPrefix("zh-Hans") {
            list = ["cn", userStorefront]
        } else if language.hasPrefix("zh-Hant") {
            list = ["tw", "hk", userStorefront]
        } else if language.hasPrefix("ja") {
            list = ["jp", userStorefront]
        } else {
            list = ["us", userStorefront]
        }
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    private static func isCatalogNumericID(_ id: String) -> Bool {
        !id.isEmpty && id.allSatisfy(\.isNumber)
    }

    private static func fetchEditorial(type: String, id: String, storefront: String, language: String, token: String) async -> String? {
        guard var comp = URLComponents(string: "https://api.music.apple.com/v1/catalog/\(storefront)/\(type)/\(id)") else { return nil }
        comp.queryItems = [
            URLQueryItem(name: "l", value: language),
            URLQueryItem(name: "extend", value: "editorialNotes"),
        ]
        guard let url = comp.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]],
              let attrs = list.first?["attributes"] as? [String: Any],
              let notes = attrs["editorialNotes"] as? [String: Any] else {
            return nil
        }
        let standard = (notes["standard"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = (notes["short"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let chosen = (standard?.isEmpty == false ? standard : short)
        return chosen?.isEmpty == false ? chosen : nil
    }

    private static func searchCatalogID(kind: ClioEditorialNotesSection.Kind, type: String, term: String,
                                        storefront: String, token: String) async -> String? {
        let q = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty,
              var comp = URLComponents(string: "https://api.music.apple.com/v1/catalog/\(storefront)/search") else { return nil }
        comp.queryItems = [
            URLQueryItem(name: "term", value: q),
            URLQueryItem(name: "types", value: type),
            URLQueryItem(name: "limit", value: "5"),
        ]
        guard let url = comp.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [String: Any],
              let bucket = results[type] as? [String: Any],
              let items = bucket["data"] as? [[String: Any]] else {
            return nil
        }
        // The first result is only the closest one; take it when it is the
        // same album or artist, or show no note.
        return items.first { item in
            let attrs = item["attributes"] as? [String: Any]
            let name = attrs?["name"] as? String ?? ""
            switch kind {
            case let .album(_, title, artist):
                return EditorialNotesMatch.sameAlbum(title: title, artist: artist, candidateTitle: name,
                                                     candidateArtist: attrs?["artistName"] as? String ?? "")
            case let .artist(_, wanted):
                return EditorialNotesMatch.sameArtist(wanted, name)
            }
        }?["id"] as? String
    }
}
