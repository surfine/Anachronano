import Foundation

/// Where the user is, for "Local Stations": the nano's Local Stations are the stations
/// its tuner receives where it is. Built from a coarse position resolved to place names
/// by the device's reverse geocoder, in several languages, so it can be matched against
/// a station directory written in any of them ("广州" / "Guangzhou", "Guangdong Sheng").
public struct RadioLocality: Equatable, Codable, Sendable {
    /// The city, and its district where the geocoder gives one: ["天河区", "广州市", "Guangzhou"].
    public var names: [String]
    /// The province, state or county around the city: ["广东省", "Guangdong"].
    public var regions: [String]
    public var latitude: Double?
    public var longitude: Double?
    /// Full address lines. In Taiwan the geocoder's city is the district ("Xitun
    /// District"); the county is only in the address ("407台中市西屯區…").
    public var address: [String]
    /// ISO country where the user is (not the iPhone's region setting): a traveller in
    /// Shanghai with a Taiwan-region iPhone gets Shanghai's stations.
    public var countryCode: String?

    /// Directory stations with coordinates closer than this count as local: about the
    /// distance a city FM station carries.
    public static let receptionRadiusKm: Double = 60

    public init(names: [String], regions: [String] = [], latitude: Double? = nil, longitude: Double? = nil,
                address: [String] = [], countryCode: String? = nil) {
        self.countryCode = countryCode
        self.names = names
        self.regions = regions
        self.latitude = latitude
        self.longitude = longitude
        self.address = address
    }

