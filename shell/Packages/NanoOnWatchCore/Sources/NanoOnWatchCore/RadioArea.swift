import Foundation

/// A place chosen by hand in Settings › Radio for "Local Stations", instead of the
/// approximate location. 使用者要求的擴充，非韌體: the nano's tuner only hears where it is.
///
/// Every choice comes from the Radio Browser directory itself (`/json/countries`,
/// `/json/states/<country>/`), so each one has stations. `state` nil means the whole
/// country.
public struct RadioArea: Codable, Equatable, Hashable, Sendable {
    /// ISO 3166-1 alpha-2, as the directory gives it ("CN", "TW", "US").
    public var countryCode: String
    /// The directory's country name ("Taiwan, Republic Of China"), for `/json/states/`.
    public var country: String
    /// The directory's state ("Guangdong Sheng", "Kaohsiung", "California").
    public var state: String?

    public init(countryCode: String, country: String, state: String? = nil) {
        self.countryCode = countryCode.uppercased()
        self.country = country
        self.state = state
    }

    /// What the directory refresh uses in place of the located place. The chosen state
    /// counts as the "city" tier (its stations sort first); Chinese and Taiwanese
    /// states also get their Chinese name, because station names there are in Chinese.
    public var locality: RadioLocality {
        guard let state, !state.isEmpty else { return RadioLocality(names: [], countryCode: countryCode) }
        return RadioLocality(names: [state] + Self.chineseNames(state: state, countryCode: countryCode),
                             countryCode: countryCode)
    }

    /// Chinese names of a directory state in China or Taiwan (Simplified, as
    /// `RadioLocality` folds to Simplified anyway); empty elsewhere.
    public static func chineseNames(state: String, countryCode: String) -> [String] {
        let key = RadioLocality.normalize(state)
        switch countryCode.uppercased() {
        case "CN":
            return chinaProvinces[key].map { [$0] } ?? []
        case "TW":
            let group = RadioLocality.taiwanAreas.first { $0.contains(key) } ?? []
            return group.filter { !$0.unicodeScalars.allSatisfy(\.isASCII) }.sorted()
        default:
            return []
        }
    }

    /// China's provincial-level divisions as the directory writes them, without the
    /// administrative suffix ("guangdong" of "Guangdong Sheng"), to their Chinese names.
    public static let chinaProvinces: [String: String] = [
        "anhui": "安徽", "beijing": "北京", "chongqing": "重庆", "fujian": "福建", "gansu": "甘肃",
        "guangdong": "广东", "guangxi": "广西", "guizhou": "贵州", "hainan": "海南", "hebei": "河北",
        "heilongjiang": "黑龙江", "henan": "河南", "hong kong sar": "香港", "hong kong": "香港", "hubei": "湖北",
        "hunan": "湖南", "jiangsu": "江苏", "jiangxi": "江西", "jilin": "吉林", "liaoning": "辽宁",
        "nei mongol": "内蒙古", "ningxia": "宁夏", "qinghai": "青海", "shaanxi": "陕西", "shandong": "山东",
        "shanghai": "上海", "shanxi": "山西", "sichuan": "四川", "taiwan": "台湾", "tianjin": "天津",
        "xinjiang": "新疆", "xizang": "西藏", "yunnan": "云南", "zhejiang": "浙江", "macao sar": "澳门",
        "macau sar": "澳门",
    ]

    // MARK: Persistence and watch sync

    /// UserDefaults key (a JSON string, so a launch argument can set it too).
    public static let defaultsKey = "radio.area.v1"
    /// WatchConnectivity user-info key; its value is `payload(_:)`.
    public static let syncKey = "radioArea"

    /// JSON for a choice; empty for Automatic.
    public static func payload(_ area: RadioArea?) -> Data {
        guard let area else { return Data() }
        return (try? JSONEncoder().encode(area)) ?? Data()
    }

    /// The choice in a payload; nil for Automatic or anything unreadable.
    public static func decode(_ data: Data) -> RadioArea? {
        guard !data.isEmpty, let a = try? JSONDecoder().decode(RadioArea.self, from: data),
              a.countryCode.count == 2, !a.country.isEmpty else { return nil }
        return a
    }

