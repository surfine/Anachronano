import AppIntents
import CoreSpotlight
import NanoOnWatchCore
#if CLIO_CARPLAY
import CarPlay
#endif
import UIKit

// What the Music app offers outside its own screens, done the same way:
// Home Screen quick actions (touch and hold the icon), and Spotlight results
// for your stations and podcast shows that play when tapped.

// MARK: - Home Screen quick actions

@MainActor
enum ClioQuickActions {
    enum Kind: String {
        case recent = "me.aaronlau.ClioPod.recent"
        case station = "me.aaronlau.ClioPod.station"
        case podcast = "me.aaronlau.ClioPod.podcast"
        case shuffle = "me.aaronlau.ClioPod.shuffle"
    }

    /// A quick action that launched the app; run once the runtime has started.
    static var pending: String?

    /// Rebuilt each time ClioPod leaves the screen, so the subtitles name what
    /// played last, as in the Music app.
    static func refresh() {
        UIApplication.shared.shortcutItems = items()
    }

    static func items() -> [UIApplicationShortcutItem] {
        let played = ClioQuickplay.shared.items
            .filter { $0.lastPlayed > .distantPast }
            .sorted { $0.lastPlayed > $1.lastPlayed }
        var list: [UIApplicationShortcutItem] = []
        let recent = played.first
        if let recent {
            list.append(item(.recent, String(localized: "Play Most Recent"), detail(recent), "play.circle"))
        }
        if let station = played.first(where: { if case .station = $0.content { true } else { false } }),
           station.id != recent?.id {
            list.append(item(.station, String(localized: "Play Last Station"), station.title,
                             "dot.radiowaves.left.and.right"))
        }
        if let show = played.first(where: { if case .podcast = $0.content { true } else { false } }),
           show.id != recent?.id {
            list.append(item(.podcast, String(localized: "Latest Episode"), show.title, "mic"))
        }
        list.append(item(.shuffle, String(localized: "Shuffle All"), nil, "shuffle"))
        return list
    }

    private static func detail(_ item: ClioQuickplayItem) -> String {
        [item.subtitle, item.title].filter { !$0.isEmpty }.joined(separator: " – ")
    }

    private static func item(_ kind: Kind, _ title: String, _ subtitle: String?, _ symbol: String) -> UIApplicationShortcutItem {
        UIApplicationShortcutItem(type: kind.rawValue, localizedTitle: title, localizedSubtitle: subtitle,
                                  icon: UIApplicationShortcutIcon(systemImageName: symbol))
    }

    static func performPending() async {
        #if DEBUG
        if let debug = UserDefaults.standard.string(forKey: "clioQuickAction") { pending = "me.aaronlau.ClioPod." + debug }
        #endif
        guard let type = pending else { return }
        pending = nil
        _ = await perform(type)
    }

    @discardableResult
    static func perform(_ type: String) async -> Bool {
        guard let kind = Kind(rawValue: type) else { return false }
        let runtime = ClioRuntime.shared
        let played = ClioQuickplay.shared.items
            .filter { $0.lastPlayed > .distantPast }
            .sorted { $0.lastPlayed > $1.lastPlayed }
        switch kind {
        case .recent:
            guard let item = played.first else { return false }
            runtime.playQuickplay(item)
        case .station:
            guard let item = played.first(where: { if case .station = $0.content { true } else { false } }) else { return false }
            runtime.playQuickplay(item)
        case .podcast:
            guard let item = played.first(where: { if case .podcast = $0.content { true } else { false } }) else { return false }
            runtime.playQuickplay(item)
        case .shuffle:
            await runtime.shuffleAll()
            if runtime.playback.nowPlaying == nil, !runtime.playback.isStarting {
                runtime.route = .library
            } else {
                runtime.showNowPlaying = true
            }
        }
        return true
    }
}

class ClioAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        #if CLIO_CARPLAY
        // The car (and HomeView) gets the CarPlay templates, not the phone UI.
        // Info.plist must name the same scene (project.yml, "CarPlay scene"):
        // SwiftUI drops a delegate given only here, and CarPlay ends the app.
        if session.role == .carTemplateApplication {
            let configuration = UISceneConfiguration(name: "CarPlay", sessionRole: session.role)
            configuration.delegateClass = ClioCarPlaySceneDelegate.self
            return configuration
        }
        #endif
        if let item = options.shortcutItem { ClioQuickActions.pending = item.type }
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = ClioSceneDelegate.self
        return configuration
    }
}

