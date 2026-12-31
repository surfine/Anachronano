import AVFoundation
import MediaPlayer
import NanoOnWatchCore
import Network
import Speech

/// Lyrics saved in a song file seldom have times. ClioPod listens to the file on
/// this device, once, and puts each line where it is sung (`LyricsAligner`). Only
/// songs whose sound can be read: imported ones and files in the music library.
/// Apple Music's own songs are protected, so theirs stay as they came.
@MainActor
final class ClioLyricsTiming {
    static let shared = ClioLyricsTiming()

    /// Kept after it ends: a song that could not be heard is not tried again until another has played.
    private var work: (key: ClioLyricsStore.Key, text: String, task: Task<Void, Never>)?

    /// The song playing has lyrics without times. Cheap to ask again and again.
    func want(_ lyrics: TimedLyrics, song id: String?, title: String, artist: String, duration: TimeInterval) {
        let store = ClioLyricsStore.shared
        let key = ClioLyricsStore.Key(title: title, artist: artist, duration: duration)
        guard let id, !lyrics.isSynced, !lyrics.instrumental,
              work?.key != key || work?.text != lyrics.text, store.needsTiming(lyrics, key) else { return }
        work?.task.cancel()
        work = (key, lyrics.text, Task {
            #if DEBUG
            if let heard = ClioDebug.heardWords {
                return store.keepTiming(LyricsAligner.timed(lyrics, heard: heard, duration: duration), of: lyrics, key)
            }
            #endif
            if await store.loadTiming(lyrics, key) { return }
            // Songs skipped past are not worth the battery.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let url = Self.sound(of: id) else { return }
            let power = ProcessInfo.processInfo
            guard !power.isLowPowerModeEnabled, power.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return }
            do {
                // Nil: the language can't be recognized here. Not the song's fault, so nothing is kept.
                guard let heard = try await Self.hear(url, lyrics) else { return }
                try Task.checkCancellation()
                let timed = await Self.align(lyrics, heard, duration)
                store.keepTiming(timed, of: lyrics, key)
            } catch {}
        })
    }

    private static func sound(of id: String) -> URL? {
        if ImportedSongLibrary.isImportedID(id) { return ImportedSongStore.shared.fileURL(id: id) }
        #if os(iOS)
        guard MPMediaLibrary.authorizationStatus() == .authorized, let number = UInt64(id) else { return nil }
        let query = MPMediaQuery.songs()
        query.addFilterPredicate(MPMediaPropertyPredicate(value: NSNumber(value: number), forProperty: MPMediaItemPropertyPersistentID))
        return query.items?.first?.assetURL
        #else
        return nil
        #endif
    }

    @concurrent private static func align(_ lyrics: TimedLyrics, _ heard: [LyricsAligner.Word], _ duration: TimeInterval) async -> TimedLyrics? {
        LyricsAligner.timed(lyrics, heard: heard, duration: duration)
    }

    @concurrent private static func hear(_ url: URL, _ lyrics: TimedLyrics) async throws -> [LyricsAligner.Word]? {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: LyricsAligner.speechLanguage(of: lyrics)))
        else { return nil }
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            // The language's model is large, and nobody asked for it: never over mobile data.
            guard await onOrdinaryNetwork() else { return nil }
            try await request.downloadAndInstall()
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else { return nil }
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .utility, modelRetention: .whileInUse))
        // The words it will hear, so that it expects them.
        let context = AnalysisContext()
        context.contextualStrings[.general] = Array(Set(lyrics.lines.map(\.text).filter { !$0.isEmpty }))
        try? await analyzer.setContext(context)

        let (inputs, feed) = AsyncStream.makeStream(of: AnalyzerInput.self)
        return try await withTaskCancellationHandler {
            try await analyzer.start(inputSequence: inputs)
            async let words = {
                var words: [LyricsAligner.Word] = []
                for try await result in module.results {
                    for run in result.text.runs {
                        guard let time = run.audioTimeRange, time.start.seconds.isFinite, time.end.seconds.isFinite else { continue }
                        words.append(.init(text: String(result.text[run.range].characters), start: time.start.seconds, end: time.end.seconds))
                    }
                }
                return words
            }()
            do {
                try await read(url, as: format) { feed.yield($0) }
                feed.finish()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                feed.finish()
                await analyzer.cancelAndFinishNow()
                throw error
            }
            return try await words
        } onCancel: {
            feed.finish()
            Task { await analyzer.cancelAndFinishNow() }
        }
    }

    /// The song's sound in the recognizer's format. An asset reader opens the
    /// music library's addresses too, which `AVAudioFile` does not.
    private nonisolated static func read(_ url: URL, as format: AVAudioFormat, to feed: (AnalyzerInput) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw CocoaError(.fileReadUnknown) }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: format.settings.merging([AVFormatIDKey: kAudioFormatLinearPCM]) { $1 })
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw CocoaError(.fileReadUnknown) }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let count = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
            guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else { continue }
            buffer.frameLength = count
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                                                               into: buffer.mutableAudioBufferList) == noErr else { continue }
            nonisolated(unsafe) let sound = buffer
            feed(AnalyzerInput(buffer: sound))
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
    }

    private nonisolated static func onOrdinaryNetwork() async -> Bool {
        let monitor = NWPathMonitor()
        for await path in monitor { return path.status == .satisfied && !path.isExpensive && !path.isConstrained }
        return false
    }
}
