#if DEBUG
import Darwin
import NanoOnWatchCore
import struct NanoOnWatchCore.MusicTrack
import os
import SwiftUI

/// Debug only: repeatable workloads for `xctrace` runs (docs/NANO6-PERF.md).
/// `-nano6DebugPerfLibrary N` adds N browse-only songs, `-nano6DebugPerfNav YES` walks
/// Home → Music → Songs → Now Playing → Home every 0.5 s, `-nano6DebugPerfScroll YES`
/// scrolls the open list two rows every 0.1 s. The first frame after launch is logged.
@MainActor
enum DebugPerfDriver {
    static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "perf")
    private static var loggedFirstFrame = false

    static var scrolls: Bool { UserDefaults.standard.bool(forKey: "nano6DebugPerfScroll") }

    /// Milliseconds since the process started (kinfo_proc start time).
    static func sinceProcessStart() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_un.__p_starttime
        let startSeconds = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return (Date().timeIntervalSince1970 - startSeconds) * 1000
    }

    static func rootAppeared() {
        guard !loggedFirstFrame else { return }
        loggedFirstFrame = true
        // The frame is committed at the end of this run-loop turn.
        DispatchQueue.main.async {
            log.info("first frame \(sinceProcessStart(), format: .fixed(precision: 1)) ms after process start")
        }
    }

    static func start(store: PlayerOSStore) {
        let defaults = UserDefaults.standard
        let extra = defaults.integer(forKey: "nano6DebugPerfLibrary")
        if extra > 0 {
            var rng = SeededGenerator(seed: 0x6E616E6F)
            let words = ["Blue", "Night", "River", "Echo", "Glass", "Summer", "Paper", "Velvet", "Neon", "Silver",
                         "Golden", "Quiet", "Wild", "Lonely", "Electric", "Broken", "Northern", "Hidden"]
            let tracks = (0..<extra).map { i -> MusicTrack in
                let t = "\(words[Int(rng.next() % UInt64(words.count))]) \(words[Int(rng.next() % UInt64(words.count))]) \(i)"
                return MusicTrack(id: "perf-\(i)", title: t, artist: "Artist \(i % 97)", album: "Album \(i % 211)",
                                  genre: "Pop", duration: 180, source: .appleMusic)
            }
            store.appleMusicLibrary = MusicLibrary(tracks: tracks, playlists: [])
        }
        if defaults.string(forKey: "nano6DebugThenRoute") == "musicList" {
            store.push(.musicMenu)
            store.push(.musicList(.songs))
        }
        if defaults.bool(forKey: "nano6DebugPerfNav") {
            Task {
                while !Task.isCancelled {
                    store.popToHome()
                    try? await Task.sleep(for: .milliseconds(500))
                    store.push(.musicMenu)
                    try? await Task.sleep(for: .milliseconds(500))
                    store.push(.musicList(.songs))
                    try? await Task.sleep(for: .milliseconds(500))
                    let local = store.catalog.songs.filter(\.isPlayable)
                    if !local.isEmpty { store.playFromList(local, startAt: 0) } else { store.push(.nowPlaying) }
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
        }
    }

    /// Scroll the list down two rows every 0.1 s, then back to the top.
    static func autoScroll(_ proxy: ScrollViewProxy, rows: Int) async {
        guard scrolls, rows > 0 else { return }
        var row = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            row = row + 2 >= rows ? 0 : row + 2
            withAnimation(.nano(PlayerTransitions.debugAutoScroll)) { proxy.scrollTo(row, anchor: .top) }
        }
    }
}

/// SplitMix64: a small seeded generator so the workload is the same on every run.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
#endif
