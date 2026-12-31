import NanoOnWatchCore
import OSLog
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Search, from the music page: the library first, then the Apple Music
/// catalog, each as works, albums, artists and songs. Catalogue numbers are
/// written one way before anything is searched ("bwv1007" is "BWV 1007").
/// No history and no suggestions: an empty field says what can be searched.
struct ClioSearchView: View {
    @Bindable var runtime: ClioRuntime
    private var trail: ClioLibraryTrail { runtime.libraryTrail }
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    /// Committed search query (ignores uncommitted Chinese/Japanese IME marked text).
    private var query: String {
        get { trail.searchQuery }
        nonmutating set { trail.searchQuery = newValue }
    }
    private var library: ClioSearchHits { trail.found.library }
    private var catalog: ClioSearchHits { trail.found.catalog }
    private var catalogState: ClioSearchFound.CatalogState { trail.found.catalogState }
    @State private var retryTick = 0
    @State private var immediateCatalog = false
    @State private var fieldFocused = false
    @ScaledMetric(relativeTo: .body) private var fieldHeight: CGFloat = 24
    #if os(macOS)
    /// The row the keyboard is on. The arrow keys move it and Return opens it,
    /// so the results are reachable without the mouse.
    @State private var selectedHitID: String?
    /// The key watcher, alive while this page is on screen.
    @State private var keyMonitor: Any?
    #endif

    private static let log = Logger(subsystem: "ClioPod", category: "Search")

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Avoids searching on a single Latin letter (e.g. "d" while typing Pinyin).
    /// CJK/Kana/Hangul characters search immediately from 1 character.
    private var searchableQuery: String {
        let t = trimmed
        guard !t.isEmpty else { return "" }
        if t.count >= 2 { return t }
        let hasNonLatin = t.unicodeScalars.contains { $0.value > 0x024F }
        return hasNonLatin ? t : ""
    }

    #if DEBUG
    @State private var draws = Draws()
    private final class Draws { var count = 0 }
    private var drawCount: Int {
        draws.count += 1
        return draws.count
    }
    #endif

    /// An iPhone on its side: the keyboard leaves two rows, so the field goes
    /// up into the bar and says what the page is.
    private var low: Bool { verticalSizeClass == .compact }

