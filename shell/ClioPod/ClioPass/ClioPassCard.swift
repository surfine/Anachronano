import NanoOnWatchCore
import SwiftUI
import UIKit

// Shared by ClioPod and its Messages extension (Pass, 2026-12-20).

// MARK: - The card

/// The picture that travels: the title in large type over the cover's light,
/// as on Now Playing; a chosen lyric line takes the title's place.
struct ClioPassCard: View {
    let pass: PassPayload
    let artwork: UIImage?
    /// Room above the kind line, in 1080-wide units. Messages lays the
    /// app's icon over a bubble picture's top-left corner.
    var topInset: CGFloat = 0

    static let size = CGSize(width: 1080, height: 1350)
    /// Square keeps a Messages bubble short enough to read the thread around it.
    static let squareSize = CGSize(width: 1080, height: 1080)
    static var aspect: CGFloat { size.width / size.height }

    static func fileName(_ p: PassPayload) -> String {
        let t = p.title.components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>")).joined()
        return String(t.prefix(40)).isEmpty ? "Pass" : String(t.prefix(40))
    }

    @MainActor
    static func render(_ p: PassPayload, artwork: UIImage?, size: CGSize = size, topInset: CGFloat = 0) -> UIImage? {
        let renderer = ImageRenderer(content: ClioPassCard(pass: p, artwork: artwork, topInset: topInset)
            .frame(width: size.width, height: size.height))
        renderer.scale = 1
        return renderer.uiImage
    }

    var body: some View {
        GeometryReader { geo in
            let u = geo.size.width / 1080
            let palette = ClioArtwork.palette(seed: ClioArtwork.seed(title: pass.title, artist: pass.subtitle))
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [ClioColor.color(palette.top), ClioColor.color(palette.mid), ClioColor.color(palette.bottom)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                if let artwork {
                    // The cover as light: blown up and blurred, never shown as a square.
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .blur(radius: 90 * u)
                        .saturation(1.3)
                        .opacity(0.85)
                        .clipped()
                }
                LinearGradient(colors: [.clear, .black.opacity(0.35)], startPoint: .center, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 0) {
                    Text(kindLine)
                        .font(.system(size: 34 * u, weight: .medium))
                        .opacity(0.75)
                        .padding(.top, topInset * u)
                    Spacer(minLength: 0)
                    if let lyric = pass.lyric {
                        Text(lyric)
                            .font(.system(size: 92 * u, weight: .semibold))
                            .lineSpacing(6 * u)
                            .minimumScaleFactor(0.5)
                            .lineLimit(5)
                        Text(pass.title)
                            .font(.system(size: 44 * u, weight: .medium))
                            .padding(.top, 28 * u)
                            .opacity(0.85)
                    } else {
                        Text(pass.title)
                            .font(.system(size: 140 * u, weight: .light))
                            .tracking(ClioType.containsCJK(pass.title) ? 0 : -3 * u)
                            .minimumScaleFactor(0.4)
                            .lineLimit(3)
                    }
                    if !pass.subtitle.isEmpty {
                        Text(pass.subtitle)
                            .font(.system(size: 44 * u, weight: .regular))
                            .opacity(0.85)
                            .padding(.top, 8 * u)
                    }
                    if let note = pass.note {
                        Text("“\(note)”")
                            .font(.system(size: 40 * u, weight: .regular))
                            .padding(.top, 48 * u)
                    }
                    HStack {
                        if let sender = pass.sender { Text("— \(sender)") }
                        Spacer()
                        Text("ClioPod").fontWeight(.semibold)
                    }
                    .font(.system(size: 32 * u))
                    .opacity(0.8)
                    .padding(.top, 40 * u)
                }
                .foregroundStyle(.white)
                .padding(80 * u)
            }
        }
    }

    private static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }

    private var kindLine: String {
        switch pass.kind {
        case .song: String(localized: "a song")
        case .album: String(localized: "an album")
        case .playlist: String(localized: "a playlist")
        case .artist: String(localized: "an artist")
        case .station: String(localized: "a station")
        case .episode:
            pass.start.map { String(localized: "a podcast, from \(Self.clock($0))") } ?? String(localized: "a podcast")
        }
    }
}

// MARK: - Shelf and inbox (App Group)

/// What the Messages extension can pass, written by the app (now playing and
/// Quickplay, catalog IDs already found), and what the extension received,
/// read by the app into Ice. Only pass tokens are stored.
nonisolated enum ClioPassShelf {
    private static let shelfKey = "clioPassShelf.v1"
    private static let inboxKey = "clioPassInbox.v1"
    static let limit = 12

    private static var defaults: UserDefaults? { UserDefaults(suiteName: AppIdentity.appGroupID) }

    static func writeShelf(_ passes: [PassPayload]) {
        defaults?.set(passes.prefix(limit).map { $0.encoded() }, forKey: shelfKey)
    }

    static func readShelf() -> [PassPayload] {
        (defaults?.stringArray(forKey: shelfKey) ?? []).compactMap(PassPayload.decode)
    }

    static func addToInbox(_ pass: PassPayload) {
        var list = defaults?.stringArray(forKey: inboxKey) ?? []
        list.removeAll { PassPayload.decode($0)?.key == pass.key }
        list.append(pass.encoded())
        defaults?.set(Array(list.suffix(30)), forKey: inboxKey)
    }

    static func takeInbox() -> [PassPayload] {
        guard let d = defaults, let list = d.stringArray(forKey: inboxKey), !list.isEmpty else { return [] }
        d.removeObject(forKey: inboxKey)
        return list.compactMap(PassPayload.decode)
    }
}
