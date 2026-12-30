// ClioPod asks for no location: only the personal build's station directory uses it.
#if SELF_EDITION
import CoreLocation
import MapKit
import NanoOnWatchCore
import os

/// Finds the user's city and county for the radio's Local Stations (`RadioLocality`).
/// Approximate location only (Info.plist `NSLocationDefaultAccuracyReduced`; full
/// accuracy is never requested), turned into place names by Apple's MapKit reverse
/// geocoder. The radio directory receives the country code and the city and
/// region names as search terms, never coordinates. When location is off or
/// denied, the radio falls back to the whole country.
@MainActor
final class RadioLocator {
    static let shared = RadioLocator()
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "radio-locality")

    private static let cacheKey = "radio.locality.v3"
    private static let cacheDateKey = "radio.locality.date.v3"
    /// A place found today is reused; the radio refreshes its directory more often.
    private static let maxAge: TimeInterval = 6 * 3600

    private init() {}

    func locality() async -> RadioLocality? {
        // A place chosen by hand in Settings › Radio: no location is asked for at all.
        if let area = RadioAreaStore.shared.area { return area.locality }
        let d = UserDefaults.standard
        if let date = d.object(forKey: Self.cacheDateKey) as? Date, Date().timeIntervalSince(date) < Self.maxAge,
           let data = d.data(forKey: Self.cacheKey), let cached = try? JSONDecoder().decode(RadioLocality.self, from: data) {
            return cached
        }
        guard let location = await currentLocation() else {
            return (d.data(forKey: Self.cacheKey)).flatMap { try? JSONDecoder().decode(RadioLocality.self, from: $0) }
        }
        var names: [String] = []
        var regions: [String] = []
        var address: [String] = []
        var country: String?
        // The directory mixes scripts: local names in station names, Latin in its state
        // field. Ask for the place in the user's language, English and Chinese.
        for locale in [Locale.current, Locale(identifier: "en_US"), Locale(identifier: "zh_Hans_CN")] {
            guard let request = MKReverseGeocodingRequest(location: location) else { continue }
            request.preferredLocale = locale
            guard let item = try? await request.mapItems.first, let rep = item.addressRepresentations else { continue }
            if country == nil { country = rep.region?.identifier }
            if let city = rep.cityName { names.append(city) }
            if let full = rep.fullAddress(includingRegion: true, singleLine: true) { address.append(full) }
            if let context = rep.cityWithContext(.full) {
                var parts = context.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" })
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if let country = rep.regionName, parts.last == country { parts.removeLast() }
                if let first = parts.first { names.append(first) }
                regions += parts.dropFirst()
            }
        }
        func unique(_ a: [String]) -> [String] { var seen = Set<String>(); return a.filter { !$0.isEmpty && seen.insert($0).inserted } }
        names = unique(names)
        guard !names.isEmpty else { return nil }
        // Rounded to about 1 km: enough for "within reception range", no more.
        let locality = RadioLocality(names: names, regions: unique(regions),
                                     latitude: (location.coordinate.latitude * 100).rounded() / 100,
                                     longitude: (location.coordinate.longitude * 100).rounded() / 100,
                                     address: address, countryCode: country)
        if let data = try? JSONEncoder().encode(locality) {
            d.set(data, forKey: Self.cacheKey)
            d.set(Date(), forKey: Self.cacheDateKey)
        }
        Self.log.info("radio locality resolved (\(locality.names.count) names, \(locality.regions.count) regions)")
        return locality
    }

    /// One coarse fix. Asks for When In Use the first time; gives up after 15 s.
    private func currentLocation() async -> CLLocation? {
        let session = CLServiceSession(authorization: .whenInUse)
        defer { session.invalidate() }
        return await withTaskGroup(of: CLLocation?.self) { group in
            group.addTask {
                do {
                    for try await update in CLLocationUpdate.liveUpdates(.default) {
                        if let l = update.location { return l }
                        if update.authorizationDenied || update.authorizationDeniedGlobally || update.authorizationRestricted {
                            return nil
                        }
                    }
                } catch {}
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
#endif
