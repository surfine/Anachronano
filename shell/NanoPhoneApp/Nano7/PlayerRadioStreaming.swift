import Foundation
import NanoOnWatchCore
import os

// Live Pause on internet radio (docs/NANO7-PHONE-SKIN.md「日用 3：廣播」): the
// recorder reads the station's MP3/AAC stream once, cuts it into HLS packed-audio
// segments (Core `TimeshiftBuffer`, last 15 minutes) and a loopback-only HTTP server
// hands them to AVPlayer as a live playlist. AVPlayer can then pause, skip back and
// drag inside what is recorded, exactly like the nano's FM Live Pause.

/// Reads one station's stream into the ring buffer. Callbacks arrive on its own queue.
nonisolated final class RadioRecorder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    struct Snapshot: Sendable {
        var recorded: TimeInterval
        /// Seconds ever recorded since the start (does not drop with the window).
        var total: TimeInterval
        var segments: Int
    }

    private let lock = NSLock()
    private var buffer: TimeshiftBuffer
    private var splitter = AudioFrameSplitter()
    private var demux = IcyDemuxer(metaInterval: 0)
    private var total: TimeInterval = 0
    private var lastData = Date()
    private var session: URLSession?
    private var stopped = false
    /// ICY text with the recording time it arrived at (seconds since the start).
    private var metadata: [(at: TimeInterval, text: String)] = []

    let onFailure: @Sendable (RadioStreamFailover.Reason) -> Void

    init(window: TimeInterval, onFailure: @escaping @Sendable (RadioStreamFailover.Reason) -> Void) {
        buffer = TimeshiftBuffer(window: window, targetDuration: 1)
        self.onFailure = onFailure
    }

    func start(_ url: URL) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = RadioStreamFailover.startTimeout
        config.timeoutIntervalForResource = 24 * 3600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let s = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        var r = URLRequest(url: url)
        r.setValue(RadioBrowser.userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        lock.withLock { session = s; lastData = Date() }
        s.dataTask(with: r).resume()
    }

    func stop() {
        let s: URLSession? = lock.withLock {
            stopped = true
            defer { session = nil }
            return session
        }
        s?.invalidateAndCancel()
    }

    var snapshot: Snapshot {
        lock.withLock { Snapshot(recorded: buffer.duration, total: total, segments: buffer.segments.count) }
    }

    var secondsSinceData: TimeInterval { lock.withLock { Date().timeIntervalSince(lastData) } }

    /// The stream's title at `position` (seconds since the recording started).
    func metadata(at position: TimeInterval) -> String? {
        lock.withLock { metadata.last { $0.at <= position + 0.5 }?.text }
    }

    func playlist() -> String { lock.withLock { buffer.playlist() } }

    func segment(_ name: String) -> (data: [UInt8], mime: String)? {
        lock.withLock {
            let parts = name.split(separator: ".")
            guard parts.count == 2, let seq = Int(parts[0]), String(parts[1]) == buffer.fileExtension,
                  let seg = buffer.segment(seq) else { return nil }
            return (seg.data, buffer.mimeType)
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else { completionHandler(.allow); return }
        guard http.statusCode == 200 else {
            completionHandler(.cancel)
            onFailure(.httpError(http.statusCode))
            return
        }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        // Playlists, Ogg, FLAC: not something the recorder can cut; AVPlayer gets it directly.
        if type.contains("ogg") || type.contains("flac") || type.contains("mpegurl") || type.contains("x-scpls")
            || type.contains("text/html") {
            completionHandler(.cancel)
            onFailure(.notAudio)
            return
        }
        let metaint = Int(http.value(forHTTPHeaderField: "icy-metaint") ?? "") ?? 0
        lock.withLock { demux = IcyDemuxer(metaInterval: metaint) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var fail = false
        lock.withLock {
            guard !stopped else { return }
            lastData = Date()
            let (audio, texts) = demux.feed(data)
            let frames = splitter.append(audio)
            let before = total
            for f in frames { total += f.header.duration }
            buffer.append(frames)
            for t in texts { metadata.append((at: before, text: t)) }
            if metadata.count > 200 { metadata.removeFirst(metadata.count - 200) }
            // 256 KB without a single frame: this is not MP3 or ADTS audio.
            if splitter.kind == nil, splitter.skippedBytes > 256 * 1024 { fail = true; stopped = true }
        }
        if fail {
            session.invalidateAndCancel()
            onFailure(.notAudio)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let wasStopped = lock.withLock { stopped }
        guard !wasStopped else { return }
        if let e = error as? URLError, e.code == .timedOut { onFailure(.timeout) } else { onFailure(.ended) }
    }
}

/// HTTP/1.1 GET on 127.0.0.1 only, for AVPlayer. Answers `/<session>/live.m3u8` and
/// `/<session>/<n>.mp3|.aac` from the current recorder; anything else is 404.
/// Plain BSD sockets: in the iOS Simulator an `NWListener` reports ready but never hands
/// over a connection (`SO_NECP_LISTENUUID failed`), so curl and AVPlayer got a reset.
nonisolated final class RadioLoopbackServer: @unchecked Sendable {
    static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "radio")
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var _port: UInt16 = 0
    private var routes: [String: RadioRecorder] = [:]

    var port: UInt16 { lock.withLock { _port } }

    func start() {
        guard lock.withLock({ fd }) < 0 else { return }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(s, 16) == 0 else {
            Self.log.error("loopback bind failed: \(errno)")
            close(s)
            return
        }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) }
        }
        lock.withLock {
            fd = s
            _port = UInt16(bigEndian: addr.sin_port)
        }
        let thread = Thread { [weak self] in
            while true {
                let c = accept(s, nil, nil)
                guard c >= 0 else {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    return
                }
                guard let self else { close(c); return }
                DispatchQueue.global(qos: .userInitiated).async { self.serve(c) }
            }
        }
        thread.name = "radio.loopback"
        thread.start()
    }

    func publish(_ recorder: RadioRecorder?, session: String) {
        lock.withLock {
            routes.removeAll()
            if let recorder { routes[session] = recorder }
        }
    }

    private func serve(_ c: Int32) {
        defer { close(c) }
        var yes: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var head = [UInt8]()
        var buf = [UInt8](repeating: 0, count: 4096)
        let end: [UInt8] = [13, 10, 13, 10]
        while head.count < 64 * 1024 {
            let n = read(c, &buf, buf.count)
            guard n > 0 else { return }
            head += buf[0..<n]
            if head.count >= 4, (0...(head.count - 4)).contains(where: { Array(head[$0..<$0 + 4]) == end }) { break }
        }
        let line = String(decoding: head, as: UTF8.self).split(separator: "\r\n").first ?? ""
        let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let parts = path.split(separator: "/").map(String.init)
        var status = "404 Not Found"
        var type = "text/plain"
        var body: [UInt8] = []
        if parts.count == 2, let rec = lock.withLock({ routes[parts[0]] }) {
            if parts[1] == "live.m3u8" {
                status = "200 OK"
                type = "application/vnd.apple.mpegurl"
                body = Array(rec.playlist().utf8)
            } else if let seg = rec.segment(parts[1]) {
                status = "200 OK"
                type = seg.mime
                body = seg.data
            }
        }
        let reply = Array("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n".utf8)
            + (line.hasPrefix("HEAD ") ? [] : body)
        var sent = 0
        while sent < reply.count {
            let n = reply[sent...].withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
            guard n > 0 else { return }
            sent += n
        }
        shutdown(c, SHUT_WR)
    }
}
