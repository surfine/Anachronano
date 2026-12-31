import NanoOnWatchCore
import SwiftUI

/// Where each face opens after the other: a page both have is the same page; a page
/// only one has opens the nearest one (the tables of the design, 2026-12-24).
@MainActor
struct FaceLanding {
    let router: Nano7Router
    let runtime: ClioRuntime

    /// `faces.face` is still the one being left. The nano 7's pages are the common
    /// ground: ClioPod and the nano 6 reach each other through them.
    func land(on face: AppFace, _ landing: FaceSwitch.Landing) {
        Self.later?.cancel()
        Self.later = nil
        let from = FaceSwitch.shared.face
        if from == .nano6 {
            let top = NanoServices.shared.store.navigationStack.last
            NanoServices.shared.handOver(showing: landing == .samePage && (top == .nowPlaying || top == .nowPlayingAlbum || top == .iphoneRemote))
        }
        if from == .nano || from == .nano6 {
            UserDefaults.standard.set(from.rawValue, forKey: "self.face.lastReplica")
        }
        if landing == .keep { return }
        if from == .nano6, landing == .samePage { fromSix() }
        switch face {
        case .nano:
            if from == .nano6, landing == .samePage { return }
            toNano(landing)
        case .nano6:
            if from == .clio, landing == .samePage { toNano(.samePage) }
            toSix(landing)
        case .clio: toClio(landing)
        }
    }

    // MARK: ClioPod to nano 7

    private func toNano(_ landing: FaceSwitch.Landing) {
        let route = runtime.route
        let nowPlaying = runtime.showNowPlaying
        let lyrics = runtime.showsLyrics
        let photo = runtime.front.photo
        stopVideo()
        closeClioLayers()
        if landing == .home { return router.land(on: nil) }
        if landing == .keep { return }
        guard landing == .samePage else { return router.land(on: .settings) }
        if nowPlaying, runtime.playback.nowPlaying != nil {
            switch runtime.playback.source {
            case .radio: router.land(on: .radio)
            case .podcast where runtime.playback.playsBook: router.land(on: .audiobooks) { $0.bookStack = [.episodePlayer] }
            case .podcast: router.land(on: .podcasts) { $0.podcastStack = [.episodePlayer] }
            case .video: router.land(on: .videos)
            default:
                router.opensLyrics = lyrics
                router.land(on: .music) { $0.musicStack = [.nowPlaying] }
            }
            return
        }
        switch route {
        case .home: router.land(on: nil)
        case .library: router.land(on: .music) { $0.musicStack = musicStack }
        case .radio: router.land(on: .radio)
        case .podcasts where runtime.podcastShow.flatMap { runtime.podcasts.library.subscription($0) }?.isBook == true:
            router.land(on: .audiobooks) { $0.bookStack = runtime.podcastShow.map { [.episodes($0)] } ?? [] }
        case .podcasts:
            router.land(on: .podcasts) { $0.podcastStack = runtime.podcastShow.map { [.episodes($0)] } ?? [] }
        case .audiobooks:
            router.land(on: .audiobooks) { $0.bookStack = runtime.podcastShow.map { [.episodes($0)] } ?? [] }
        case .videos: router.land(on: .videos)
        case .memos: router.land(on: .voiceMemos) { if runtime.memos.recorder.phase == .idle { $0.memoStack = [.list] } }
        case .photos:
            router.land(on: .photos) { $0.photoStack = photoStack(photo) }
        case .clock:
            router.land(on: .clock) { $0.clockStack = runtime.clockTab == 1 ? [.stopwatch, .timer] : [.stopwatch] }
        case .fitness:
            let fitness = Nano7FitnessModel.shared
            router.land(on: .fitness) {
                if fitness.isWorkingOut { $0.fitnessStack = [.run, .workout] }
                else if fitness.settings.walk.isOn { $0.fitnessStack = [.walk] }
            }
        case .settings:
            router.land(on: .settings) { if runtime.settingsPath.first == "face" { $0.settingsStack = [.face] } }
        }
    }

    /// Songs, albums, artists, playlists, genres, composers: ClioPod's order.
    private static let categories: [Nano7MusicCategory] = [.songs, .albums, .artists, .playlists, .genres, .composers]

