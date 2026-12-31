#if CLIO_CARPLAY && os(iOS)
import CarPlay
import NanoOnWatchCore
import UIKit

/// CarPlay audio app, also what HomeView shows for ClioPod (Apple runs a
/// CarPlay audio app's templates on HomeView without changes).
///
/// Follows the CarPlay audio guidance: a tab bar of browsable lists, one tap
/// plays and opens the system Now Playing screen, nothing to read while
/// driving (no lyrics, no booklet, no settings). Every row has its cover. Four tabs: QuickPlay, music
/// (albums, then songs), radio and podcasts. Now Playing adds one button,
/// Save This Moment.
///
/// Needs `com.apple.developer.carplay-audio`. Simulator builds carry it in
/// ClioPod-Simulator.entitlements so the CarPlay window can be tested. Only Debug
/// builds compile this file; Release gets it after Apple approves the request.
final class ClioCarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPTabBarTemplateDelegate {
    private var interfaceController: CPInterfaceController?
    private var tabs: CPTabBarTemplate?
    /// The albums on screen, so a library read that changes nothing leaves the
    /// list (and the driver's place in it) alone.
    private var shownAlbums: [String] = []

    // MARK: Scene

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        self.interfaceController = interfaceController
        let tabBar = CPTabBarTemplate(templates: [quickPlayTab(), musicTab(), radioTab(), podcastsTab()])
        tabBar.delegate = self
        tabs = tabBar
        interfaceController.setRootTemplate(tabBar, animated: false, completion: nil)
        configureNowPlaying()
        followLibrary()
        // Opened from the car, the phone may never show its own window, and that
        // window is what starts ClioPod and reads the library otherwise.
        Task { @MainActor [weak self] in
            let runtime = ClioRuntime.shared
            runtime.accounts.library.refresh()
            await runtime.start()
            guard let self else { return }
            self.list(Tab.quickPlay)?.updateSections(self.quickPlaySections())
            self.list(Tab.radio)?.updateSections(self.radioSections())
            self.list(Tab.podcasts)?.updateSections(self.podcastSections())
        }
    }

    private func list(_ tab: String) -> CPListTemplate? {
        tabs?.templates.lazy.compactMap { $0 as? CPListTemplate }.first { $0.userInfo as? String == tab }
    }

    /// Keeps the music tab in step with the library while the car is connected:
    /// it says it is loading, then shows the albums.
    private func followLibrary() {
        guard let list = list(Tab.music) else { return }
        let library = ClioRuntime.shared.accounts.library
        withObservationTracking {
            let albums = library.albums.map(\.id)
            let title = library.isRefreshing || !library.hasPublished ? String(localized: "Loading…") : String(localized: "No songs yet")
            if list.emptyViewTitleVariants != [title] { list.emptyViewTitleVariants = [title] }
            if albums != shownAlbums {
                shownAlbums = albums
                list.updateSections(musicSections())
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.followLibrary() }
        }
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        self.interfaceController = nil
        tabs = nil
        shownAlbums = []
    }

    /// Lists are rebuilt when their tab is chosen, so what was played or
    /// subscribed on the phone shows up without reconnecting.
    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        guard let list = selectedTemplate as? CPListTemplate else { return }
        switch list.userInfo as? String {
        case Tab.quickPlay: list.updateSections(quickPlaySections())
        case Tab.music: list.updateSections(musicSections())
        case Tab.radio: list.updateSections(radioSections())
        case Tab.podcasts: list.updateSections(podcastSections())
        default: break
        }
    }

    private enum Tab {
        static let quickPlay = "quickplay"
        static let music = "music"
        static let radio = "radio"
        static let podcasts = "podcasts"
    }

    private static var limit: Int { CPListTemplate.maximumItemCount }

    // MARK: Tabs

    private func quickPlayTab() -> CPListTemplate {
        let list = CPListTemplate(title: String(localized: "QuickPlay"), sections: quickPlaySections())
        list.tabImage = UIImage(systemName: "snowflake")
        list.userInfo = Tab.quickPlay
        list.emptyViewTitleVariants = [String(localized: "Nothing here yet")]
        list.emptyViewSubtitleVariants = [String(localized: "What you play on iPhone shows up here.")]
        return list
    }

    private func quickPlaySections() -> [CPListSection] {
        let runtime = ClioRuntime.shared
        let quickplay = ClioQuickplay.shared
        let items = Array((quickplay.pins + quickplay.history).prefix(Self.limit))
        guard !items.isEmpty else { return [] }
        // The first covers side by side, one glance and one tap; the rest are
        // rows. Fewer than three would leave the row half empty.
        let across = items.count >= 3 ? Array(items.prefix(CPMaximumNumberOfGridImages)) : []
        let rows = items.dropFirst(across.count).map { item in
            row(item.title, item.subtitle.isEmpty ? nil : item.subtitle, cover: item.content) { runtime.playQuickplay(item) }
        }
        var list: [any CPListTemplateItem] = rows
        if !across.isEmpty { list.insert(coverRow(across), at: 0) }
        return [CPListSection(items: list)]
    }

    private func coverRow(_ items: [ClioQuickplayItem]) -> CPListImageRowItem {
        let side = CPListImageRowItemRowElement.maximumImageSize.width
        let elements = items.map { item in
            CPListImageRowItemRowElement(image: ClioCarPlayCovers.standIn(seed: ClioCarPlayCovers.seed(for: item.content), side: side),
                                         title: item.title, subtitle: nil)
        }
        let row = CPListImageRowItem(text: nil, elements: elements, allowsMultipleLines: false)
        row.listImageRowHandler = { [weak self] _, index, completion in
            Task { @MainActor in
                if items.indices.contains(index) {
                    ClioRuntime.shared.playQuickplay(items[index])
                    self?.showNowPlaying()
                }
                completion()
            }
        }
        Task { @MainActor in
            for (item, element) in zip(items, elements) {
                if let image = await ClioCarPlayCovers.image(for: item.content, side: side) { element.image = image }
            }
        }
        return row
    }

    private func musicTab() -> CPListTemplate {
        let list = CPListTemplate(title: String(localized: "music"), sections: musicSections())
        list.tabImage = UIImage(systemName: "music.note")
        list.userInfo = Tab.music
        list.emptyViewTitleVariants = [String(localized: "Loading…")]
        return list
    }

    private func musicSections() -> [CPListSection] {
        let runtime = ClioRuntime.shared
        // Some cars show only twelve rows: what is played most comes first.
        let albums = Array(runtime.accounts.library.albums.enumerated()
            .sorted { ($0.element.playCount ?? 0, -$0.offset) > ($1.element.playCount ?? 0, -$1.offset) }
            .map(\.element).prefix(Self.limit))
        let rows: [CPListItem] = albums.map { album in
            let item = CPListItem(text: album.title, detailText: album.artist.isEmpty ? nil : album.artist)
            item.accessoryType = .disclosureIndicator
            Self.setCover(.music(album), on: item)
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    await self?.openAlbum(album)
                    completion()
                }
            }
            return item
        }
        return rows.isEmpty ? [] : [CPListSection(items: rows, header: String(localized: "albums"), sectionIndexTitle: nil)]
    }

    /// An album's songs; the first row plays the album from the top.
    @MainActor
    private func openAlbum(_ album: MusicEntry) async {
        let runtime = ClioRuntime.shared
        let songs = ((try? await runtime.accounts.current.children(of: album)) ?? []).filter { $0.kind == .song }
        let capped = Array(songs.prefix(Self.limit - 1))
        var rows: [CPListItem] = []
        if !capped.isEmpty {
            rows.append(row(String(localized: "Play album"), nil) { runtime.play(songs, startAt: 0) })
        }
        rows += capped.enumerated().map { index, song in
            row(song.title, song.artist) { runtime.play(songs, startAt: index) }
        }
        let list = CPListTemplate(title: album.title, sections: rows.isEmpty ? [] : [CPListSection(items: rows)])
        list.emptyViewTitleVariants = [String(localized: "No songs yet")]
        interfaceController?.pushTemplate(list, animated: true, completion: nil)
    }

    private func radioTab() -> CPListTemplate {
        let list = CPListTemplate(title: String(localized: "radio"), sections: radioSections())
        list.tabImage = UIImage(systemName: "dot.radiowaves.left.and.right")
        list.userInfo = Tab.radio
        list.emptyViewTitleVariants = [String(localized: "No stations yet")]
        // A car screen may say what is missing, never ask to pick up the phone.
        list.emptyViewSubtitleVariants = [String(localized: "Stations you add on iPhone show up here.")]
        return list
    }

    private func radioSections() -> [CPListSection] {
        let runtime = ClioRuntime.shared
        let stations = Array(runtime.radioStations().prefix(Self.limit))
        let rows = stations.map { station in
            let detail = station.fmFrequency.map { String(format: "FM %.1f", $0) } ?? station.codec
            return row(station.name, detail, cover: .station(station)) { runtime.playRadio(station) }
        }
        return rows.isEmpty ? [] : [CPListSection(items: rows)]
    }

    private func podcastsTab() -> CPListTemplate {
        let list = CPListTemplate(title: String(localized: "podcasts"), sections: podcastSections())
        list.tabImage = UIImage(systemName: "mic")
        list.userInfo = Tab.podcasts
        list.emptyViewTitleVariants = [String(localized: "No subscriptions yet")]
        return list
    }

    private func podcastSections() -> [CPListSection] {
        let shows = Array(ClioRuntime.shared.podcasts.library.sorted.prefix(Self.limit))
        let rows: [CPListItem] = shows.map { show in
            let item = CPListItem(text: show.title, detailText: show.author.isEmpty ? nil : show.author)
            item.accessoryType = .disclosureIndicator
            Self.setCover(.podcast(show), on: item)
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    self?.openShow(show)
                    completion()
                }
            }
            return item
        }
        return rows.isEmpty ? [] : [CPListSection(items: rows)]
    }

    /// A show's episodes, newest first.
    @MainActor
    private func openShow(_ show: PodcastSubscription) {
        let runtime = ClioRuntime.shared
        let episodes = Array(show.episodes.reversed().prefix(Self.limit))
        let rows = episodes.map { episode in
            row(episode.title, episode.duration.map { ClioTime.playback($0) }) {
                runtime.playPodcast(episode, in: show.id)
            }
        }
        let list = CPListTemplate(title: show.title, sections: rows.isEmpty ? [] : [CPListSection(items: rows)])
        list.emptyViewTitleVariants = [String(localized: "No episodes yet")]
        interfaceController?.pushTemplate(list, animated: true, completion: nil)
    }

    // MARK: Now Playing

    /// One extra button on the system Now Playing screen: Save This Moment,
    /// the same action as on iPhone, Apple Watch and in Control Center.
    private func configureNowPlaying() {
        let image = UIImage(systemName: "bookmark") ?? UIImage()
        let save = CPNowPlayingImageButton(image: image) { _ in
            Task { @MainActor in
                let runtime = ClioRuntime.shared
                if let saved = await runtime.saveMoment() {
                    runtime.toast = String(localized: "Kept: \(ClioMomentText.name(saved))")
                }
            }
        }
        CPNowPlayingTemplate.shared.updateNowPlayingButtons([save])
    }

    // MARK: Rows

    /// A row that plays something and then shows Now Playing.
    private func row(_ text: String, _ detail: String?, cover: ClioQuickplayItem.Content? = nil,
                     play: @escaping @MainActor () -> Void) -> CPListItem {
        let item = CPListItem(text: text, detailText: detail)
        if let cover { Self.setCover(cover, on: item) }
        item.handler = { [weak self] _, completion in
            Task { @MainActor in
                play()
                self?.showNowPlaying()
                completion()
            }
        }
        return item
    }

    private static func setCover(_ content: ClioQuickplayItem.Content, on item: CPListItem) {
        let side = CPListItem.maximumImageSize.width
        item.setImage(ClioCarPlayCovers.standIn(seed: ClioCarPlayCovers.seed(for: content), side: side))
        Task { @MainActor [weak item] in
            if let image = await ClioCarPlayCovers.image(for: content, side: side) { item?.setImage(image) }
        }
    }

    @MainActor
    private func showNowPlaying() {
        guard let interfaceController,
              interfaceController.topTemplate !== CPNowPlayingTemplate.shared else { return }
        interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }
}
#endif
