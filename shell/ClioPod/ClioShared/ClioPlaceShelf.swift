import Foundation
import NanoOnWatchCore
import Observation
#if os(watchOS)
import WatchKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Where each device stopped, in the person's own iCloud (key-value storage).
/// No server of ClioPod's is involved, and every device goes on working
/// without iCloud. The rules are in Core's `ClioSpot`.
@MainActor
@Observable
final class ClioPlaceShelf {
    static let shared = ClioPlaceShelf()

    /// What another device left, to go on with here. Nil when there is nothing.
    private(set) var offer: ClioSpot?

    /// One switch for all of a person's devices: off, each takes its own
    /// entries back and nothing is written.
    private(set) var isOn = true
    /// The same, straight from iCloud: also right before `start`, and when the
    /// switch was just moved on another device.
    var allowsCloud: Bool { isOn && !cloud.bool(forKey: Self.offKey) }

    /// Episodes heard further, or again, on another device.
    @ObservationIgnored var onMarks: (([ClioEpisodeMark]) -> Void)?

    /// Whether this device plays right now; what it wrote last may be old.
    @ObservationIgnored var playsNow: (() -> Bool)?

    @ObservationIgnored private let cloud = NSUbiquitousKeyValueStore.default
    @ObservationIgnored private var mine: ClioSpot?
    @ObservationIgnored private var marks = ClioEpisodeMarks()
    @ObservationIgnored private var marksDirty = false
    @ObservationIgnored private var flush: Task<Void, Never>?
    @ObservationIgnored private var started = false

    private static let offKey = "places.off"
    private static let placePrefix = "place."
    private static let marksPrefix = "marks."
    private static let forgetAfter: TimeInterval = 60 * 24 * 3600

    static let deviceID: String = {
        #if os(watchOS)
        let id = WKInterfaceDevice.current().identifierForVendor
        #elseif canImport(UIKit)
        let id = UIDevice.current.identifierForVendor
        #else
        let id: UUID? = nil
        #endif
        if let id { return id.uuidString }
        let key = "clioPlaceDevice"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let new = UUID().uuidString
        UserDefaults.standard.set(new, forKey: key)
        return new
    }()

    static var device: ClioSpot.Device {
        #if os(watchOS)
        .watch
        #elseif os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
        #else
        .iPad
        #endif
    }

    func start() {
        guard !started, !ClioDebug.isDemo else { return }
        started = true
        NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                               object: cloud, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.read() }
        }
        cloud.synchronize()
        mine = decode(ClioSpot.self, Self.placePrefix + Self.deviceID)
        marks = decode(ClioEpisodeMarks.self, Self.marksPrefix + Self.deviceID) ?? marks
        read()
    }

    /// Reads again: at launch, when another device writes, when the app comes back.
    func read() {
        guard started else { return }
        isOn = !cloud.bool(forKey: Self.offKey)
        guard isOn else {
            clearOwn()
            offer = nil
            return
        }
        var places: [ClioSpot] = [], others: [ClioEpisodeMarks] = []
        for key in cloud.dictionaryRepresentation.keys {
            if key.hasPrefix(Self.placePrefix), let place = decode(ClioSpot.self, key) {
                // A device long gone.
                if place.id != Self.deviceID, Date().timeIntervalSince(place.at) > Self.forgetAfter {
                    cloud.removeObject(forKey: key)
                    cloud.removeObject(forKey: Self.marksPrefix + place.id)
                } else {
                    places.append(place)
                }
            } else if key.hasPrefix(Self.marksPrefix), key != Self.marksPrefix + Self.deviceID,
                      let theirs = decode(ClioEpisodeMarks.self, key) {
                others.append(theirs)
            }
        }
        var here = mine
        here?.isPlaying = playsNow?() ?? false
        offer = ClioSpots.offer(from: places, for: Self.deviceID, here: here, now: Date())
        let news = marks.news(from: others)
        guard !news.isEmpty else { return }
        for mark in news.reversed() { marks.note(mark) }
        onMarks?(news)
    }

    func setOn(_ on: Bool) {
        isOn = on
        guard started else { return }
        cloud.set(!on, forKey: Self.offKey)
        read()
        cloud.synchronize()
    }

    /// This device plays, pauses, seeks or moves to another song.
    func publish(_ place: ClioSpot) {
        guard started, isOn, mine.map({ !$0.saysTheSame(as: place) && !place.isTooSoon(after: $0) }) ?? true else { return }
        mine = place
        encode(place, Self.placePrefix + Self.deviceID)
        if !place.isPlaying { writeMarks() }
        // Playing here answers the offer.
        offer = nil
        if !place.isPlaying { read() }
    }

    func note(feed: String, episode: String, position: TimeInterval, played: Bool) {
        guard started, isOn else { return }
        marks.note(ClioEpisodeMark(feed: feed, episode: episode, position: position.rounded(.down), played: played, at: Date()))
        marksDirty = true
        // iCloud takes a change about once a minute.
        guard flush == nil else { return }
        flush = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            self?.flush = nil
            self?.writeMarks()
        }
    }

    /// The app leaves the front: everything goes out now.
    func leave() {
        guard started, isOn else { return }
        writeMarks()
        cloud.synchronize()
    }

    private func writeMarks() {
        guard marksDirty else { return }
        marksDirty = false
        encode(marks, Self.marksPrefix + Self.deviceID)
    }

    private func clearOwn() {
        mine = nil
        marks = ClioEpisodeMarks()
        marksDirty = false
        for key in [Self.placePrefix + Self.deviceID, Self.marksPrefix + Self.deviceID] where cloud.object(forKey: key) != nil {
            cloud.removeObject(forKey: key)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        cloud.data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) }
    }

    private func encode(_ value: some Encodable, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { cloud.set(data, forKey: key) }
    }

    #if DEBUG
    /// Demo runs never touch iCloud: another device's place, put in by hand.
    func seedDemo(_ place: ClioSpot?) { offer = place }
    #endif
}

enum ClioPlaceText {
    static func detail(_ place: ClioSpot) -> String {
        let from = String(localized: "from \(place.device.name)")
        guard place.pass.kind != .station, let start = place.pass.start, start >= 1 else { return from }
        return from + "  " + Duration.seconds(start).formatted(.time(pattern: start >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}