    var body: some View {
        ZStack {
            ClioLight(palette: trail.lightPalette, sourceID: "search", showsBokeh: false)
            VStack(alignment: .leading, spacing: 0) {
                if !low {
                    ClioScreenTitle(title: String(localized: "search"))
                        .padding(.top, ClioLayout.titleBelowBar)
                        .padding(.horizontal, ClioLayout.leading)
                    searchField
                        .padding(.top, 14)
                        .padding(.horizontal, ClioLayout.leading)
                }
                resultList
            }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbar {
                if low {
                    ToolbarItem(placement: .principal) {
                        searchField.frame(maxWidth: .infinity)
                    }
                }
            }
            #endif
        }
        .background {
            // ⌘F goes back to the field from anywhere on the page.
            #if !os(tvOS)
            Button(String(localized: "search")) { fieldFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
            #endif
        }
        #if DEBUG
        .overlay(alignment: .bottomTrailing) {
            if ClioDebug.searchAfter != nil {
                Text(verbatim: "\(drawCount)").font(.caption2).accessibilityIdentifier("clio.searchDraws")
            }
        }
        #endif
        .task {
            if query.isEmpty, let asked = ClioDebug.searchQuery { query = asked }
            // Words are there already: a name tapped in Now Playing that the
            // library does not have, or the search to come back to. The
            // keyboard comes only if the iPhone was turned while typing.
            guard query.isEmpty || trail.searchTyping else { return }
            // Focus once the push has landed; set during it, it is dropped.
            try? await Task.sleep(for: .milliseconds(350))
            fieldFocused = true
        }
        // Local library search (debounced briefly so rapid typing stays smooth).
        .task(id: "\(runtime.accounts.library.generation)|\(searchableQuery)") {
            await runLibrary(searchableQuery)
        }
        // Apple Music catalog search (decoupled from library.generation so background
        // library updates never cancel or reset catalog results).
        .task(id: "\(searchableQuery)|\(retryTick)") {
            await runCatalog(searchableQuery)
        }
        #if os(macOS)
        .onChange(of: query) { _, _ in selectedHitID = nil }
        .onAppear { watchKeys() }
        .onDisappear { stopWatchingKeys() }
        #endif
    }

    /// One list for both layouts. Two would make it anew when the iPhone is
    /// turned, before the pages are replaced, and lose its place.
    private var resultList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                results
            }
            .padding(.horizontal, ClioLayout.leading)
            .padding(.bottom, ClioLayout.contentBottom)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .modifier(ClioKeepsRow(list: "search", places: runtime.places))
        .modifier(ClioSoftTop(height: low ? 0 : 28))
        .modifier(ClioMiniPlayerRoom())
    }

    private var searchField: some View {
        ClioFieldShell(onClear: query.isEmpty ? nil : { query = ""; fieldFocused = true }) {
            ClioSearchTextField(
                text: Bindable(trail).searchQuery,
                isFocused: $fieldFocused,
                onTyping: { trail.searchTyping = $0 },
                placeholder: String(localized: "Songs, artists, works"),
                onSubmit: {
                    #if !os(macOS)
                    // The Mac keeps the caret in the field: the arrow keys walk
                    // the results from there, and Return opens the row.
                    fieldFocused = false
                    #endif
                    if !searchableQuery.isEmpty, catalogState != .done || catalog.isEmpty {
                        immediateCatalog = true
                        retryTick += 1
                    }
                }
            )
            .frame(height: fieldHeight)
        }
    }

    @ViewBuilder
    private var results: some View {
        if searchableQuery.isEmpty {
            note(String(localized: "Search by song title, artist or work, or by a number such as BWV 1007."))
        } else {
            section(String(localized: "library"), hits: library, inCatalog: false)
            // Just after launch the library is still being read, and a new
            // query takes a moment: neither means that nothing matches.
            if library.isEmpty {
                if readingLibrary {
                    note(String(localized: "Loading…"))
                } else if trail.found.libraryAnswers == searchableQuery {
                    note(String(localized: "Nothing in your library matches."))
                }
            }
            section("Apple Music", hits: catalog, inCatalog: true)
                .padding(.top, library.isEmpty ? 24 : 0)
            switch catalogState {
            case .loading where catalog.isEmpty:
                note(String(localized: "Loading…"))
            case .done where catalog.isEmpty:
                note(String(localized: "Nothing in Apple Music matches."))
            case .failed:
                Button {
                    immediateCatalog = true
                    retryTick += 1
                } label: {
                    note(String(localized: "Apple Music could not be reached."))
                }
                .buttonStyle(.plain)
            default:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private func section(_ title: String, hits: ClioSearchHits, inCatalog: Bool) -> some View {
        if !hits.isEmpty || inCatalog || readingLibrary {
            Text(title)
                .font(ClioType.row22(title))
                .clioOnLight(.focus)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
        }
        #if os(iOS)
        if !hits.works.isEmpty {
            kind(String(localized: "works"))
            ForEach(rows(hits.works, "work", inCatalog) { ($0.composer ?? "") + "|" + $0.work }) { row in
                ClioListRow(title: row.item.work, subtitle: row.item.composer, classical: true) {
                    trail.workPage = ClioWorkPage(work: row.item, album: nil)
                }
                .clioPlaced(row.id)
            }
        }
        #endif
        if !hits.albums.isEmpty {
            kind(String(localized: "albums"))
            ForEach(rows(hits.albums, "album", inCatalog, id: \.id)) { row in
                let album = row.item
                ClioListRow(title: album.title, subtitle: album.artist,
                            coverSeed: ClioArtwork.seed(title: album.title, artist: album.artist),
                            coverURL: album.artworkURL(side: 132),
                            focusID: "hit:\(row.id)",
                            isSelected: selectedHit == row.id,
                            action: openHit(row.id) { trail.openFromSearch?(album, query) })
                    .clioPlaced(row.id)
            }
        }
        if !hits.artists.isEmpty {
            kind(String(localized: "artists"))
            ForEach(rows(hits.artists, "artist", inCatalog, id: \.id)) { row in
                ClioListRow(title: row.item.title, focusID: "hit:\(row.id)",
                            isSelected: selectedHit == row.id,
                            action: openHit(row.id) { trail.openFromSearch?(row.item, query) })
                    .clioPlaced(row.id)
            }
        }
        if !hits.songs.isEmpty {
            kind(String(localized: "songs"))
            ForEach(rows(hits.songs, "song", inCatalog, id: \.id)) { row in
                let song = row.item
                ClioListRow(title: song.title,
                            subtitle: [song.artist, song.album].filter { !$0.isEmpty }.joined(separator: "  "),
                            classical: song.isClassical,
                            focusID: "hit:\(row.id)",
                            isSelected: selectedHit == row.id,
                            action: openHit(row.id) {
                                runtime.play(hits.songs, startAt: row.index)
                                ClioQuickplay.shared.played(.music(song))
                            })
                .clioPlaced(row.id)
            }
        }
        Color.clear.frame(height: hits.isEmpty ? 0 : 24)
    }

    /// A lazy list needs each row's ID once over all its sections. The library
    /// and Apple Music can list the same work or song; with the bare ID the
    /// second one was left blank.
    private struct HitRow<Item>: Identifiable {
        let id: String
        let index: Int
        let item: Item
    }

    private func rows<Item>(_ items: [Item], _ kind: String, _ inCatalog: Bool,
                            id: (Item) -> String) -> [HitRow<Item>] {
        items.enumerated().map { HitRow(id: "\(inCatalog)|\(kind)|\(id($1))", index: $0, item: $1) }
    }

    private func kind(_ word: String) -> some View {
        Text(word)
            .font(ClioType.secondary15(word))
            .clioOnLight(.glow)
            .padding(.top, 12)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(ClioType.body17(text))
            .clioOnLight(.glow)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 8)
    }

    // MARK: The keyboard (Mac)

    /// The row the keyboard is on. Nothing is selected on the phone.
    private var selectedHit: String? {
        #if os(macOS)
        return selectedHitID
        #else
        return nil
        #endif
    }

    /// Opens a row and, on the Mac, remembers that the keyboard is on it.
    private func openHit(_ id: String, _ action: @escaping () -> Void) -> () -> Void {
        #if os(macOS)
        return { selectedHitID = id; action() }
        #else
        return action
        #endif
    }

    #if os(macOS)
    /// One row the keyboard can reach.
    private struct Hit {
        let id: String
        let open: () -> Void
    }

    /// The rows in the order they are shown, so the keyboard walks them the
    /// way the eye reads them.
    private var hitRows: [Hit] {
        var list: [Hit] = []
        for (inCatalog, source) in [(false, library), (true, catalog)] {
            for row in rows(source.albums, "album", inCatalog, id: \.id) {
                list.append(Hit(id: row.id) { trail.openFromSearch?(row.item, query) })
            }
            for row in rows(source.artists, "artist", inCatalog, id: \.id) {
                list.append(Hit(id: row.id) { trail.openFromSearch?(row.item, query) })
            }
            for row in rows(source.songs, "song", inCatalog, id: \.id) {
                let songs = source.songs
                list.append(Hit(id: row.id) {
                    runtime.play(songs, startAt: row.index)
                    ClioQuickplay.shared.played(.music(row.item))
                })
            }
        }
        return list
    }

    /// One step along the results.
    private func step(_ delta: Int) {
        let list = hitRows
        guard !list.isEmpty else { return }
        let current = list.firstIndex { $0.id == selectedHitID }
        let next = current.map { min(max(0, $0 + delta), list.count - 1) }
            ?? (delta > 0 ? 0 : list.count - 1)
        selectedHitID = list[next].id
    }

    /// Opens the row the keyboard is on. False when there is none.
    @discardableResult
    private func activateSelected() -> Bool {
        guard let id = selectedHitID, let hit = hitRows.first(where: { $0.id == id }) else { return false }
        hit.open()
        return true
    }

    /// Escape: the words go first, then the page.
    private func cancelSearch() {
        if !query.isEmpty {
            query = ""
            selectedHitID = nil
            fieldFocused = true
            return
        }
        trail.showSearch = false
    }

    /// The watcher sits in front of the field, so the arrow keys walk the
    /// results instead of moving the caret. It takes only the keys the field
    /// would swallow, and only where the caret is.
    private func watchKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection([.shift, .command, .option, .control]).isEmpty else {
                return event
            }
            let responder = event.window?.firstResponder
            guard responder is NSTextView || responder is NSTextField else { return event }
            switch event.keyCode {
            case 125: step(1); return nil     // down
            case 126: step(-1); return nil    // up
            case 36: return activateSelected() ? nil : event
            case 53: cancelSearch(); return nil
            default: return event
            }
        }
    }

    private func stopWatchingKeys() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }
    #endif

    // MARK: Searching

    private func runLibrary(_ text: String) async {
        guard !text.isEmpty else {
            trail.found.library = ClioSearchHits()
            return
        }
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        runtime.accounts.library.activate()
        trail.found.library = ClioSearchHits.library(runtime.accounts.library, query: text)
        trail.found.libraryAnswers = text
    }

    private var readingLibrary: Bool { runtime.accounts.library.isWaitingForFirstData }

    private func runCatalog(_ text: String) async {
        guard !text.isEmpty else {
            trail.found.setCatalog(.idle)
            immediateCatalog = false
            return
        }
        let skipDebounce = immediateCatalog
        immediateCatalog = false
        // The page was built anew for another layout: the answer is here already.
        if !skipDebounce, catalogState == .done, trail.found.catalogAnswers == text { return }
        trail.found.setCatalog(.loading)
        if !skipDebounce {
            try? await Task.sleep(for: .milliseconds(320))
            guard !Task.isCancelled else { return }
        }
        let backend = runtime.accounts.current
        guard backend.kind == .device else {
            trail.found.setCatalog(.done, answers: text)
            return
        }
        do {
            let normalized = ClassicalCatalogNumber.normalize(text)
            var found = try await backend.search(normalized)
            guard !Task.isCancelled else { return }
            if found.songs.isEmpty && found.albums.isEmpty && found.artists.isEmpty {
                for variant in LRCLIB.scriptVariants(normalized) {
                    let alt = try await backend.search(variant)
                    guard !Task.isCancelled else { return }
                    if !alt.songs.isEmpty || !alt.albums.isEmpty || !alt.artists.isEmpty {
                        found = alt
                        break
                    }
                }
            }
            trail.found.setCatalog(.done, ClioSearchHits.catalog(found, query: text), answers: text)
        } catch {
            guard !Task.isCancelled else { return }
            Self.log.error("Catalog search failed for '\(text, privacy: .public)': \(error.localizedDescription, privacy: .public)")
            trail.found.setCatalog(.failed)
        }
    }
}

