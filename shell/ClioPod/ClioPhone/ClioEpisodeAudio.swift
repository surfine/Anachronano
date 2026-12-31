import AudioToolbox
import AVFoundation
import NanoOnWatchCore

/// Reads an episode's sound from any place in it, over HTTP, a small part at a
/// time. A transcript can then start where the listener is, within a second or
/// two, and nobody downloads an hour they never hear.
///
/// The system's `AVAudioFile` wants a whole local file. Here Audio File Services
/// reads through callbacks, and only the parts it asks for are fetched.
nonisolated final class ClioEpisodeAudio: @unchecked Sendable {
    private static let blockSize = 128 << 10
    /// Blocks fetched ahead once the reading goes on in order.
    private static let ahead = 5
    private static let kept = 14

    /// All reading happens here: the callbacks wait for the network.
    private let queue = DispatchQueue(label: "clio.episode-audio", qos: .userInitiated)
    private let session: URLSession
    private let original: URL

    // Guarded by `lock`.
    private let lock = NSCondition()
    private var blocks: [Int: Data] = [:]
    private var order: [Int] = []
    private var fetching: [Int: URLSessionDataTask] = [:]
    private var failure: Error?
    private var cancelled = false

    // Used on `queue` only, after `prepare`.
    private var source: URL
    private var size = 0
    /// The whole file, when the server cannot send parts.
    private var local: Data?
    private var localFile: URL?
    private var map: MP3Map?
    private var isMP3 = false
    /// Where the part that Audio File Services sees begins.
    private var base = 0
    private var opening = false
    private var lastBlock = -1
    private var file: AudioFileID?
    private var reader: ExtAudioFileRef?
    private var format: AVAudioFormat?

    init(url: URL) {
        original = url
        source = url
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpMaximumConnectionsPerHost = 6
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    deinit {
        if let reader { ExtAudioFileDispose(reader) }
        if let file { AudioFileClose(file) }
        if let localFile { try? FileManager.default.removeItem(at: localFile) }
        session.invalidateAndCancel()
    }

    /// Everything waiting ends with an error.
    func cancel() {
        lock.withLock {
            cancelled = true
            fetching.values.forEach { $0.cancel() }
            fetching = [:]
            lock.broadcast()
        }
        session.invalidateAndCancel()
    }

    /// Gets ready to read from `seconds` on. Returns the time of the first sample.
    @concurrent func open(at seconds: Double, format: AVAudioFormat) async throws -> Double {
        try await prepare()
        return try await onQueue { try self.openReader(at: seconds, format: format) }
    }

    /// The next `seconds` of sound; nil at the end of the episode.
    @concurrent func read(seconds: Double) async throws -> AVAudioPCMBuffer? {
        nonisolated(unsafe) let buffer = try await onQueue { try self.readBuffer(seconds: seconds) }
        return buffer
    }

    private func onQueue<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<T, Error>) in
                queue.async {
                    nonisolated(unsafe) let result = Result { try work() }
                    done.resume(with: result)
                }
            }
        } onCancel: { cancel() }
    }

    // MARK: Fetching

    private func request(_ range: Range<Int>, from url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        // A compressed answer would have other offsets.
        r.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return r
    }

    /// The first block, and with it the size and where the redirects end.
    @concurrent private func prepare() async throws {
        guard size == 0, local == nil else { return }
        if original.isFileURL {
            let data = try Data(contentsOf: original, options: .alwaysMapped)
            local = data
            size = data.count
            readHead(data.prefix(Self.blockSize))
            return
        }
        let (bytes, response) = try await session.bytes(for: request(0..<Self.blockSize, from: original))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap { Int($0) }
        guard http.statusCode == 206, let total, total > 0 else {
            bytes.task.cancel()
            let (tmp, _) = try await session.download(from: original)
            let kept = FileManager.default.temporaryDirectory.appending(path: "episode-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: tmp, to: kept)
            localFile = kept
            let data = try Data(contentsOf: kept, options: .alwaysMapped)
            local = data
            size = data.count
            readHead(data.prefix(Self.blockSize))
            return
        }
        var head = Data(capacity: Self.blockSize)
        for try await byte in bytes { head.append(byte) }
        size = total
        source = http.url ?? original
        lock.withLock { store(0, head) }
        readHead(head)
    }

    private func readHead(_ head: Data) {
        let tag = MP3Map.tagLength(head)
        isMP3 = tag > 0
        if tag + 8192 < head.count { map = MP3Map(head: head) }
        isMP3 = isMP3 || map != nil
    }

    /// With `lock` held.
    private func store(_ index: Int, _ data: Data) {
        blocks[index] = data
        order.append(index)
        while order.count > Self.kept { blocks[order.removeFirst()] = nil }
    }

    /// With `lock` held.
    private func fetch(_ index: Int, from url: URL? = nil) {
        let start = index * Self.blockSize
        guard start < size, !cancelled, blocks[index] == nil, fetching[index] == nil else { return }
        let range = start..<min(size, start + Self.blockSize)
        let url = url ?? source
        let task = session.dataTask(with: request(range, from: url)) { [weak self] data, response, error in
            guard let self else { return }
            lock.withLock {
                self.fetching[index] = nil
                if let data, (response as? HTTPURLResponse)?.statusCode == 206, data.count == range.count {
                    self.store(index, data)
                } else if url != self.original, !self.cancelled, error == nil {
                    // A signed address runs out: ask the publisher's again.
                    self.fetch(index, from: self.original)
                } else {
                    self.failure = error ?? URLError(.badServerResponse)
                }
                self.lock.broadcast()
            }
        }
        fetching[index] = task
        task.resume()
    }

    private func block(_ index: Int) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        let inOrder = index == lastBlock || index == lastBlock + 1
        lastBlock = index
        fetch(index)
        if inOrder { for next in 1...Self.ahead { fetch(index + next) } }
        while blocks[index] == nil {
            if cancelled { throw CancellationError() }
            if fetching[index] == nil {
                if let failure { throw failure }
                // Fetched ahead and dropped again before its turn.
                fetch(index)
            }
            lock.wait()
        }
        return blocks[index]!
    }

    private func bytes(_ range: Range<Int>) throws -> Data {
        if let local { return local[range] }
        var out = Data(capacity: range.count)
        var at = range.lowerBound
        while at < range.upperBound {
            let index = at / Self.blockSize, start = index * Self.blockSize
            let data = try block(index)
            let end = min(range.upperBound, start + data.count)
            guard end > at else { throw URLError(.cannotDecodeRawData) }
            out += data[data.startIndex + (at - start)..<data.startIndex + (end - start)]
            at = end
        }
        return out
    }

    // MARK: Reading

    private func openReader(at seconds: Double, format: AVAudioFormat) throws -> Double {
        if let reader { ExtAudioFileDispose(reader) }
        if let file { AudioFileClose(file) }
        reader = nil
        file = nil
        lock.withLock { failure = nil }
        self.format = format

        if isMP3, map == nil {
            // The tag holds a big cover picture: the sound starts after it.
            let tag = MP3Map.tagLength(try bytes(0..<min(size, 10)))
            guard tag < size else { throw URLError(.cannotDecodeRawData) }
            if let there = MP3Map(head: try bytes(tag..<min(size, tag + (64 << 10)))) {
                map = there.moved(by: tag)
            }
        }
        base = 0
        var start = 0.0, seek = seconds
        if let map {
            base = map.audioStart
            if seconds > 5, let from = map.offset(of: seconds), from < size - 4096,
               let frame = map.frameStart(in: try bytes(from..<min(size, from + 8192))),
               let time = map.seconds(at: from + frame) {
                base = from + frame
                start = time
                seek = 0
            }
        }

        opening = true
        defer { opening = false }
        let me = Unmanaged.passUnretained(self).toOpaque()
        var id: AudioFileID?
        try check(AudioFileOpenWithCallbacks(me, { me, position, count, buffer, got in
            Unmanaged<ClioEpisodeAudio>.fromOpaque(me).takeUnretainedValue().copy(position, count, buffer, got)
        }, nil, { me in
            let me = Unmanaged<ClioEpisodeAudio>.fromOpaque(me).takeUnretainedValue()
            return Int64(me.size - me.base)
        }, nil, isMP3 ? kAudioFileMP3Type : 0, &id))
        file = id
        var ext: ExtAudioFileRef?
        try check(ExtAudioFileWrapAudioFileID(id!, false, &ext))
        reader = ext
        var native = AudioStreamBasicDescription()
        var length = UInt32(MemoryLayout.size(ofValue: native))
        try check(ExtAudioFileGetProperty(ext!, kExtAudioFileProperty_FileDataFormat, &length, &native))
        var client = format.streamDescription.pointee
        try check(ExtAudioFileSetProperty(ext!, kExtAudioFileProperty_ClientDataFormat,
                                          UInt32(MemoryLayout.size(ofValue: client)), &client))
        if seek > 0 {
            try check(ExtAudioFileSeek(ext!, Int64(seek * native.mSampleRate)))
            start = seek
        }
        return start
    }

    private func readBuffer(seconds: Double) throws -> AVAudioPCMBuffer? {
        guard let reader, let format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(seconds * format.sampleRate)) else { return nil }
        var frames = buffer.frameCapacity
        buffer.frameLength = frames
        try check(ExtAudioFileRead(reader, &frames, buffer.mutableAudioBufferList))
        guard frames > 0 else { return nil }
        buffer.frameLength = frames
        return buffer
    }

    private func copy(_ position: Int64, _ count: UInt32, _ buffer: UnsafeMutableRawPointer, _ got: UnsafeMutablePointer<UInt32>) -> OSStatus {
        got.pointee = 0
        let from = base + Int(position), to = min(size, from + Int(count))
        guard from >= 0, to > from else { return noErr }
        if opening, isMP3, from > size - 8192, base < size - 16384 {
            // A look for an old-style tag at the very end: not worth a trip.
            memset(buffer, 0, to - from)
            got.pointee = UInt32(to - from)
            return noErr
        }
        do {
            let data = try bytes(from..<to)
            data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: data.count)
            got.pointee = UInt32(data.count)
            return noErr
        } catch {
            return kAudioFileUnspecifiedError
        }
    }

    private func check(_ status: OSStatus) throws {
        guard status != noErr else { return }
        let network = lock.withLock { cancelled ? CancellationError() : failure }
        throw network ?? NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
}