    private var musicStack: [Nano7MusicRoute] {
        let trail = runtime.libraryTrail
        guard !trail.showSearch, !trail.categoryIsPreview, let index = trail.category,
              Self.categories.indices.contains(index) else { return [] }
        let list = Nano7MusicRoute.category(Self.categories[index])
        guard let drill = trail.drill, !drill.isPreview else { return [list] }
        if let entry = drill.source { return [list, .entry(entry)] }
        return drill.songs.isEmpty ? [list] : [list, .songs(title: drill.title, songs: drill.songs)]
    }

    private func photoStack(_ photo: PhotoAssetRef?) -> [Nano7PhotoRoute] {
        let library = runtime.photos
        let menu = library.menu
        var albumID: String?
        if menu.indices.contains(runtime.drafts.photoMenu), case let .album(album) = menu[runtime.drafts.photoMenu] {
            albumID = album.id
        }
        let grid = Nano7PhotoRoute.grid(albumID: albumID)
        guard let photo else { return [grid] }
        let list = menu.indices.contains(runtime.drafts.photoMenu) ? library.photos(in: menu[runtime.drafts.photoMenu])
            : library.allPhotos
        guard let index = list.firstIndex(where: { $0.id == photo.id }) else { return [grid] }
        return [grid, .photo(albumID: albumID, index: index)]
    }

    // MARK: nano 7 to ClioPod

    private func toClio(_ landing: FaceSwitch.Landing) {
        stopVideo()
        let lyrics = router.showsLyrics
        router.showsLyrics = false
        router.sheet = nil
        closeClioLayers()
        runtime.libraryTrail.showSearch = false
        if landing == .home {
            runtime.settingsPath = []
            runtime.route = .home
            return
        }
        if landing == .keep { return }
        guard landing == .samePage else {
            runtime.settingsPath = []
            runtime.route = .settings
            return
        }
        switch router.openApp {
        case nil: runtime.route = .home
        case .music: musicPage(lyrics: lyrics)
        case .radio: runtime.route = .radio
        case .podcasts:
            if router.podcastStack.last == .episodePlayer { nowPlaying(over: .podcasts) } else {
                runtime.route = .podcasts
                if case let .episodes(id)? = router.podcastStack.last { runtime.podcastShow = id } else { runtime.podcastShow = nil }
            }
        case .audiobooks:
            if router.bookStack.last == .episodePlayer { nowPlaying(over: .podcasts) } else {
                runtime.route = .audiobooks
                if case let .episodes(id)? = router.bookStack.last { runtime.podcastShow = id } else { runtime.podcastShow = nil }
            }
        case .voiceMemos: runtime.route = .memos
        case .videos: runtime.route = .videos
        case .photos: photoPage()
        case .clock:
            runtime.route = .clock
            runtime.clockTab = router.clockStack.contains(.timer) || router.clockStack.contains(.timerEnd) ? 1 : 0
        case .fitness: runtime.route = .fitness
        case .settings:
            runtime.route = .settings
            runtime.settingsPath = router.settingsStack.last == .face ? ["face"] : []
        }
    }

    private func nowPlaying(over route: ClioRoute, lyrics: Bool = false) {
        runtime.route = route
        guard runtime.playback.nowPlaying != nil else { return }
        runtime.opensLyrics = lyrics
        runtime.showNowPlaying = true
    }

    private func musicPage(lyrics: Bool) {
        let trail = runtime.libraryTrail
        trail.drill = nil
        trail.category = nil
        trail.categoryIsPreview = false
        var under: Nano7MusicCategory?
        for case let .category(c) in router.musicStack { under = c }
        trail.category = under.flatMap { Self.categories.firstIndex(of: $0) }
        runtime.libraryEntry = nil
        switch router.musicStack.last {
        case .nowPlaying?: return nowPlaying(over: .library, lyrics: lyrics)
        case .podcastPlayer?: return nowPlaying(over: .podcasts)
        case let .podcastEpisodes(id)?:
            runtime.podcastShow = id
            runtime.route = .podcasts
            return
        case .category(.podcasts)?:
            runtime.route = .podcasts
            return
        case let .entry(entry)?:
            trail.category = switch entry.kind {
            case .song: 0
            case .album: 1
            case .artist: 2
            case .playlist: 3
            }
            if entry.kind != .song { runtime.libraryEntry = entry }
        case let .songs(title, songs)? where trail.category != nil:
            trail.drill = ClioLibraryView.Drill(id: "nano:" + title, title: title, songs: songs, loading: false)
        default: break
        }
        runtime.route = .library
    }

