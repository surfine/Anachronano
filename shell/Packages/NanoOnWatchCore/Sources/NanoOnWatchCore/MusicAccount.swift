import Foundation

// The iPhone app's Apple Music client has two account sources
// (docs/NANO6-PHONE-COMPANION.md):
// - `.device`: native MusicKit, the account in Settings › Media & Purchases;
// - `.web`: an account signed in inside the app with MusicKit JS (Music User
//   Token), browsed through the Apple Music API.
// Everything here is the pure part: which account is in effect, which edit
// buttons show, how the Worker URL is read, and what to do with an expired token.

public enum MusicAccountKind: String, Codable, CaseIterable, Hashable, Sendable {
    case device
    case web
}

/// What one account source can do. A button shows only when its capability is here.
public struct MusicCapabilities: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let play = MusicCapabilities(rawValue: 1 << 0)
    public static let searchCatalog = MusicCapabilities(rawValue: 1 << 1)
    public static let addToLibrary = MusicCapabilities(rawValue: 1 << 2)
    public static let createPlaylist = MusicCapabilities(rawValue: 1 << 3)
    public static let addToPlaylist = MusicCapabilities(rawValue: 1 << 4)
    public static let renamePlaylist = MusicCapabilities(rawValue: 1 << 5)
    public static let removeFromPlaylist = MusicCapabilities(rawValue: 1 << 6)
    public static let deletePlaylist = MusicCapabilities(rawValue: 1 << 7)

    /// Native MusicKit: `MusicLibrary.shared.add(_:)`, `add(_:to:)`, `createPlaylist`.
    /// Renaming and removing songs are left out (the user's decision of 2026-12-18).
    public static let device: MusicCapabilities = [.play, .searchCatalog, .addToLibrary, .createPlaylist, .addToPlaylist]
    /// Apple Music API: `POST /v1/me/library`, `POST /v1/me/library/playlists`,
    /// `POST /v1/me/library/playlists/{id}/tracks`. The API has no rename, delete
    /// or remove-track endpoint for library playlists.
    public static let webAPI: MusicCapabilities = [.play, .searchCatalog, .addToLibrary, .createPlaylist, .addToPlaylist]

    public static func of(_ kind: MusicAccountKind) -> MusicCapabilities {
        switch kind {
        case .device: .device
        case .web: .webAPI
        }
    }
}

/// The edit buttons a screen shows, decided from the account's capabilities and
/// the item on screen.
public struct MusicEditActions: Equatable, Sendable {
    public var addToLibrary = false
    public var addToPlaylist = false
    public var createPlaylist = false
    public var addSongsToThisPlaylist = false
    public var renamePlaylist = false
    public var removeFromPlaylist = false
    public var deletePlaylist = false

    public init() {}

    /// The playlists list: "New Playlist".
    public static func forPlaylistList(_ caps: MusicCapabilities) -> MusicEditActions {
        var a = MusicEditActions()
        a.createPlaylist = caps.contains(.createPlaylist)
        return a
    }

    /// One playlist's page. Only a playlist the user may edit (one in their
    /// library that they made) offers edits; an editorial or shared one offers none.
    public static func forPlaylist(_ caps: MusicCapabilities, isEditable: Bool) -> MusicEditActions {
        var a = MusicEditActions()
        guard isEditable else { return a }
        a.addSongsToThisPlaylist = caps.contains(.addToPlaylist)
        a.renamePlaylist = caps.contains(.renamePlaylist)
        a.removeFromPlaylist = caps.contains(.removeFromPlaylist)
        a.deletePlaylist = caps.contains(.deletePlaylist)
        return a
    }

    /// A song or album row (its context menu). "Add to Library" only for a catalog
    /// item; "Add to Playlist…" when there is a playlist to add to or one can be made.
    public static func forItem(_ caps: MusicCapabilities, entry: MusicEntry, hasEditablePlaylist: Bool) -> MusicEditActions {
        var a = MusicEditActions()
        let addable = entry.kind == .song || entry.kind == .album
        a.addToLibrary = addable && !entry.isLibrary && caps.contains(.addToLibrary) && entry.catalogID != nil
        a.addToPlaylist = entry.kind == .song && caps.contains(.addToPlaylist)
            && (hasEditablePlaylist || caps.contains(.createPlaylist))
        return a
    }

    public var isEmpty: Bool { self == MusicEditActions() }
}

/// Where the in-app sign-in stands.
public enum WebAccountStatus: Equatable, Sendable {
    /// No Worker URL in the build: the in-app account cannot be used.
    case notConfigured
    case signedOut
    case signedIn
}

/// How one account choice appears in the account menu.
public enum MusicAccountAvailability: Equatable, Sendable {
    case available
    /// Can be chosen; the page then asks the user to sign in.
    case needsSignIn
    /// Shown as "尚未設定" and disabled.
    case notConfigured
}

/// The chosen account, kept across launches.
public struct MusicAccountSelection: Codable, Equatable, Sendable {
    public var chosen: MusicAccountKind

    public init(chosen: MusicAccountKind = .device) {
        self.chosen = chosen
    }

