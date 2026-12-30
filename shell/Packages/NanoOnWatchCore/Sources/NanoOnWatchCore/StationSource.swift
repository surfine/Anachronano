import Foundation

/// Radio stations the listener brings: a pasted stream link, or a playlist file
/// (M3U, M3U8 or PLS). Pure parsing; the app does the networking.
///
/// ClioPod ships no station list (App Review Guideline 5.2.3), so nothing here
/// names a station, a directory or a place to find one.
public enum StationSource {
    /// How many stations one listener keeps. The dial has at least 90 channels.
    public static let limit = 60
    /// Starts the id of every station the listener added.
    public static let idPrefix = "own-"
    /// Playlist files are small text; anything larger is not one.
    public static let maxPlaylistBytes = 1_000_000

    public enum LinkError: Error, Equatable, Sendable {
        case notALink
        /// App Transport Security: only https streams play.
        case notSecure
    }

    public struct Playlist: Equatable, Sendable {
        public var stations: [RadioStation]
        /// Entries left out because their link is not https.
        public var insecure: Int
    }

    public enum Content: Equatable, Sendable {
        /// An HLS playlist: the link itself is the stream.
        case stream
        case playlist(Playlist)
    }

    /// The link in pasted or typed text; "https://" may be left out.
    public static func link(_ text: String) -> Result<URL, LinkError> {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(where: \.isWhitespace) else { return .failure(.notALink) }
        if !s.contains("://") { s = "https://" + s }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(),
              let host = url.host(), host.contains(".") else { return .failure(.notALink) }
        if scheme == "http" { return .failure(.notSecure) }
        return scheme == "https" ? .success(url) : .failure(.notALink)
    }

    /// The link names a playlist file, so its text must be read first.
    public static func isPlaylist(_ url: URL) -> Bool {
        ["m3u", "m3u8", "pls"].contains(url.pathExtension.lowercased())
    }

    /// A station for a stream link. The same link always gives the same id, so
    /// adding it twice keeps one station.
    public static func station(url: URL, name: String?, logo: URL? = nil, isHLS: Bool = false) -> RadioStation {
        let typed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let host = url.host() ?? url.absoluteString
        let fallback = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let shown = typed.isEmpty ? fallback : typed
        return RadioStation(id: idPrefix + String(RadioDial.fnv1a64(url.absoluteString), radix: 16),
                            name: shown, streamURL: url.absoluteString,
                            codec: "", bitrate: 0, isHLS: isHLS || url.pathExtension.lowercased() == "m3u8",
                            // Only a frequency the name itself gives ("Harbour 99.9").
                            fmFrequency: RadioFMFrequency.parse(name: shown, tags: ""), logoURL: logo)
    }

    /// Reads an M3U, M3U8 or PLS text. Relative links resolve against `base`.
    public static func parse(_ text: String, base: URL? = nil) -> Content {
        if text.contains("#EXT-X-") { return .stream }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let entries = lines.contains { $0.lowercased() == "[playlist]" } ? pls(lines) : m3u(lines)
        var seen = Set<String>()
        var out = Playlist(stations: [], insecure: 0)
        for e in entries {
            guard let url = URL(string: e.link, relativeTo: base)?.absoluteURL else { continue }
            switch link(url.absoluteString) {
            case let .success(url):
                let logo = e.logo.flatMap { try? link($0).get() }
                let station = station(url: url, name: e.name, logo: logo)
                if seen.insert(station.id).inserted { out.stations.append(station) }
            case .failure(.notSecure): out.insecure += 1
            case .failure(.notALink): break
            }
        }
        return .playlist(out)
    }

    private struct Entry { var link: String; var name: String?; var logo: String? }

    /// `#EXTINF:-1 tvg-logo="https://…",Name`, then the link on its own line.
    private static func m3u(_ lines: [String]) -> [Entry] {
        var out: [Entry] = []
        var name: String?
        var logo: String?
        for line in lines where !line.isEmpty {
            if line.uppercased().hasPrefix("#EXTINF:") {
                // The name follows the first comma outside quotes.
                var quoted = false
                let comma = line.firstIndex { c in
                    if c == "\"" { quoted.toggle() }
                    return c == "," && !quoted
                }
                name = comma.map { String(line[line.index(after: $0)...]).trimmingCharacters(in: .whitespaces) }
                logo = line.firstMatch(of: /tvg-logo="([^"]*)"/).map { String($0.1) }
            } else if !line.hasPrefix("#") {
                out.append(Entry(link: line, name: name, logo: logo))
                name = nil
                logo = nil
            }
        }
        return out
    }

    /// `File1=…` with an optional `Title1=…`.
    private static func pls(_ lines: [String]) -> [Entry] {
        var links: [Int: String] = [:]
        var names: [Int: String] = [:]
        for line in lines {
            guard let m = line.firstMatch(of: /^(?i)(file|title)(\d+)\s*=\s*(.+)$/), let n = Int(m.2) else { continue }
            if m.1.lowercased() == "file" { links[n] = String(m.3) } else { names[n] = String(m.3) }
        }
        return links.sorted { $0.key < $1.key }.map { Entry(link: $0.value, name: names[$0.key], logo: nil) }
    }
}