    private func photoPage() {
        runtime.route = .photos
        let library = runtime.photos
        var album: String??
        var photo: Int?
        for step in router.photoStack {
            if case let .grid(id) = step { album = .some(id) }
            if case let .photo(id, index) = step { album = .some(id); photo = index }
        }
        guard let album else { return }
        let menu = library.menu
        let row = menu.firstIndex {
            if case let .album(a) = $0 { return a.id == album }
            return album == nil
        }
        guard let row else { return }
        runtime.drafts.photoMenu = row
        let list = library.photos(in: menu[row])
        if let photo, list.indices.contains(photo) {
            runtime.drafts.lastPhoto = list[photo]
            runtime.front.photo = list[photo]
        }
    }

    // MARK: Both

    /// A video keeps its place and stops: both faces open on the list of videos.
    private func stopVideo() {
        guard runtime.playback.source == .video else { return }
        runtime.playback.stopVideoPlayback()
    }

    private func closeClioLayers() {
        runtime.front.photo = nil
        runtime.front.showsVideo = false
        runtime.front.picksFiles = false
        runtime.front.moment = nil
        runtime.showNowPlaying = false
        runtime.showsLyrics = false
    }
}

// MARK: nano 6 and nano 7

extension FaceLanding {
    /// A page that needs a list still loading opens when the list is here.
    private static var later: Task<Void, Never>?
    private var six: NanoServices { .shared }
    private var store: PlayerOSStore { NanoServices.shared.store }

    private static func same(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        return a.trimmingCharacters(in: .whitespaces).compare(b.trimmingCharacters(in: .whitespaces), options: options) == .orderedSame
    }

    private static let settingsPairs: [([PlayerRoute], [Nano7SettingsRoute])] = [
        ([.settingsGeneral, .settingsFace], [.face]),
        ([.settingsGeneral], [.general]),
        ([.settingsGeneral, .settingsAbout], [.general, .about]),
        ([.settingsGeneral, .settingsWallpaper], [.general, .wallpaper]),
        ([.settingsGeneral, .settingsDateTime], [.general, .dateTime]),
        ([.settingsGeneral, .settingsDateTime, .settingsClockFace], [.general, .dateTime, .clockFace]),
        ([.settingsGeneral, .settingsLanguage], [.general, .language]),
        ([.settingsGeneral, .settingsAccessibility], [.general, .accessibility]),
        ([.settingsMusic], [.music]),
        ([.settingsRadio], [.radio]),
        ([.settingsPhotos], [.photos]),
    ]
    private static let radioPairs: [(PlayerRoute, Nano7RadioRoute)] = [
        (.radioLocalStations, .localStations), (.radioPresets, .favourites),
        (.radioTags, .tagged), (.radioHistory, .recent),
    ]
    private static let fitnessPairs: [([PlayerRoute], [Nano7FitnessRoute])] = [
        ([.fitnessPage(.walk)], [.walk]),
        ([.fitnessPage(.run)], [.run]),
        ([.fitnessPage(.run), .fitnessPage(.saved)], [.run, .myWorkouts]),
        ([.fitnessPage(.history)], [.history]),
        ([.fitnessPage(.history), .fitnessPage(.bests)], [.history, .bests]),
        ([.fitnessPage(.history), .fitnessPage(.totals)], [.history, .totals]),
    ]
    private static let fitnessSettings: [([PlayerRoute], [Nano7FitnessRoute])] = [
        ([.settingsFitness], [.settings]),
        ([.settingsFitness, .settingsPowerSong], [.settings, .runSettings, .powerSong]),
        ([.settingsFitness, .settingsWeight], [.settings, .personal, .weight]),
        ([.settingsFitness, .settingsCalibrationReset], [.settings, .resetCalibration]),
    ]

    /// The pair that shares the longest way with `stack`.
    private static func nearest<A: Equatable, B: Equatable>(_ stack: [A], in pairs: [([A], [B])]) -> [B] {
        var best: (depth: Int, other: [B]) = (0, [])
        for (mine, other) in pairs where mine.count > best.depth && stack.starts(with: mine) {
            best = (mine.count, other)
        }
        return best.other
    }

