#if DEBUG
import AVFoundation
import CoreGraphics
import ImageIO
import NanoOnWatchCore
import os
import UniformTypeIdentifiers

/// Debug only: `-nano6DebugSeedLibrary YES` fills an empty library with tones the
/// app synthesises itself (no recorded music, nothing copyrighted, nothing in git)
/// and imports them through the same `LibraryStore.importTrack` path the iPhone
/// sync uses. The names exercise the list rules: "The" articles, accents, numbers,
/// CJK, missing tags, two albums with one name, podcasts, an audiobook, iTunes U.
@MainActor
enum DebugLibrarySeeder {
    static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "seed")

    struct Seed {
        let meta: TrackMetadata
        let hz: Double
        let art: (UInt32, UInt32)?
    }

    static func seeds() -> [Seed] {
        let d: (Int) -> Date = { Date(timeIntervalSince1970: 1_780_000_000 + Double($0) * 86_400 * 7) }
        func song(_ id: String, _ title: String, _ artist: String, _ album: String, _ genre: String,
                  _ composer: String, _ track: Int, _ hz: Double, rating: Int = 0, plays: Int = 0,
                  albumArtist: String = "", art: (UInt32, UInt32)? = nil, seconds: Double = 24) -> Seed {
            Seed(meta: TrackMetadata(id: id, title: title, artist: artist, albumArtist: albumArtist, album: album,
                                     genre: genre, composer: composer, duration: seconds, trackNumber: track,
                                     discNumber: 1, playCount: plays, rating: rating),
                 hz: hz, art: art)
        }
        return [
            song("seed-01", "Alpha Wave", "The Oscillators", "Waves", "Electronic", "J. Fourier", 1, 220, rating: 4, plays: 12, art: (0x1E3A8A, 0x38BDF8)),
            song("seed-02", "Beta Wave", "The Oscillators", "Waves", "Electronic", "J. Fourier", 2, 247, plays: 3, art: (0x1E3A8A, 0x38BDF8)),
            song("seed-03", "Gamma Wave", "The Oscillators", "Waves", "Electronic", "J. Fourier", 3, 262, art: (0x1E3A8A, 0x38BDF8)),
            song("seed-04", "A 440", "Sine Ensemble", "Pure Tones", "Classical", "H. Helmholtz", 1, 440, rating: 5, plays: 30),
            song("seed-05", "Middle C", "Sine Ensemble", "Pure Tones", "Classical", "H. Helmholtz", 2, 261.6),
            song("seed-06", "Concert Pitch", "Sine Ensemble", "Greatest Hits", "Classical", "H. Helmholtz", 1, 415),
            song("seed-07", "Duty Cycle", "Square Wave Trio", "Greatest Hits", "Jazz", "", 1, 330, rating: 3),
            song("seed-08", "Harmonics", "Square Wave Trio", "Greatest Hits", "Jazz", "", 2, 392),
            song("seed-09", "Infrared", "Ångström Unit", "Spectrum", "Ambient", "", 1, 196, art: (0x7C2D12, 0xF59E0B)),
            song("seed-10", "Ultraviolet", "Ångström Unit", "Spectrum", "Ambient", "", 2, 523, art: (0x7C2D12, 0xF59E0B)),
            song("seed-11", "Sub Bass", "4 Hertz", "Low End", "Electronic", "", 1, 110),
            song("seed-12", "正弦", "週波數", "調和", "Pop", "", 1, 349),
            song("seed-13", "Field Recording", "", "", "", "", 0, 294),
            Seed(meta: TrackMetadata(id: "seed-p1", title: "Episode 1: Hertz", artist: "Tone Talk", album: "Tone Talk",
                                     genre: "Podcast", duration: 40, mediaKind: .podcast, releaseDate: d(0)), hz: 180, art: nil),
            Seed(meta: TrackMetadata(id: "seed-p2", title: "Episode 2: Decibels", artist: "Tone Talk", album: "Tone Talk",
                                     genre: "Podcast", duration: 40, mediaKind: .podcast, releaseDate: d(1)), hz: 200, art: nil),
            Seed(meta: TrackMetadata(id: "seed-b1", title: "Chapter 1", artist: "A. Reader", album: "A Book of Tones",
                                     genre: "Audiobook", duration: 40, mediaKind: .audiobook, trackNumber: 1), hz: 160, art: nil),
            Seed(meta: TrackMetadata(id: "seed-u1", title: "Lecture 1: Sound", artist: "Example University", album: "Acoustics 101",
                                     genre: "iTunes U", duration: 40, mediaKind: .iTunesU, releaseDate: d(2)), hz: 150, art: nil),
        ]
    }

    static func seedIfEmpty(_ library: LibraryStore, store: PlayerOSStore) {
        guard store.localLibrary.tracks.isEmpty else { return }
        let tmp = URL.temporaryDirectory.appending(path: "nano-seed", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        for seed in seeds() {
            let url = tmp.appending(path: "\(seed.meta.id).m4a")
            do {
                try writeTone(to: url, hz: seed.hz, seconds: seed.meta.duration)
                let art = seed.art.flatMap { artwork(top: $0.0, bottom: $0.1) }
                try library.importTrack(fileAt: url, metadata: seed.meta, artwork: art)
            } catch {
                log.error("seed \(seed.meta.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        try? library.upsertPlaylist(PlaylistMetadata(id: "seed-pl1", name: "Morning Tones", trackIDs: ["seed-04", "seed-01", "seed-09", "seed-12"]))
        try? library.upsertPlaylist(PlaylistMetadata(id: "seed-pl2", name: "Low Frequencies", trackIDs: ["seed-11", "seed-09"]))
        log.info("seeded \(store.localLibrary.tracks.count, privacy: .public) tracks")
    }

    /// A soft sine tone with a slow swell, AAC in M4A.
    static func writeTone(to url: URL, hz: Double, seconds: Double) throws {
        let rate = 44_100.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let total = Int(rate * seconds)
        let chunk = 4096
        var written = 0
        while written < total {
            let n = min(chunk, total - written)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
            buffer.frameLength = AVAudioFrameCount(n)
            let samples = buffer.floatChannelData![0]
            for i in 0..<n {
                let t = Double(written + i) / rate
                let swell = 0.6 + 0.4 * sin(2 * .pi * 0.25 * t)
                let edge = min(1, t / 0.05, (seconds - t) / 0.05)
                samples[i] = Float(0.25 * swell * max(0, edge) * sin(2 * .pi * hz * t))
            }
            try file.write(from: buffer)
            written += n
        }
    }

    /// A plain two-colour gradient standing in for album artwork (JPEG).
    static func artwork(top: UInt32, bottom: UInt32) -> Data? {
        let size = 240
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        func color(_ hex: UInt32) -> CGColor {
            CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: size), end: CGPoint(x: size, y: 0), options: [])
        guard let image = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
#endif