/// What the search page shows. It lives in the trail, so a page built anew for
/// another layout has it at once.
struct ClioSearchFound {
    enum CatalogState { case idle, loading, done, failed }

    var library = ClioSearchHits()
    /// The query `library` was searched for.
    var libraryAnswers: String?
    private(set) var catalog = ClioSearchHits()
    private(set) var catalogState: CatalogState = .idle
    private(set) var catalogAnswers: String?

    mutating func setCatalog(_ state: CatalogState, _ hits: ClioSearchHits = ClioSearchHits(), answers: String? = nil) {
        catalog = hits
        catalogState = state
        catalogAnswers = answers
    }
}

/// One source's results, sorted into the four kinds the page lists.
struct ClioSearchHits: Equatable {
    var works: [ClassicalInfo] = []
    var albums: [MusicEntry] = []
    var artists: [MusicEntry] = []
    var songs: [MusicEntry] = []

    var isEmpty: Bool { works.isEmpty && albums.isEmpty && artists.isEmpty && songs.isEmpty }

    private static let limit = 8
    private static let songLimit = 25

    @MainActor
    static func library(_ library: MusicLibraryModel, query: String) -> ClioSearchHits {
        let hasCJK = query.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value) }
        let queryVariants = hasCJK ? ([query] + LRCLIB.scriptVariants(query)) : [query]
        let matches = queryVariants.map { ClassicalCatalogQuery($0) }
        var songs: [MusicEntry] = []
        var seen = Set<String>()
        // Search each catalogue-number form and Traditional/Simplified Chinese variant.
        for base in queryVariants {
            for variant in ClassicalCatalogNumber.variants(base) {
                for song in library.search(variant, limit: songLimit) where seen.insert(song.id).inserted {
                    songs.append(song)
                }
            }
        }
        var hits = ClioSearchHits()
        hits.songs = Array(songs.prefix(songLimit))
        hits.works = works(in: songs, match: matches[0])
        hits.albums = Array(library.albums.lazy.filter { album in
            matches.contains { $0.matches(album.title) || $0.matches(album.artist) }
        }.prefix(limit))
        hits.artists = Array(library.artists.lazy.filter { artist in
            matches.contains { $0.matches(artist.title) }
        }.prefix(limit))
        return hits
    }

    static func catalog(_ found: MusicSearchResults, query: String) -> ClioSearchHits {
        let match = ClassicalCatalogQuery(query)
        var hits = ClioSearchHits()
        hits.songs = Array(found.songs.prefix(songLimit))
        hits.works = works(in: found.songs, match: match)
        hits.albums = Array(found.albums.prefix(limit))
        hits.artists = Array(found.artists.prefix(limit))
        return hits
    }

    /// Works named by the query itself, not works that only have a matching
    /// movement: "BWV 1007" lists the suite, "Prélude" does not.
    private static func works(in songs: [MusicEntry], match: ClassicalCatalogQuery) -> [ClassicalInfo] {
        var seen = Set<String>()
        var works: [ClassicalInfo] = []
        for song in songs {
            guard let info = song.classicalInfo else { continue }
            let work = ClassicalInfo(composer: info.composer, work: info.work)
            let key = (work.composer ?? "") + "|" + work.work
            guard match.matches(work.work) || work.composer.map(match.matches) == true,
                  seen.insert(key).inserted else { continue }
            works.append(work)
        }
        return Array(works.prefix(limit))
    }
}