    private static func category(_ c: MusicCategory) -> Nano7MusicCategory? { Nano7MusicCategory(rawValue: c.rawValue) }
    private static func category(_ c: Nano7MusicCategory) -> MusicCategory? { MusicCategory(rawValue: c.rawValue) }

    // MARK: To nano 6

    private func toSix(_ landing: FaceSwitch.Landing) {
        let store = store
        guard !store.isScreenLocked else { return }
        store.closeContextualMenu()
        store.dismissInformationalOverlay()
        store.springBoard.isEditing = false
        store.systemScreen = nil
        six.refreshLibrary()
        switch landing {
        case .home: store.navigationStack = []
        case .settings: store.navigationStack = [.settings]
        case .keep: break
        case .samePage:
            router.opensLyrics = false
            router.showsLyrics = false
            let stack = sixStack()
            store.navigationStack = stack
        }
        if !store.navigationStack.isEmpty { store.isShowingFirstRunHint = false }
    }

    /// The shared player's Now Playing, as the nano 6 shows it.
    private var sixPlayer: PlayerRoute {
        .nowPlaying
    }

    private func sixStack() -> [PlayerRoute] {
        switch router.openApp {
        case nil, .videos: return []
        case .music: return sixMusic()
        case .radio:
            var stack: [PlayerRoute] = [.radio]
            for step in router.radioStack {
                if step == .menu { stack.append(.radioMenu) }
                if let pair = Self.radioPairs.first(where: { $0.1 == step }) { stack.append(pair.0) }
            }
            return stack
        case .podcasts: return sixShows(.podcasts, .podcast, router.podcastStack)
        case .audiobooks: return sixShows(.audiobooks, .audiobook, router.bookStack)
        case .voiceMemos: return router.memoStack.isEmpty ? [.voiceMemos] : [.voiceMemos, .voiceMemoList]
        case .photos: return sixPhotos()
        case .clock:
            let steps = router.clockStack
            store.clockTab = steps.contains(.timer) || steps.contains(.timerEnd) ? 2 : steps.contains(.stopwatch) ? 1 : 0
            return steps.last == .timerEnd ? [.clock, .timerEnd] : [.clock]
        case .fitness:
            let steps = router.fitnessStack
            if steps.first == .settings { return [.settings] + Self.nearest(steps, in: Self.fitnessSettings.map { ($0.1, $0.0) }) }
            return [.fitness] + Self.nearest(steps, in: Self.fitnessPairs.map { ($0.1, $0.0) })
        case .settings:
            return [.settings] + Self.nearest(router.settingsStack, in: Self.settingsPairs.map { ($0.1, $0.0) })
        }
    }

    private func sixShow(_ id: String, _ category: MusicCategory, _ kind: MediaKind) -> PlayerRoute? {
        guard let track = six.trackID(show: id),
              let group = store.catalog.groups(for: category).first(where: { $0.trackIDs.contains(track) }) else { return nil }
        return .musicTracks(.collection(kind, group.id))
    }

    private func sixShows(_ category: MusicCategory, _ kind: MediaKind, _ steps: [Nano7PodcastRoute]) -> [PlayerRoute] {
        var stack: [PlayerRoute] = [.musicList(category)]
        for step in steps {
            switch step {
            case let .episodes(id): if let show = sixShow(id, category, kind) { stack.append(show) }
            case .episodePlayer: stack.append(sixPlayer)
            }
        }
        return stack
    }

    private func sixPhotos() -> [PlayerRoute] {
        var album: String??
        var photo: Int?
        for step in router.photoStack {
            if case let .grid(id) = step { album = .some(id) }
            if case let .photo(id, index) = step { album = .some(id); photo = index }
        }
        guard let album else { return [.photos] }
        let library = runtime.photos
        guard !library.allPhotos.isEmpty else { return [.photos] }
        six.takePhotos()
        let mine = store.photoLibrary
        let row = library.menu.first {
            if case let .album(a) = $0 { return a.id == album }
            return album == nil
        }
        var stack: [PlayerRoute] = [.photos]
        if let album, let i = mine.visibleAlbums.firstIndex(where: { $0.album.id == album }) {
            stack.append(.photosCollection(.album(i)))
        } else {
            stack.append(.photosCollection(.all))
        }
        let list = row.map { library.photos(in: $0) } ?? library.allPhotos
        if let photo, list.indices.contains(photo), let i = mine.photos.firstIndex(where: { $0.id == list[photo].id }) {
            stack.append(.photoDetail(i))
        }
        return stack
    }