final class ClioSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(_ windowScene: UIWindowScene,
                     performActionFor shortcutItem: UIApplicationShortcutItem) async -> Bool {
        await ClioQuickActions.perform(shortcutItem.type)
    }
}

// MARK: - Spotlight

#if !PUBLIC_EDITION
extension PlayerRadioStationEntity: IndexedEntity {}

/// A podcast show you follow, for Spotlight, Siri and Shortcuts.
struct ClioPodcastShowEntity: AppEntity, IndexedEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Podcast Show")
    static let defaultQuery = ClioPodcastShowQuery()

    let id: String
    let title: String
    let author: String

    init(_ subscription: PodcastSubscription) {
        id = subscription.id
        title = subscription.title
        author = subscription.author
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)",
                              subtitle: author.isEmpty ? nil : "\(author)",
                              image: .init(systemName: "mic"))
    }
}

struct ClioPodcastShowQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [ClioPodcastShowEntity] {
        let wanted = Set(identifiers)
        return await MainActor.run {
            PlayerPodcastModel.shared.library.subscriptions.filter { wanted.contains($0.id) }.map(ClioPodcastShowEntity.init)
        }
    }

    func suggestedEntities() async throws -> [ClioPodcastShowEntity] {
        await MainActor.run { PlayerPodcastModel.shared.library.subscriptions.map(ClioPodcastShowEntity.init) }
    }

    func entities(matching string: String) async throws -> [ClioPodcastShowEntity] {
        await MainActor.run {
            PlayerPodcastModel.shared.library.subscriptions
                .filter { $0.title.localizedCaseInsensitiveContains(string) || $0.author.localizedCaseInsensitiveContains(string) }
                .map(ClioPodcastShowEntity.init)
        }
    }
}

/// Tapping a station in Spotlight opens ClioPod on Radio and plays it.
struct ClioOpenStationIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Station"
    static let description = IntentDescription("Open Radio in ClioPod and play the station.")

    @Parameter(title: "Station")
    var target: PlayerRadioStationEntity

    init() {}

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            let runtime = ClioRuntime.shared
            runtime.playRadio(target.station)
            runtime.route = .radio
        }
        return .result()
    }
}

/// Tapping a show in Spotlight opens ClioPod on Podcasts and plays its newest episode.
struct ClioOpenPodcastShowIntent: OpenIntent {
    static let title: LocalizedStringResource = "Open Podcast Show"
    static let description = IntentDescription("Open Podcasts in ClioPod and play the newest episode of the show.")

    @Parameter(title: "Show")
    var target: ClioPodcastShowEntity

    init() {}

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            ClioRuntime.shared.playQuickplay(ClioQuickplayItem(
                content: .podcast(feed: target.id, title: target.title, author: target.author, artwork: nil)))
        }
        return .result()
    }
}

@MainActor
enum ClioSpotlight {
    private static let key = "clioSpotlight.v1"

    /// Indexes the stations and shows when the set has changed since last time.
    static func refresh() async {
        guard !ClioDebug.isDemo else { return }
        let stations = ClioRuntime.shared.radioStations().map(PlayerRadioStationEntity.init(station:))
        let shows = PlayerPodcastModel.shared.library.subscriptions.map(ClioPodcastShowEntity.init)
        let signature = (stations.map { "s\($0.id)\($0.station.name)" } + shows.map { "p\($0.id)\($0.title)" })
            .joined(separator: "|")
        guard UserDefaults.standard.string(forKey: key) != signature else { return }
        let index = CSSearchableIndex.default()
        do {
            try await index.deleteAppEntities(ofType: PlayerRadioStationEntity.self)
            try await index.deleteAppEntities(ofType: ClioPodcastShowEntity.self)
            if !stations.isEmpty { try await index.indexAppEntities(stations) }
            if !shows.isEmpty { try await index.indexAppEntities(shows) }
            UserDefaults.standard.set(signature, forKey: key)
        } catch {
            // Spotlight is best effort; try again next time ClioPod leaves the screen.
        }
    }
}
#else
@MainActor
enum ClioSpotlight {
    static func refresh() async {}
}
#endif