    /// A short key telling which place a cached station list was made for.
    public static func signature(_ area: RadioArea?) -> String {
        guard let area else { return "auto" }
        return [area.countryCode, area.country, area.state ?? ""].joined(separator: "|")
    }
}

/// The Radio Browser lists the picker is built from.
public enum RadioAreaDirectory {
    public struct Country: Decodable, Equatable, Sendable {
        public let name: String
        public let code: String
        public let stationCount: Int

        public init(name: String, code: String, stationCount: Int) {
            self.name = name
            self.code = code
            self.stationCount = stationCount
        }

        enum CodingKeys: String, CodingKey { case name, iso_3166_1, stationcount }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? c.decode(String.self, forKey: .name)) ?? ""
            code = ((try? c.decode(String.self, forKey: .iso_3166_1)) ?? "").uppercased()
            stationCount = (try? c.decode(Int.self, forKey: .stationcount)) ?? 0
        }
    }

    public struct State: Decodable, Equatable, Sendable {
        public let name: String
        public let country: String
        public let stationCount: Int

        public init(name: String, country: String, stationCount: Int) {
            self.name = name
            self.country = country
            self.stationCount = stationCount
        }

        enum CodingKeys: String, CodingKey { case name, country, stationcount }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = (try? c.decode(String.self, forKey: .name)) ?? ""
            country = (try? c.decode(String.self, forKey: .country)) ?? ""
            stationCount = (try? c.decode(Int.self, forKey: .stationcount)) ?? 0
        }
    }

    public static func countriesURL(server: String) -> URL {
        URL(string: "https://\(server)/json/countries?hidebroken=true")!
    }

    /// `/json/states/<country>/`: the country name is matched exactly by the server
    /// ("China" does not list Taiwan's states). The name is percent-encoded whole.
    public static func statesURL(server: String, country: String) -> URL {
        let encoded = country.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? country
        return URL(string: "https://\(server)/json/states/\(encoded)/?hidebroken=true")!
    }

    /// Countries with stations, one per ISO code (the one with most stations).
    public static func parseCountries(_ data: Data) -> [Country] {
        let all = (try? JSONDecoder().decode([Country].self, from: data)) ?? []
        var best: [String: Country] = [:]
        for c in all where c.code.count == 2 && c.stationCount > 0 && !c.name.isEmpty {
            if let b = best[c.code], b.stationCount >= c.stationCount { continue }
            best[c.code] = c
        }
        return best.values.sorted { $0.code < $1.code }
    }

    /// The states of one country with stations, each name once (case ignored, the
    /// spelling with most stations kept), in alphabetical order.
    public static func parseStates(_ data: Data, country: String) -> [State] {
        let all = (try? JSONDecoder().decode([State].self, from: data)) ?? []
        var best: [String: State] = [:]
        for s in all where s.stationCount > 0 && s.country == country {
            let name = s.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard name.count >= 2 else { continue }
            // Directory entries that name another country as a "state" (a Taiwan
            // station filed under China) are data errors: leave them out.
            if otherCountryNames(than: country).contains(name.lowercased()) { continue }
            let key = name.lowercased()
            if let b = best[key], b.stationCount >= s.stationCount { continue }
            best[key] = State(name: name, country: s.country, stationCount: s.stationCount)
        }
        return best.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// English names of every country except `country`, lower-cased.
    static func otherCountryNames(than country: String) -> Set<String> {
        let en = Locale(identifier: "en_US")
        var out = Set<String>()
        for r in Locale.Region.isoRegions where r.subRegions.isEmpty {
            if let n = en.localizedString(forRegionCode: r.identifier)?.lowercased(), n != country.lowercased() {
                out.insert(n)
            }
        }
        out.formUnion(["taiwan", "republic of china", "hong kong", "macau", "macao"].filter { $0 != country.lowercased() })
        return out
    }

    /// The firmware's own country names (SilverDB strings 0x0dad0d94–0x0dad0e82 in ISO
    /// order, then 0x0dad0e85–0x0dad0e8f); nil for a code it does not list. KP is left
    /// out: the firmware's entry reads "Korea" / 「韓國」 and would name the wrong country.
    public static func firmwareCountryKey(_ code: String) -> UInt32? {
        let c = code.uppercased()
        if c == "KP" { return nil }
        if let i = firmwareCountries.firstIndex(of: c) { return 0x0dad_0d94 + UInt32(i) }
        if let i = firmwareExtraCountries.firstIndex(of: c) { return 0x0dad_0e85 + UInt32(i) }
        return nil
    }

    static let firmwareCountries: [String] = """
        AD AE AF AG AI AL AM AN AO AQ AR AS AT AU AW AZ BA BB BD BE BF BG BH BI BJ BM BN BO BR BS BT BV BW BY BZ \
        CA CC CD CF CG CH CI CK CL CM CN CO CR CU CV CX CY CZ DE DJ DK DM DO DZ EC EE EG EH ER ES ET FI FJ FK FM \
        FO FR GA GB GD GE GF GH GI GL GM GN GP GQ GR GS GT GU GW GY HK HM HN HR HT HU ID IE IL IN IO IQ IR IS IT \
        JM JO JP KE KG KH KI KM KN KP KR KW KY KZ LA LB LC LI LK LR LS LT LU LV LY MA MC MD MG MH MK ML MM MN MO \
        MP MQ MR MS MT MU MV MW MX MY MZ NA NC NE NF NG NI NL NO NP NR NU NZ OM PA PE PF PG PH PK PL PM PN PR PS \
        PT PW PY QA RE RO RS RU RW SA SB SC SD SE SG SH SI SJ SK SL SM SN SO SR ST SV SY SZ TC TD TF TG TH TJ TK \
        TL TM TN TO TR TT TV TW TZ UA UG UM US UY UZ VA VC VE VG VI VN VU WF WS YE YT ZA ZM ZW
        """.split(separator: " ").map(String.init)

    static let firmwareExtraCountries = ["AX", "BL", "BQ", "GG", "IM", "JE", "ME", "MF", "SS", "SX", "CW"]
}