    private func sixMusic() -> [PlayerRoute] {
        let steps = router.musicStack
        let (stack, whole) = sixMusic(steps)
        let browses = steps.contains { if case .category = $0 { true } else { false } }
        let backend = runtime.accounts.current
        if browses, backend.access == .ready, store.appleMusicLibrary.tracks.isEmpty {
            // The lists fill in place; a page inside one opens once its songs are here.
            let six = six
            let load = Task { await six.loadAppleMusicIfAllowed() }
            if !whole {
                Self.later = Task {
                    await load.value
                    guard !Task.isCancelled, store.navigationStack == stack else { return }
                    store.navigationStack = sixMusic(steps).stack
                }
            }
        }
        return stack
    }

    /// `whole` is false when a page had no match in the nano 6's lists.
    private func sixMusic(_ steps: [Nano7MusicRoute]) -> (stack: [PlayerRoute], whole: Bool) {
        let catalog = store.catalog
        var stack: [PlayerRoute] = [.musicMenu]
        var under: Nano7MusicCategory?
        var whole = true
        func group(_ list: [LibraryGroup], _ title: String, artist: String? = nil) -> LibraryGroup? {
            let named = list.filter { Self.same($0.title, title) }
            return named.first { Self.same($0.subtitle, artist) } ?? named.first
        }
        for step in steps {
            switch step {
            case let .category(c):
                under = c
                if c == .nowPlaying { stack.append(sixPlayer) }
                else if let mine = Self.category(c) { stack.append(.musicList(mine)) }
            case .nowPlaying, .podcastPlayer:
                stack.append(sixPlayer)
            case let .podcastEpisodes(id):
                let book = under == .audiobooks
                if let show = sixShow(id, book ? .audiobooks : .podcasts, book ? .audiobook : .podcast) { stack.append(show) }
            case let .entry(e):
                switch e.kind {
                case .album:
                    if let g = group(catalog.albums, e.title, artist: e.artist) { stack.append(.musicTracks(.album(g.id))) } else { whole = false }
                case .artist:
                    if let g = group(catalog.artists, e.title) { stack.append(.musicAlbums(.artist(g.id))) } else { whole = false }
                case .playlist:
                    if let g = catalog.playlists.first(where: { $0.id == e.id || $0.id == "am-" + e.id }) ?? group(catalog.playlists, e.title) {
                        stack.append(.musicTracks(.playlist(g.id)))
                    } else { whole = false }
                case .song: break
                }
            case let .groups(title, _):
                if under == .genres {
                    if let g = group(catalog.genres, title) { stack.append(.musicAlbums(.genre(g.id))) } else { whole = false }
                } else if under == .composers {
                    if let g = group(catalog.composers, title) { stack.append(.musicTracks(.composer(g.id))) } else { whole = false }
                }
            case let .songs(title, songs):
                if under == .composers {
                    if case .musicTracks(.composer)? = stack.last { break }
                    if let g = group(catalog.composers, title) { stack.append(.musicTracks(.composer(g.id))) } else { whole = false }
                } else if under == .genres, songs.contains(where: { Self.same($0.genre, title) }) || group(catalog.genres, title) != nil {
                    if let g = group(catalog.genres, title) { stack.append(.musicAlbums(.genre(g.id))) } else { whole = false }
                } else if let first = songs.first, songs.allSatisfy({ Self.same($0.album, title) }) {
                    if let g = group(catalog.albums, title, artist: first.artist) { stack.append(.musicTracks(.album(g.id))) } else { whole = false }
                } else if under != .genres, let g = group(catalog.artists, title) {
                    stack.append(.musicTracks(.artist(g.id)))
                }
            case .genius, .savedGenius, .geniusSeedPicker, .playlistAdd: break
            }
        }
        return (stack, whole)
    }

    // MARK: From nano 6