    public static func availability(of kind: MusicAccountKind, web: WebAccountStatus) -> MusicAccountAvailability {
        switch (kind, web) {
        case (.device, _): .available
        case (.web, .notConfigured): .notConfigured
        case (.web, .signedOut): .needsSignIn
        case (.web, .signedIn): .available
        }
    }

    /// The account the app uses. A build without a Worker URL falls back to the
    /// device account even if the in-app one was chosen in another build.
    public func effective(web: WebAccountStatus) -> MusicAccountKind {
        Self.availability(of: chosen, web: web) == .notConfigured ? .device : chosen
    }

    /// Choose an account; an unconfigured one is refused. Returns whether it changed.
    @discardableResult
    public mutating func choose(_ kind: MusicAccountKind, web: WebAccountStatus) -> Bool {
        guard Self.availability(of: kind, web: web) != .notConfigured, kind != chosen else { return false }
        chosen = kind
        return true
    }
}

/// The Worker that signs the Apple Music developer token
/// (`server/musickit-token-worker`). Its URL is a build setting, read from Info.plist.
public enum MusicKitWebConfig {
    /// Info.plist key, filled from the `NANO_MUSICKIT_WORKER_URL` build setting.
    #if CLIO_STORE
    public static let infoKey = "ClioMusicKitWorkerURL"
    #else
    public static let infoKey = "NanoMusicKitWorkerURL"
    #endif
    /// Every request to the Worker carries this header; the Worker refuses others.
    /// It is not a secret, only a filter against stray traffic.
    #if CLIO_STORE
    public static let clientHeader = "X-ClioPod-Client"
    #else
    public static let clientHeader = "X-Nano-Client"
    #endif
    #if CLIO_STORE
    public static let clientHeaderValue = "ClioPod-iOS/1"
    #else
    public static let clientHeaderValue = "NanoOnWatch-iOS/1"
    #endif

    /// The Worker URL, or nil when the build has none: missing, empty, an
    /// unexpanded `$(…)`, not https, or without a host.
    public static func workerURL(from value: Any?) -> URL? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              !raw.contains("$("),
              let url = URL(string: raw), url.scheme?.lowercased() == "https",
              let host = url.host(), !host.isEmpty
        else { return nil }
        return url
    }

    /// The token endpoint under the Worker URL.
    public static func tokenURL(worker: URL) -> URL {
        worker.appending(path: "token")
    }
}

// MARK: - Tokens

/// An Apple Music developer token (an ES256 JWT) handed out by the Worker.
public struct DeveloperToken: Codable, Equatable, Sendable {
    public var token: String
    public var expiresAt: Date

    public init(token: String, expiresAt: Date) {
        self.token = token
        self.expiresAt = expiresAt
    }

    public enum ParseError: Error, Equatable {
        case malformed
        case noExpiry
    }

    /// The Worker answers `{"token": "…", "expiresAt": <unix seconds>}`. When
    /// `expiresAt` is missing the JWT's own `exp` claim is used.
    public static func parse(workerResponse data: Data) throws -> DeveloperToken {
        struct Body: Decodable {
            var token: String
            var expiresAt: Double?
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data), body.token.split(separator: ".").count == 3
        else { throw ParseError.malformed }
        if let e = body.expiresAt { return DeveloperToken(token: body.token, expiresAt: Date(timeIntervalSince1970: e)) }
        guard let exp = jwtExpiry(body.token) else { throw ParseError.noExpiry }
        return DeveloperToken(token: body.token, expiresAt: exp)
    }

    /// The `exp` claim of a JWT (base64url payload), or nil.
    public static func jwtExpiry(_ jwt: String) -> Date? {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (obj["exp"] as? NSNumber)?.doubleValue
        else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    /// Usable if it is still valid `margin` seconds from now (a request in flight
    /// should not carry a token that expires on the way).
    public func isUsable(at now: Date, margin: TimeInterval = 300) -> Bool {
        expiresAt.timeIntervalSince(now) > margin
    }
}

/// What to do when an Apple Music API request fails. The API answers 401 for a
/// missing or expired developer token and 403 for an invalid or expired Music
/// User Token.
public enum MusicAPIFailureAction: Equatable, Sendable {
    /// Fetch a new developer token from the Worker and send the request again (once).
    case refreshDeveloperTokenAndRetry
    /// The developer token is still refused after a fresh one: the Worker or key is wrong.
    case developerTokenRejected
    /// Forget the Music User Token; the user must sign in again.
    case signInAgain
    case rateLimited(retryAfter: TimeInterval)
    case failed(status: Int)

    public static func decide(status: Int, attempt: Int, retryAfter: String? = nil) -> MusicAPIFailureAction? {
        switch status {
        case 200..<300: return nil
        case 401: return attempt == 0 ? .refreshDeveloperTokenAndRetry : .developerTokenRejected
        case 403: return .signInAgain
        case 429: return .rateLimited(retryAfter: retryAfter.flatMap(TimeInterval.init).map { max(0, $0) } ?? 5)
        default: return .failed(status: status)
        }
    }
}