/// Finding a radio area by typing its name (ClioPod's city picker, F7 2026-12-21):
/// a country or a state, in English, in the directory's own spelling, or in
/// Chinese. Case, accents and Traditional/Simplified Chinese are ignored, and
/// so are administrative words ("Taipei City" is found as "taipei").
public enum RadioAreaSearch {
    public struct Candidate: Equatable, Sendable {
        public let area: RadioArea
        /// Every name the place is known by: the directory's, the shown one, Chinese ones.
        public let names: [String]

        public init(area: RadioArea, names: [String]) {
            self.area = area
            self.names = names
        }
    }

    /// The form names are compared in.
    public static func key(_ s: String) -> String {
        RadioLocality.fold(s).folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// The candidates whose names contain the query: a name that is the query,
    /// then names that start with it, then the rest; in each group, in the given order.
    public static func matches(_ query: String, in candidates: [Candidate], limit: Int = 40) -> [Candidate] {
        let q = key(query)
        guard !q.isEmpty else { return [] }
        let stem = RadioLocality.stripSuffixes(q)
        func rank(_ c: Candidate) -> Int? {
            var best: Int?
            for name in c.names {
                let k = key(name)
                let n = RadioLocality.stripSuffixes(k)
                let r: Int? = (k == q || n == stem) ? 0
                    : (k.hasPrefix(q) || n.hasPrefix(stem)) ? 1
                    : (k.contains(q) || n.contains(stem)) ? 2 : nil
                if let r { best = min(best ?? r, r) }
            }
            return best
        }
        let ranked = candidates.enumerated().compactMap { i, c in rank(c).map { (r: $0, i: i, c: c) } }
        return Array(ranked.sorted { ($0.r, $0.i) < ($1.r, $1.i) }.map(\.c).prefix(limit))
    }

    /// The country of a Taiwanese or Chinese place the query names ("高雄",
    /// "Kaohsiung", "广东"), so its states can be loaded before they are shown.
    public static func countryHint(for query: String) -> String? {
        let n = RadioLocality.normalize(key(query))
        guard n.count >= 2 else { return nil }
        if RadioLocality.taiwanAreas.contains(where: { $0.contains { $0.hasPrefix(n) } }) { return "TW" }
        if RadioArea.chinaProvinces.contains(where: { $0.key.hasPrefix(n) || $0.value.hasPrefix(n) }) { return "CN" }
        return nil
    }
}