    enum CodingKeys: String, CodingKey { case names, regions, latitude, longitude, address, countryCode }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        names = try c.decode([String].self, forKey: .names)
        regions = try c.decodeIfPresent([String].self, forKey: .regions) ?? []
        latitude = try c.decodeIfPresent(Double.self, forKey: .latitude)
        longitude = try c.decodeIfPresent(Double.self, forKey: .longitude)
        address = try c.decodeIfPresent([String].self, forKey: .address) ?? []
        countryCode = try c.decodeIfPresent(String.self, forKey: .countryCode)
    }

    /// How local a directory station is. Higher sorts first.
    public enum Tier: Int, Comparable, Sendable {
        case elsewhere = 0, region = 1, nearby = 2, city = 3
        public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }

    /// Match keys for the city (district included).
    public var cityKeys: Set<String> {
        var out = Set<String>()
        for n in names { out.formUnion(Self.variants(n)) }
        for line in address.map({ Self.fold($0) }) {
            for group in Self.taiwanAreas where group.contains(where: { Self.nameMentions(line, $0) })
                && !Self.isNewTaipeiOnly(line, group) {
                out.formUnion(group)
            }
        }
        return out
    }

    /// Match keys for the province, state or county; the city's own keys are left out.
    public var regionKeys: Set<String> {
        var out = Set<String>()
        for r in regions { out.formUnion(Self.variants(r)) }
        return out.subtracting(cityKeys)
    }

    public func tier(_ e: RadioBrowser.Entry) -> Tier {
        let state = Self.normalize(e.state)
        let name = Self.fold(e.name)
        let city = cityKeys, region = regionKeys
        if (!state.isEmpty && city.contains(state)) || city.contains(where: { Self.nameMentions(name, $0) }) {
            return .city
        }
        if let la = latitude, let lo = longitude, let sla = e.geoLatitude, let slo = e.geoLongitude,
           !(sla == 0 && slo == 0), Self.distanceKm(la, lo, sla, slo) <= Self.receptionRadiusKm {
            return .nearby
        }
        if (!state.isEmpty && region.contains(state)) || region.contains(where: { Self.nameMentions(name, $0) }) {
            return .region
        }
        return .elsewhere
    }

    /// Kept for callers that only ask "is it local at all".
    public func matches(_ e: RadioBrowser.Entry) -> Bool { tier(e) != .elsewhere }

    /// Search terms for the directory's `name` and `state` filters, most specific first:
    /// the city in local script and in English, then the region in English (the
    /// directory writes states in Latin script: "Guangdong Sheng", "Taipei", "California").
    public var directoryQueries: [(field: String, term: String)] {
        var out: [(String, String)] = []
        var seen = Set<String>()
        func add(_ f: String, _ t: String) {
            let t = t.trimmingCharacters(in: .whitespaces)
            guard t.count >= 2, seen.insert(f + "|" + t.lowercased()).inserted else { return }
            out.append((f, t))
        }
        let cities = names.map { Self.stripSuffixes(Self.fold($0)) }.filter { $0.count >= 2 }
        for c in cities.prefix(2) { add("name", c) }
        if let latinCity = cities.first(where: { $0.unicodeScalars.allSatisfy(\.isASCII) }) { add("state", latinCity) }
        let latinRegion = regions.map { Self.stripSuffixes(Self.fold($0)) }
            .first { $0.count >= 2 && $0.unicodeScalars.allSatisfy(\.isASCII) }
        if let r = latinRegion { add("state", r) }
        return Array(out.prefix(5))
    }

    // MARK: Normalising names

    /// Lower-cased, trimmed, with Traditional Chinese folded to Simplified so 臺北 and
    /// 台北, 廣州 and 广州 compare equal.
    static func fold(_ s: String) -> String {
        let t = s.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return t.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? t
    }

    static func normalize(_ s: String) -> String { stripSuffixes(fold(s)) }

    /// The name without administrative words: "guangdong sheng" → "guangdong",
    /// "xinjiang uygur zizhiqu" → "xinjiang", "台中市" → "台中", "new taipei city" → "new taipei".
    static func stripSuffixes(_ s: String) -> String {
        let suffixes = [" zizhiqu", " uygur", " zhuangzu", " huizu", " sheng", " shi", " province", " prefecture",
                        " county", " city", " district", " state", " oblast", " region", " municipality",
                        "特别行政区", "自治区", "自治州", "省", "市", "县", "区", "州", "镇"]
        var s = s
        var changed = true
        while changed {
            changed = false
            for suffix in suffixes where s.hasSuffix(suffix) && s.count >= suffix.count + 2 {
                s = String(s.dropLast(suffix.count))
                changed = true
            }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    /// The forms one place name is matched in: itself (folded), without its
    /// administrative suffix, and Taiwan's known aliases.
    static func variants(_ raw: String) -> Set<String> {
        let f = fold(raw)
        let n = stripSuffixes(f)
        var out = Set<String>()
        // A one-character Chinese stem ("中" of 中区) matches far too much.
        for v in [f, n] where v.count >= 2 { out.insert(v) }
        for group in taiwanAreas where group.contains(n) { out.formUnion(group) }
        return out
    }

    /// Station names carry the place ("台中欢喜之声", "Gogo Radio FM 104.3(桃园)"). A Latin
    /// key must be a whole word, and not part of a "New …" name ("taipei" ≠ "new taipei").
    static func nameMentions(_ name: String, _ key: String) -> Bool {
        guard let r = name.range(of: key) else { return false }
        if key.unicodeScalars.allSatisfy({ $0.isASCII }) {
            let before = name[..<r.lowerBound]
            if before.hasSuffix("new "), !key.hasPrefix("new ") { return false }
            let ok = { (c: Character?) in c.map { !$0.isLetter } ?? true }
            return ok(before.last) && ok(name[r.upperBound...].first)
        }
        return true
    }

    /// An address line for 新北 must not add 台北's group through "北".
    static func isNewTaipeiOnly(_ line: String, _ group: Set<String>) -> Bool {
        guard group.contains("taipei") else { return false }
        let stripped = line.replacingOccurrences(of: "新北", with: "").replacingOccurrences(of: "new taipei", with: "")
        return !group.contains(where: { nameMentions(stripped, $0) })
    }

    /// Taiwan's cities and counties, folded to Simplified script, as station names and
    /// the directory write them. 新北 and 台北 are separate entries on purpose.
    static let taiwanAreas: [Set<String>] = [
        ["台北", "taipei"], ["新北", "new taipei"], ["基隆", "keelung"], ["桃园", "taoyuan"],
        ["新竹", "hsinchu"], ["苗栗", "miaoli"], ["台中", "taichung"], ["彰化", "changhua"],
        ["南投", "nantou"], ["云林", "yunlin"], ["嘉义", "chiayi"], ["台南", "tainan"],
        ["高雄", "kaohsiung"], ["屏东", "pingtung"], ["宜兰", "yilan"], ["花莲", "hualien"],
        ["台东", "taitung"], ["澎湖", "penghu"], ["金门", "kinmen"], ["连江", "马祖", "matsu", "lienchiang"],
    ]

    static func distanceKm(_ la1: Double, _ lo1: Double, _ la2: Double, _ lo2: Double) -> Double {
        let r = 6371.0, d = Double.pi / 180
        let a = sin((la2 - la1) * d / 2) * sin((la2 - la1) * d / 2)
            + cos(la1 * d) * cos(la2 * d) * sin((lo2 - lo1) * d / 2) * sin((lo2 - lo1) * d / 2)
        return 2 * r * asin(min(1, sqrt(a)))
    }
}
