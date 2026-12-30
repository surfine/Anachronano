#if DEBUG
import AVFoundation
import NanoOnWatchCore
import UIKit

/// Debug only (`-nanoPhoneDemo YES`): stand-in content for Simulator screenshots,
/// because the Simulator's music and photo libraries are empty. Every tab shows a
/// "示範資料" banner while it is on. The IDs match the watch's
/// `-nano6DebugLoopbackSync` library, so a watch that ran it reports them as on
/// the watch. Nothing here is real user data and none of it ships in Release.
enum DemoData {
    static func musicLibrary() -> PhoneLibrary {
        func t(_ id: String, _ title: String, _ artist: String, _ album: String, _ genre: String, _ n: Int,
               _ seconds: Double = 24, _ avail: TrackAvailability = .transferable, art: Bool = false) -> PhoneTrack {
            PhoneTrack(metadata: TrackMetadata(id: id, title: title, artist: artist, album: album, genre: genre,
                                               duration: seconds, trackNumber: n, discNumber: 1),
                       availability: avail, estimatedBytes: PhoneTrack.estimatedBytes(duration: seconds), hasArtwork: art)
        }
        let tracks = [
            t("seed-01", "Alpha Wave", "The Oscillators", "Waves", "Electronic", 1, art: true),
            t("seed-02", "Beta Wave", "The Oscillators", "Waves", "Electronic", 2, art: true),
            t("seed-03", "Gamma Wave", "The Oscillators", "Waves", "Electronic", 3, art: true),
            t("seed-04", "A 440", "Sine Ensemble", "Pure Tones", "Classical", 1),
            t("seed-05", "Middle C", "Sine Ensemble", "Pure Tones", "Classical", 2),
            t("seed-06", "Concert Pitch", "Sine Ensemble", "Greatest Hits", "Classical", 1),
            t("seed-07", "Duty Cycle", "Square Wave Trio", "Greatest Hits", "Jazz", 1),
            t("seed-08", "Harmonics", "Square Wave Trio", "Greatest Hits", "Jazz", 2),
            t("seed-09", "Infrared", "Ångström Unit", "Spectrum", "Ambient", 1, art: true),
            t("seed-10", "Ultraviolet", "Ångström Unit", "Spectrum", "Ambient", 2, art: true),
            t("seed-11", "Sub Bass", "4 Hertz", "Low End", "Electronic", 1),
            t("seed-12", "正弦", "週波數", "調和", "Pop", 1),
            t("demo-13", "White Noise", "4 Hertz", "Low End", "Electronic", 2, 180),
            t("demo-14", "Pink Noise", "4 Hertz", "Low End", "Electronic", 3, 200),
            t("demo-15", "Sawtooth", "Square Wave Trio", "Edges", "Jazz", 1, 240),
            t("demo-am1", "Apple Music 的歌曲", "Apple Music", "訂閱內容", "Pop", 1, 210, .protected),
            t("demo-am2", "另一首串流歌曲", "Apple Music", "訂閱內容", "Pop", 2, 190, .protected),
            t("demo-cloud", "只在 iCloud 的歌", "iCloud 音樂資料庫", "未下載", "Rock", 1, 230, .notDownloaded),
        ]
        return PhoneLibrary(tracks: tracks, playlists: [
            PlaylistMetadata(id: "loop-pl1", name: "Morning Tones", trackIDs: ["seed-04", "seed-01", "seed-09", "seed-12", "demo-am1"]),
            PlaylistMetadata(id: "loop-pl2", name: "Low Frequencies", trackIDs: ["seed-11", "seed-09"]),
            PlaylistMetadata(id: "demo-pl3", name: "Noise", trackIDs: ["demo-13", "demo-14"]),
        ])
    }

    static let photoColors: [(UInt32, UInt32)] = [
        (0x0F172A, 0x38BDF8), (0x14532D, 0x86EFAC), (0x7C2D12, 0xFDBA74), (0x4C1D95, 0xC4B5FD),
        (0x831843, 0xF9A8D4), (0x1E3A8A, 0xFDE68A), (0x134E4A, 0x5EEAD4), (0x3F3F46, 0xE4E4E7),
        (0x78350F, 0xFCD34D), (0x1F2937, 0xA78BFA), (0x064E3B, 0xFDE047), (0x450A0A, 0xFCA5A5),
    ]