    private func fromSix() {
        let steps = store.navigationStack
        if store.timer.isRinging {
            NanoAssetLoader.shared.stopSound()
            store.timer.cancel()
        }
        router.showsLyrics = false
        router.opensLyrics = false
        guard let first = steps.first else { return router.land(on: nil) }
        let rest = Array(steps.dropFirst())
        switch first {
        case .nowPlaying, .nowPlayingAlbum, .iphoneRemote:
            landOnPlayer()
        case .musicMenu, .musicList, .musicAlbums, .musicTracks, .genius, .playlistAdd, .playlistPick:
            fromSixMusic(steps)
        case .radio, .radioMenu, .radioLocalStations, .radioPresets, .radioTags, .radioHistory, .radioBandSelection, .radioHDPrograms:
            var stack: [Nano7RadioRoute] = []
            for step in steps {
                if step == .radioMenu { stack = [.menu] }
                if let pair = Self.radioPairs.first(where: { $0.0 == step }) { stack = [.menu, pair.1] }
            }
            router.land(on: .radio) { $0.radioStack = stack }
        case .voiceMemos, .voiceMemoList, .voiceMemo, .voiceMemoLabel:
            router.land(on: .voiceMemos) { $0.memoStack = steps.contains(.voiceMemoList) ? [.list] : [] }
        case .photos, .photosCollection, .photoDetail:
            six.takePhotos()
            let stack = sevenPhotos(steps)
            router.land(on: .photos) { $0.photoStack = stack }
        case .clock, .timerEnd, .lapSummary:
            var stack: [Nano7ClockRoute] = switch store.clockTab {
            case 1: [.stopwatch]
            case 2: [.stopwatch, .timer]
            default: []
            }
            if steps.last == .timerEnd { stack = [.stopwatch, .timer, .timerEnd] }
            router.land(on: .clock) { $0.clockStack = stack }
        case .fitness, .fitnessPage, .fitnessGoals, .fitnessCalibration:
            let stack = Self.nearest(first == .fitness ? rest : steps, in: Self.fitnessPairs)
            router.land(on: .fitness) { $0.fitnessStack = stack }
        default:
            let path = first == .settings ? rest : steps
            if path.first == .settingsFitness {
                let stack = Self.nearest(path, in: Self.fitnessSettings)
                return router.land(on: .fitness) { $0.fitnessStack = stack }
            }
            var stack = Self.nearest(path, in: Self.settingsPairs)
            if path.last == .settingsFace { stack = [.face] }
            router.land(on: .settings) { $0.settingsStack = stack }
        }
    }

    private func landOnPlayer() {
        let playback = runtime.playback
        switch playback.source {
        case .radio where playback.nowPlaying != nil: router.land(on: .radio)
        case .podcast where playback.playsBook: router.land(on: .audiobooks) { $0.bookStack = [.episodePlayer] }
        case .podcast: router.land(on: .podcasts) { $0.podcastStack = [.episodePlayer] }
        default: router.land(on: .music) { $0.musicStack = [.nowPlaying] }
        }
    }

    private func sevenPhotos(_ steps: [PlayerRoute]) -> [Nano7PhotoRoute] {
        let mine = store.photoLibrary, library = runtime.photos
        var stack: [Nano7PhotoRoute] = []
        var album: String?
        for step in steps {
            switch step {
            case let .photosCollection(c):
                if c == .events { continue }
                album = nil
                if case let .album(i) = c, mine.visibleAlbums.indices.contains(i) { album = mine.visibleAlbums[i].album.id }
                stack = [.grid(albumID: album)]
            case let .photoDetail(i):
                if stack.isEmpty { stack = [.grid(albumID: nil)] }
                guard mine.photos.indices.contains(i) else { break }
                let row = library.menu.first {
                    if case let .album(a) = $0 { return a.id == album }
                    return album == nil
                }
                let list = row.map { library.photos(in: $0) } ?? library.allPhotos
                if let index = list.firstIndex(where: { $0.id == mine.photos[i].id }) {
                    stack.append(.photo(albumID: album, index: index))
                }
            default: break
            }
        }
        return stack
    }