#if os(macOS)
/// A text field on the Mac with the same contract as the phone's `UITextField`:
/// focus puts the caret in the field, typing sends the query, and Return
/// submits. SwiftUI's own field follows the window's key focus, which the
/// shared shell holds; an AppKit responder here received no key changes.
private struct ClioSearchTextField: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    var onTyping: (Bool) -> Void
    var placeholder: String
    var onSubmit: () -> Void

    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text, prompt: Text(placeholder).foregroundStyle(.white.opacity(0.5)))
            .textFieldStyle(.plain)
            .font(ClioType.custom(.regular, size: 17, relativeTo: .body, text: text))
            .foregroundStyle(.white)
            .focused($focused)
            .onSubmit {
                focused = false
                onSubmit()
            }
            .onChange(of: focused) { _, now in
                if isFocused != now { isFocused = now }
                onTyping(now)
            }
            .onChange(of: isFocused) { _, want in
                DispatchQueue.main.async {
                    if focused != want { focused = want }
                }
            }
    }
}
#else
/// Native `UITextField` wrapper that ignores uncommitted CJK IME marked text
/// (`markedTextRange != nil`) so typing Pinyin / Shuangpin (e.g. `d`, `vz`) never
/// triggers irrelevant single-letter searches or mid-composition SwiftUI redraws.
private struct ClioSearchTextField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var onTyping: (Bool) -> Void
    var placeholder: String
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = UITextField()
        field.delegate = context.coordinator
        // The face and size of the app's other fields (`ClioType.body17`).
        ClioType.registerFonts()
        field.font = UIFontMetrics(forTextStyle: .body).scaledFont(
            for: UIFont(name: ClioType.Weight.regular.interPostScript, size: 17) ?? .systemFont(ofSize: 17))
        field.adjustsFontForContentSizeCategory = true
        field.textColor = .white
        field.tintColor = .white
        field.returnKeyType = .search
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.enablesReturnKeyAutomatically = false
        field.attributedPlaceholder = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: UIColor.white.withAlphaComponent(0.5)]
        )
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        context.coordinator.parent = self
        if uiView.markedTextRange == nil, uiView.text != text {
            uiView.text = text
        }
        if isFocused, !uiView.isFirstResponder {
            DispatchQueue.main.async {
                if uiView.window != nil, !uiView.isFirstResponder {
                    uiView.becomeFirstResponder()
                }
            }
        } else if !isFocused, uiView.isFirstResponder {
            DispatchQueue.main.async {
                if uiView.isFirstResponder {
                    uiView.resignFirstResponder()
                }
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ClioSearchTextField
        init(_ parent: ClioSearchTextField) { self.parent = parent }

        @objc func editingChanged(_ textField: UITextField) {
            // Skip uncommitted IME composition (e.g. Pinyin / Shuangpin "d", "vz").
            guard textField.markedTextRange == nil else { return }
            let now = textField.text ?? ""
            if parent.text != now {
                parent.text = now
            }
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if !parent.isFocused { parent.isFocused = true }
            parent.onTyping(true)
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            if parent.isFocused { parent.isFocused = false }
            // The keyboard also goes when the field leaves the window with its
            // page, as the iPhone is turned: the reader is still typing then.
            let onTyping = parent.onTyping
            DispatchQueue.main.async { if textField.window != nil { onTyping(false) } }
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            let now = textField.text ?? ""
            if parent.text != now {
                parent.text = now
            }
            textField.resignFirstResponder()
            parent.onSubmit()
            return true
        }
    }
}
#endif