    static func photoCatalog() -> PhonePhotoCatalog {
        let photos = photoColors.indices.map {
            PhotoMetadata(id: "LOOP-\($0)/L0/001", date: Date(timeIntervalSince1970: 1_797_000_000 + Double($0 / 3) * 86_400 + Double($0) * 600))
        }
        return PhonePhotoCatalog(photos: photos, albums: [
            PhotoAlbumMetadata(id: "loop-al1", name: "Sky", photoIDs: [photos[0].id, photos[5].id, photos[3].id]),
            PhotoAlbumMetadata(id: "loop-al2", name: "Garden", photoIDs: [photos[1].id, photos[6].id]),
            PhotoAlbumMetadata(id: "demo-al3", name: "旅行", photoIDs: Array(photos[9...11].map(\.id))),
        ])
    }

    /// Used only until the paired watch reports.
    static func inventory() -> WatchInventory {
        let lib = musicLibrary()
        var tracks: [String: InventoryTrack] = [:]
        for t in lib.tracks.prefix(12) {
            tracks[t.id] = InventoryTrack(digest: SyncDigest.track(t.metadata), hasArtwork: t.hasArtwork, bytes: t.estimatedBytes)
        }
        let gb: Int64 = 1_000_000_000
        return WatchInventory(tracks: tracks, playlists: [:], photos: Set(photoCatalog().photos.prefix(7).map(\.id)),
                              capacity: WatchCapacity(totalBytes: 64 * gb, freeBytes: 41 * gb, musicBytes: 3 * gb,
                                                      photoBytes: gb / 2, memoBytes: gb / 20))
    }

    static func color(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    static func photoImage(id: String) -> UIImage? {
        let digits = id.drop(while: { !$0.isNumber }).prefix(while: \.isNumber)
        let c = photoColors[(Int(digits) ?? 0) % photoColors.count]
        let size = CGSize(width: 640, height: 480)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let colors = [color(c.0).cgColor, color(c.1).cgColor] as CFArray
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(g, start: CGPoint(x: 0, y: size.height), end: CGPoint(x: size.width, y: 0), options: [])
            UIColor(red: 1, green: 0.97, blue: 0.84, alpha: 1).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 420, y: 80, width: 120, height: 120))
        }
    }

    static func writePhoto(id: String, to url: URL) throws -> URL {
        guard let data = photoImage(id: id)?.jpegData(compressionQuality: 0.8) else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: url)
        return url
    }

    static func writeTone(to url: URL, seconds: Double, hz: Double = 440) throws -> URL {
        let rate = 44_100.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        try? FileManager.default.removeItem(at: url)
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let n = Int(rate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n))!
        buffer.frameLength = AVAudioFrameCount(n)
        let s = buffer.floatChannelData![0]
        for i in 0..<n { s[i] = Float(0.2 * sin(2 * .pi * hz * Double(i) / rate)) }
        try file.write(from: buffer)
        return url
    }

    static func memos(in folder: URL) -> [ReceivedMemoStore.Memo] {
        let base = Date(timeIntervalSince1970: 1_797_400_000)
        let specs: [(String, VoiceMemoTag, Double, Double)] = [("demo-memo-1", .idea, 0, 3.9), ("demo-memo-2", .meeting, -86_400, 6.2),
                                                               ("demo-memo-3", .memo, -3 * 86_400, 2.5)]
        return specs.compactMap { id, tag, offset, seconds in
            let date = base.addingTimeInterval(offset)
            let name = VoiceMemoNaming.fileName(for: date, id: id)
            let url = folder.appending(path: name)
            if !FileManager.default.fileExists(atPath: url.path) { _ = try? writeTone(to: url, seconds: seconds, hz: 330) }
            return ReceivedMemoStore.Memo(record: VoiceMemoRecord(id: id, date: date, duration: seconds, tag: tag, fileName: name),
                                          fileName: name, receivedAt: date.addingTimeInterval(600))
        }
    }
}
#endif