    private func fromSixMusic(_ steps: [PlayerRoute]) {
        let catalog = store.catalog
        var under: MusicCategory?
        for case let .musicList(c) in steps { under = c; break }
        if under == .podcasts || under == .audiobooks || under == .itunesU {
            var stack: [Nano7PodcastRoute] = []
            for step in steps {
                if case let .musicTracks(scope) = step, let show = six.show(of: catalog.tracks(in: scope)) { stack.append(.episodes(show)) }
                if step == .iphoneRemote || step == .nowPlaying { stack.append(.episodePlayer) }
            }
            if under == .audiobooks { router.land(on: .audiobooks) { $0.bookStack = stack } }
            else { router.land(on: .podcasts) { $0.podcastStack = stack } }
            return
        }
        let library = runtime.accounts.library
        let (stack, whole) = sevenMusic(steps)
        router.land(on: .music) { $0.musicStack = stack }
        guard !whole, runtime.accounts.current.access == .ready else { return }
        library.activate()
        Self.later = Task {
            _ = await library.songs()
            for _ in 0..<30 where !library.hasSideLists { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled, router.openApp == .music, router.musicStack == stack else { return }
            router.musicStack = sevenMusic(steps).stack
        }
    }

    private func sevenMusic(_ steps: [PlayerRoute]) -> (stack: [Nano7MusicRoute], whole: Bool) {
        let catalog = store.catalog
        let library = runtime.accounts.library
        let imported = ImportedSongStore.shared.library
        var stack: [Nano7MusicRoute] = []
        var whole = true
        func entries(_ tracks: [MusicTrack]) -> [MusicEntry] {
            let all = library.index.songs.isEmpty ? imported.entries : library.index.songs
            let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return tracks.compactMap { byID[$0.id.hasPrefix("am-") ? String($0.id.dropFirst(3)) : $0.id] }
        }
        func add(_ route: Nano7MusicRoute?) {
            if let route { stack.append(route) } else { whole = false }
        }
        func songs(_ title: String, _ tracks: [MusicTrack]) -> Nano7MusicRoute? {
            let list = entries(tracks)
            return list.isEmpty ? nil : .songs(title: title, songs: list)
        }
        func artist(_ id: String) -> Nano7MusicRoute? {
            let title = catalog.title(of: MusicAlbumScope.artist(id))
            let known = library.artists + PlayerLibraryMerge.importedArtists(imported, excluding: Set(library.artists.map(\.title)))
            if let e = known.first(where: { Self.same($0.title, title) }) { return .entry(e) }
            return songs(title, catalog.tracks(in: .artist(id)))
        }
        for step in steps {
            switch step {
            case let .musicList(c):
                if let theirs = Self.category(c) { stack.append(.category(theirs)) }
            case .nowPlaying, .nowPlayingAlbum:
                if stack.last != .nowPlaying { stack.append(.nowPlaying) }
            case .iphoneRemote:
                stack.append(runtime.playback.source == .podcast ? .podcastPlayer : .nowPlaying)
            case let .musicAlbums(.artist(id)):
                add(artist(id))
            case let .musicAlbums(.genre(id)):
                let title = catalog.title(of: MusicAlbumScope.genre(id))
                if let g = library.index.genres.first(where: { Self.same($0.title, title) }) {
                    stack.append(.groups(title: g.title, groups: PlayerMusicBrowse.artists(in: library.index.browseGroup(g), unknownArtist: "Unknown Artist")))
                } else {
                    add(songs(title, catalog.songs.filter { Self.same($0.genre, id) }))
                }
            case let .musicTracks(scope):
                let title = catalog.title(of: scope)
                let tracks = catalog.tracks(in: scope)
                switch scope {
                case .allSongs: stack.append(.category(.songs))
                case .artist(let id): add(artist(id))
                case .album:
                    let named = library.albums.filter { Self.same($0.title, title) }
                    if let e = named.first(where: { Self.same($0.artist, tracks.first?.artist) }) ?? named.first { stack.append(.entry(e)) }
                    else { add(songs(title, tracks)) }
                case let .playlist(id):
                    let known = library.playlists + imported.playlistEntries
                    if let e = known.first(where: { $0.id == id || "am-" + $0.id == id }) ?? known.first(where: { Self.same($0.title, title) }) {
                        stack.append(.entry(e))
                    } else { add(songs(title, tracks)) }
                case .composer, .collection:
                    add(songs(title, tracks))
                }
            default: break
            }
        }
        return (stack, whole)
    }
}
