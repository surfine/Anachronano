#if PUBLIC_EDITION
import Foundation
import NanoOnWatchCore
import Observation
import UIKit

/// The objects the public iPhone shell shares. Same playback, clock, fitness and
/// memo engines as the personal edition, without ClioPod's screens.
@MainActor
@Observable
final class ClioRuntime {
    static let shared = ClioRuntime()

    let imported: ImportedSongStore
    let accounts: MusicAccountModel
    let radio: PlayerRadio
    let local: ImportedSongPlayer
    let playback: PlayerPlayback
    let clock: ClioClockModel
    let fitness: ClioFitnessModel
    let podcasts = PlayerPodcastModel.shared
    let photos = PlayerPhotoLibrary.shared
    let videos = ImportedVideoStore.shared
    let watchSync = PhoneSyncModel()
    @ObservationIgnored private(set) lazy var memos = ClioMemos(store: watchSync.memos)

    var linkReceiver: ((Nano7DeepLink) -> Void)?
    var passShown: ((PassPayload) -> Void)?
    var openReplica: ((String) -> Void)?
    var lastReplica: (() -> String)?
    var showsLyrics = false
    var route: ClioRoute = .home
    private var started = false

    private init() {
        imported = .shared
        accounts = MusicAccountModel(demo: false)
        radio = PlayerRadio()
        local = ImportedSongPlayer(store: .shared)
        playback = PlayerPlayback(accounts: accounts, local: local, radio: radio)
        watchSync.attach(playback: playback)
        clock = .shared
        clock.stopMusic = { [playback] in
            if playback.nowPlaying?.isPlaying == true { _ = playback.handle(.pause) }
        }
        fitness = ClioFitnessModel()
    }

    static func prepareLaunch() {
        ClioMusicToken.install()
    }

    func start() async {
        guard !started else { return }
        started = true
        await watchSync.start()
        ImportedSongStore.shared.becameActive()
    }

    func becameActive() async {
        watchSync.becameActive()
        ImportedSongStore.shared.becameActive()
    }

    func recordMemo() async {
        guard memos.recorder.phase == .idle else { return }
        let info = playback.nowPlaying
        let heard = info.flatMap { $0.isPlaying ? [$0.title, $0.artist].filter { !$0.isEmpty }.joined(separator: ", ") : nil }
        memos.recorder.onEnd = { [weak self] memo in
            guard let self else { return }
            if heard != nil { _ = playback.handle(.play) }
            if let memo {
                memos.latest = memo.id
                memos.open()
            }
        }
        await memos.recorder.start(heard: heard) { _ = playback.handle(.pause) }
    }

    func playPass(_ pass: PassPayload) async {}

    func handleIncoming(_ url: URL) async {
        if let link = PlayerDeepLink(url: url) {
            linkReceiver?(link)
        }
    }
}

/// Pages the memo intent can name. The public shell has no ClioPod screens.
enum ClioRoute: String {
    case home, memos
}

/// Lyrics already fetched for a song. The public shell does not look lyrics up.
@MainActor
final class ClioLyricsStore {
    static let shared = ClioLyricsStore()
    func cachedText(for track: TrackMetadata) -> String? { nil }
}

/// The Christmas song's identity, so imported-song lookup still compiles.
/// This edition does not ship the song.
@MainActor
enum ClioCarol {
    static let id = ImportedSongLibrary.idPrefix + "cliopod-jingle-bells"
    static let file: URL? = nil
    static let song = ImportedSong(
        id: id, storedName: "jingle-bells.m4a", originalName: "jingle-bells.m4a",
        title: "Jingle Bells", artist: "ClioPod", album: "Merry Christmas", duration: 73.4,
        byteCount: 0, contentHash: "", addedAt: .distantPast, genre: "Holiday",
        composer: "James Pierpont", year: 2026, lyrics: nil)
    static let entry = ImportedSongLibrary.entry(for: song)
}

/// Workout goal the fitness engine reads. The ClioPod sheet that edits it is not
/// in this edition.
enum ClioGoal {
    static var saved: WorkoutGoal? {
        UserDefaults.standard.string(forKey: "cliopod.fitness.goal").flatMap(WorkoutGoal.init(metadataValue:))
    }
}

@MainActor
@Observable
final class ClioFitnessPlan {
    static let shared = ClioFitnessPlan()
    var goal: WorkoutGoal? = ClioGoal.saved
    private init() {}
}

/// Public edition: nano 7 and nano 6 share pages; there is no ClioPod face.
@MainActor
struct FaceLanding {
    let router: Nano7Router
    let runtime: ClioRuntime

    func land(on face: AppFace, _ landing: FaceSwitch.Landing) {
        if landing == .keep { return }
        switch face {
        case .nano:
            if landing == .home { router.land(on: nil) }
            else if landing == .settings { router.land(on: .settings) }
        case .nano6:
            let store = NanoServices.shared.store
            if landing == .home { store.navigationStack = [] }
            else if landing == .settings { store.navigationStack = [.settings] }
        case .clio:
            break
        }
    }
}

class PublicAppDelegate: NSObject, UIApplicationDelegate {}
#endif
