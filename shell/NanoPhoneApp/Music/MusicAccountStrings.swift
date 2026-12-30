import Foundation
import NanoOnWatchCore

/// Short strings for the Apple Music account states. Shared by the music backend
/// and the ClioPod screens; the original app resolves the same wording it always had.
@MainActor
enum PlayerAccountStrings {
    static var offline: String { String(localized: "You're offline. Songs in the cloud can't play.") }
    static var cloudOnlyOffline: String { String(localized: "This song is in the cloud. It can't play offline.") }
    /// Also said to someone who never subscribed.
    static var expiredTitle: String { String(localized: "Playing this needs an Apple Music subscription.") }
    static var noAccessTitle: String { noAccess }
    static var noAccess: String { String(localized: "Music access is off.") }
    static var songsMissing: String { String(localized: "Couldn't find these songs.") }
    static var songNotInCatalog: String { String(localized: "Apple Music doesn't have this song.") }
    static var nothingPlayable: String { String(localized: "None of these songs can play.") }
    static var playlistMissing: String { String(localized: "Couldn't find this playlist.") }
}
