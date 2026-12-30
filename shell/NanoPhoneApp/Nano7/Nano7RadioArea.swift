import Foundation
import NanoOnWatchCore
import Observation
import os

/// Settings › Radio › Location: the countries and states the picker lists, straight
/// from the Radio Browser directory so every choice has stations.
/// 使用者要求的擴充，非韌體 (the nano only plays what its tuner hears where it is).
/// Only the chosen country's name is sent to the directory; no position.
@MainActor
@Observable
final class Nano7RadioAreaDirectory {
    static let shared = Nano7RadioAreaDirectory()
    static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "radio-area")

    private(set) var countries: [RadioAreaDirectory.Country] = []
    private(set) var states: [String: [RadioAreaDirectory.State]] = [:]
    @ObservationIgnored private var server: String?
    @ObservationIgnored private var loading = Set<String>()

    private init() {}

    func loadCountries() async {
        guard countries.isEmpty, loading.insert("").inserted else { return }
        defer { loading.remove("") }
        if let data = await get({ RadioAreaDirectory.countriesURL(server: $0) }) {
            countries = RadioAreaDirectory.parseCountries(data)
        }
    }

    func loadStates(_ country: RadioAreaDirectory.Country) async {
        guard states[country.code] == nil, loading.insert(country.code).inserted else { return }
        defer { loading.remove(country.code) }
        if let data = await get({ RadioAreaDirectory.statesURL(server: $0, country: country.name) }) {
            states[country.code] = RadioAreaDirectory.parseStates(data, country: country.name)
        }
    }

    func country(_ code: String) -> RadioAreaDirectory.Country? { countries.first { $0.code == code } }

    /// The first server that answers (discovered servers, then the fallbacks).
    private func get(_ url: (String) -> URL) async -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.httpAdditionalHeaders = ["User-Agent": RadioBrowser.userAgent]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        var order = [String]()
        if let server { order.append(server) }
        if order.isEmpty, let (data, _) = try? await session.data(from: RadioBrowser.discoveryURL) {
            order = RadioBrowser.parseServers(data).shuffled()
        }
        for s in RadioBrowser.serverOrder(discovered: order) {
            guard let (data, response) = try? await session.data(from: url(s)),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            server = s
            return data
        }
        Self.log.error("radio area: no directory server answered")
        return nil
    }

    // MARK: Names shown on the nano

    /// The firmware's country name (SilverDB), else the system's for the nano's language.
    static func countryName(_ code: String, fallback: String) -> String {
        AppText.radioCountryName(code, fallback)
    }

    /// A directory state as shown: its Chinese name in Chinese for China and Taiwan,
    /// else as the directory writes it.
    static func stateName(_ state: String, countryCode: String) -> String {
        AppText.radioStateName(state, countryCode)
    }

    /// Countries in the order the list shows them: the iPhone's region first, then by name.
    func sortedCountries() -> [RadioAreaDirectory.Country] {
        let home = Locale.current.region?.identifier
        let named = countries.map { ($0, Self.countryName($0.code, fallback: $0.name)) }
        return named.sorted { a, b in
            if (a.0.code == home) != (b.0.code == home) { return a.0.code == home }
            return a.1.localizedStandardCompare(b.1) == .orderedAscending
        }.map(\.0)
    }
}
