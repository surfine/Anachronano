@preconcurrency import MusicKit
import Foundation

/// Apple Music tokens for catalog requests.
///
/// The developer token comes from Info.plist (`ClioMusicKitDeveloperToken`), signed at
/// build time by Config/clio-musickit-token.mjs. MusicKit's automatic token goes through
/// a system service that can wait indefinitely on some networks (seen with a VPN on and,
/// at times, off); the app's own requests to api.music.apple.com work on those networks.
/// When the shipped token is missing or expired, the automatic token is used.
/// User tokens come from MusicKit (the inherited `MusicUserTokenProvider` behavior).
final class ClioMusicToken: MusicUserTokenProvider, MusicDeveloperTokenProvider, @unchecked Sendable {
    static let shared = ClioMusicToken()

    /// Routes every MusicKit data request (search, catalog, `.with`) through this provider.
    static func install() {
        MusicDataRequest.tokenProvider = shared
    }

    private let shipped: String?

    override init() {
        let value = (Bundle.main.object(forInfoDictionaryKey: "ClioMusicKitDeveloperToken") as? String)?
            .trimmingCharacters(in: .whitespaces)
        shipped = (value?.isEmpty == false && value?.hasPrefix("$(") == false) ? value : nil
        super.init()
    }

    /// The shipped token while it has more than a day left.
    var shippedToken: String? {
        guard let shipped, let expiry = Self.expiry(of: shipped),
              expiry.timeIntervalSinceNow > 86_400 else { return nil }
        return shipped
    }

    func developerToken(options: MusicTokenRequestOptions) async throws -> String {
        if let token = shippedToken { return token }
        return try await DefaultMusicTokenProvider().developerToken(options: options)
    }

    /// The `exp` claim of a JWT.
    static func expiry(of token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = claims["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
