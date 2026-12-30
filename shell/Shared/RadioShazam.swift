import AVFoundation
import Foundation
import NanoOnWatchCore
import os
import ShazamKit

/// "標記" with ShazamKit, shared by the watch app and the iPhone app. watchOS
/// cannot tap AVPlayer's audio (`audioTapProcessor` is unavailable there), and the
/// microphone would hear the room, not the headphones, so it is not used on either
/// device. The tagger downloads ~12 s of the same stream on its own connection,
/// decodes it with AVAudioFile, mixes to 44.1 kHz mono and matches that signature.
/// HLS streams (segment playlists) and failures return nil, and the caller falls
/// back to the stream's own title/artist.
enum RadioShazam {
    nonisolated static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "radio")

    struct Match: Sendable { let title: String; let artist: String; let appleMusicID: String? }

    /// Seconds of stream audio to match; ShazamKit needs a few seconds, more helps.
    nonisolated static let snippetSeconds = 12.0

    nonisolated static func identify(_ station: RadioStation) async -> Match? {
        guard let url = URL(string: station.streamURL) else {
            log.info("shazam: skipped (bad url)")
            return nil
        }
        do {
            let file: URL
            if station.isHLS || url.pathExtension.lowercased() == "m3u8" {
                file = try await downloadHLSSnippet(url)
            } else {
                file = try await downloadSnippet(url, codec: station.codec, bitrate: station.bitrate)
            }
            defer { try? FileManager.default.removeItem(at: file) }
            let signature = try await signature(of: file)
            guard signature.duration >= 1.5 else {
                log.info("shazam: signature too short (\(signature.duration, format: .fixed(precision: 1)) s)")
                return nil
            }
            log.info("shazam: signature \(signature.duration, format: .fixed(precision: 1)) s")
            switch await SHSession().result(from: signature) {
            case let .match(match):
                guard let item = match.mediaItems.first, let title = item.title else { return nil }
                log.info("shazam: match \(item.artist ?? "", privacy: .public) — \(title, privacy: .public)")
                return Match(title: title, artist: item.artist ?? "", appleMusicID: item.appleMusicID)
            case .noMatch:
                log.info("shazam: no match")
                return nil
            case let .error(error, _):
                log.error("shazam: \(String(describing: error), privacy: .public)")
                return nil
            }
        } catch {
            log.error("shazam: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Downloads the latest ~12 s of media segments from an HLS (.m3u8) live stream.
    nonisolated private static func downloadHLSSnippet(_ playlistURL: URL) async throws -> URL {
        let (playlistText, baseURL) = try await fetchText(playlistURL)
        var mediaText = playlistText
        var mediaBase = baseURL

        // If this is a master playlist, follow the first variant stream.
        if mediaText.contains("#EXT-X-STREAM-INF") {
            let lines = mediaText.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            if let variantLine = lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
               let variantURL = URL(string: variantLine, relativeTo: mediaBase)?.absoluteURL {
                let resolved = try await fetchText(variantURL)
                mediaText = resolved.0
                mediaBase = resolved.1
            }
        }

        let lines = mediaText.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        var segments: [(url: URL, duration: Double)] = []
        var nextDuration = 4.0
        for line in lines {
            if line.hasPrefix("#EXTINF:") {
                let raw = line.dropFirst("#EXTINF:".count).split(separator: ",").first.map(String.init) ?? ""
                nextDuration = Double(raw) ?? 4.0
            } else if !line.isEmpty && !line.hasPrefix("#"),
                      let segURL = URL(string: line, relativeTo: mediaBase)?.absoluteURL {
                segments.append((segURL, nextDuration))
            }
        }
        guard !segments.isEmpty else { throw URLError(.cannotDecodeContentData) }

        // Take the most recent segments totaling ~12 seconds (at most 4 segments).
        var chosen: [URL] = []
        var total = 0.0
        for seg in segments.reversed() {
            chosen.insert(seg.url, at: 0)
            total += seg.duration
            if total >= snippetSeconds || chosen.count >= 4 { break }
        }

        var combined = Data()
        var detectedExt = "ts"
        for segURL in chosen {
            var req = URLRequest(url: segURL, timeoutInterval: 10)
            req.setValue(RadioBrowser.userAgent, forHTTPHeaderField: "User-Agent")
            let (segData, resp) = try await URLSession.shared.data(for: req)
            if combined.isEmpty {
                let pathExt = segURL.pathExtension.lowercased()
                let mime = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
                if pathExt == "aac" || mime.contains("aac") { detectedExt = "aac" }
                else if pathExt == "mp3" || mime.contains("mpeg") { detectedExt = "mp3" }
                else if pathExt == "m4s" || pathExt == "m4a" || mime.contains("mp4") { detectedExt = "m4a" }
                else { detectedExt = "ts" }
            }
            combined.append(segData)
            if combined.count >= 1_500_000 { break }
        }
        guard !combined.isEmpty else { throw URLError(.zeroByteResource) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("radio-hls-\(UUID().uuidString).\(detectedExt)")
        try combined.write(to: file)
        log.info("shazam: downloaded HLS \(combined.count) bytes (\(chosen.count) segs, \(detectedExt, privacy: .public))")
        return file
    }

    nonisolated private static func fetchText(_ url: URL) async throws -> (String, URL) {
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(RadioBrowser.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let text = String(data: data, encoding: .utf8) else { throw URLError(.cannotDecodeContentData) }
        return (text, resp.url ?? url)
    }

    /// Read the first ~12 s of the stream (no ICY metadata interleaved) into a temp file.
    nonisolated private static func downloadSnippet(_ url: URL, codec: String, bitrate: Int) async throws -> URL {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(RadioBrowser.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("0", forHTTPHeaderField: "Icy-MetaData")
        let kbps = bitrate > 0 ? bitrate : 128
        let wanted = min(600_000, max(64_000, Int(Double(kbps) * 1000 / 8 * snippetSeconds)))
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        var data = Data()
        data.reserveCapacity(wanted)
        let started = Date()
        for try await b in bytes {
            data.append(b)
            if data.count >= wanted || Date().timeIntervalSince(started) > 16 { break }
        }
        let mime = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        // If server redirected or returned an HLS playlist despite !station.isHLS:
        if mime.contains("mpegurl") || String(data: data.prefix(16), encoding: .utf8)?.hasPrefix("#EXTM3U") == true {
            return try await downloadHLSSnippet(response.url ?? url)
        }
        let ext = detectAudioExtension(codec: codec, mime: mime, data: data)
        let trimmed = trimToSyncFrame(data, ext: ext)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("radio-snippet-\(UUID().uuidString).\(ext)")
        try trimmed.write(to: file)
        log.info("shazam: downloaded \(trimmed.count) bytes (\(ext, privacy: .public), mime=\(mime, privacy: .public))")
        return file
    }

    nonisolated private static func detectAudioExtension(codec: String, mime: String, data: Data) -> String {
        let c = codec.uppercased()
        if mime.contains("aac") || mime.contains("aacp") || c.contains("AAC") { return "aac" }
        if mime.contains("mp4") || mime.contains("m4a") { return "m4a" }
        if mime.contains("mpeg") || mime.contains("mp3") || c.contains("MP3") { return "mp3" }
        // Inspect sync word if metadata says UNKNOWN.
        if data.count >= 2 {
            for i in 0..<min(data.count - 1, 4096) {
                if data[i] == 0xFF {
                    let b1 = data[i + 1]
                    if (b1 & 0xF6) == 0xF0 { return "aac" } // ADTS AAC sync
                    if (b1 & 0xE0) == 0xE0 { return "mp3" } // MPEG audio sync
                }
            }
        }
        return "mp3"
    }

    /// Skips partial leading bytes from a live Icecast/Shoutcast stream so decoders
    /// start cleanly on a valid frame boundary.
    nonisolated private static func trimToSyncFrame(_ data: Data, ext: String) -> Data {
        guard ext == "aac" || ext == "mp3", data.count > 16 else { return data }
        for i in 0..<min(data.count - 1, 4096) where data[i] == 0xFF {
            let b1 = data[i + 1]
            let match = (ext == "aac") ? ((b1 & 0xF6) == 0xF0) : ((b1 & 0xE0) == 0xE0)
            if match { return i == 0 ? data : data.subdata(in: i..<data.count) }
        }
        return data
    }

    /// Decode, mix to 44.1 kHz mono and build the ShazamKit signature.
    /// Tries AVAssetReader first on iOS (handles HLS .ts, .m4a, .aac, .mp3), then AVAudioFile fallback.
    nonisolated private static func signature(of file: URL) async throws -> SHSignature {
        #if os(iOS)
        if let sig = try? await signatureWithAssetReader(of: file), sig.duration >= 1.5 {
            return sig
        }
        #endif
        return try signatureWithAudioFile(of: file)
    }

    #if os(iOS)
    nonisolated private static func signatureWithAssetReader(of file: URL) async throws -> SHSignature {
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else { throw URLError(.cannotDecodeContentData) }
        let reader = try AVAssetReader(asset: asset)
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? URLError(.cannotDecodeContentData) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let generator = SHSignatureGenerator()
        while let sample = output.copyNextSampleBuffer() {
            defer { CMSampleBufferInvalidate(sample) }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            let frames = AVAudioFrameCount(length / MemoryLayout<Float>.size)
            guard frames > 0, let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
                  let channel = pcm.floatChannelData?[0] else { continue }
            pcm.frameLength = frames
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: channel)
            try generator.append(pcm, at: nil)
        }
        return generator.signature()
    }
    #endif

    nonisolated private static func signatureWithAudioFile(of file: URL) throws -> SHSignature {
        let audio = try AVAudioFile(forReading: file)
        let target = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        guard let converter = AVAudioConverter(from: audio.processingFormat, to: target) else {
            throw URLError(.cannotDecodeContentData)
        }
        let generator = SHSignatureGenerator()
        let chunk: AVAudioFrameCount = 8192
        var finished = false
        while !finished {
            let input = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: chunk)!
            do {
                try audio.read(into: input, frameCount: chunk)
            } catch {
                break // a cut-off last frame: use what decoded
            }
            if input.frameLength == 0 { break }
            let ratio = target.sampleRate / audio.processingFormat.sampleRate
            let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(chunk) * ratio) + 1024)!
            nonisolated(unsafe) var supplied = false
            var error: NSError?
            converter.convert(to: output, error: &error) { _, status in
                if supplied {
                    status.pointee = .noDataNow
                    return nil
                }
                supplied = true
                status.pointee = .haveData
                return input
            }
            if let error { throw error }
            if output.frameLength > 0 { try generator.append(output, at: nil) }
            finished = audio.framePosition >= audio.length
        }
        return generator.signature()
    }
}
