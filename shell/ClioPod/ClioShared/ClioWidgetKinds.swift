import Foundation
import NanoOnWatchCore
#if canImport(WidgetKit)
import WidgetKit
#endif
#if os(iOS)
import AVFAudio
#endif

/// The widgets that follow what plays, reloaded together. Their kinds carry the
/// edition, so the App Store edition's widgets and this edition's widgets can
/// both sit on one home screen.
nonisolated enum ClioWidgetKinds {
    static let lyrics = AppIdentity.lyricsWidgetKind
    static let moments = AppIdentity.momentsWidgetKind
    static let nowPlayingLock = AppIdentity.nowPlayingLockWidgetKind
    static let quickplayLock = AppIdentity.quickplayLockWidgetKind

    static func reloadNowPlaying() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: AppIdentity.widgetKind)
        WidgetCenter.shared.reloadTimelines(ofKind: nowPlayingLock)
        WidgetCenter.shared.reloadTimelines(ofKind: lyrics)
        #endif
    }
}

/// Song lyrics are never shown on a car's screen (CarPlay's rules for audio
/// apps, parked or not). A widget can't tell StandBy from a car, so while the
/// sound goes to a car the widgets are given no lyrics at all.
nonisolated enum ClioCarScreen {
    static var inUse: Bool {
        #if os(iOS)
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .carAudio }
        #else
        false
        #endif
    }
}

/// The saved moments the Moments widget chooses from, in the App Group.
nonisolated enum ClioMomentShelf {
    private static let key = "cliopod.moments.shelf.v1"
    private static var defaults: UserDefaults? { UserDefaults(suiteName: AppIdentity.appGroupID) }

    static func save(_ moments: [ClioMoment]) {
        let digests = moments.map(ClioMomentDigest.init)
        guard digests != load() else { return }
        defaults?.set(try? JSONEncoder().encode(digests), forKey: key)
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadTimelines(ofKind: ClioWidgetKinds.moments)
        #endif
    }

    static func load() -> [ClioMomentDigest] {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode([ClioMomentDigest].self, from: $0) } ?? []
    }

    static func url(for id: String) -> URL? {
        URL(string: "\(AppIdentity.urlScheme)://moment?id=\(id)")
    }

    static func id(from url: URL) -> String? {
        guard url.scheme == AppIdentity.urlScheme, url.host == "moment" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
    }
}
