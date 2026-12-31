import Foundation
import NanoOnWatchCore

/// Chooses the music account backend. ClioPod always uses the device account in
/// Release; Debug builds can substitute the screenshot stand-in with `-clioDemo YES`.
@MainActor
enum ClioBackendFactory {
    static func device(demo: Bool) -> any MusicAccountBackend {
        #if DEBUG
        if demo || ClioDebug.isDemo { return ClioDemoMusicBackend() }
        #endif
        return DeviceMusicBackend()
    }
}
