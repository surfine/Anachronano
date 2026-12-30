// SPDX-License-Identifier: MIT
import AppKit
import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

// MARK: - Model Definition

enum NanoModel: String {
    case nano6
    case nano7

    var displayName: String {
        switch self {
        case .nano6: return "iPod nano 6G"
        case .nano7: return "iPod nano 7G"
        }
    }

    var lcdWidth: Int { 240 }
    var lcdHeight: Int { self == .nano6 ? 240 : 432 }
    var supportsMultiTouch: Bool { self == .nano6 }
}

// MARK: - QMP Client (UNIX domain socket, line-oriented JSON)

final class QMPClient {
    enum QMPError: Error {
        case socketFailed(Int32)
        case connectFailed(Int32)
        case disconnected
        case protocolError(String)
    }

    private var fd: Int32 = -1
    private var readBuf = Data()
    private(set) var isConnected = false
    let lcdWidth: Int
    let lcdHeight: Int

    init(socketPath: String, lcdWidth: Int, lcdHeight: Int, timeoutSeconds: Double = 10.0) throws {
        self.lcdWidth = lcdWidth
        self.lcdHeight = lcdHeight
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastErr: Int32 = ENOENT
        while Date() < deadline {
            let s = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            if s < 0 {
                throw QMPError.socketFailed(errno)
            }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketPath.utf8)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            if pathBytes.count >= maxLen {
                Darwin.close(s)
                throw QMPError.protocolError("Socket path too long")
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dst in
                    for i in 0..<pathBytes.count {
                        dst[i] = pathBytes[i]
                    }
                    dst[pathBytes.count] = 0
                }
            }
            let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let res = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(s, $0, addrLen)
                }
            }
            if res == 0 {
                var tv = timeval(tv_sec: 10, tv_usec: 0)
                setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                var noSigPipe: Int32 = 1
                setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                self.fd = s
                self.isConnected = true
                let greeting = try readLineJSON()
                guard greeting["QMP"] != nil else {
                    close()
                    throw QMPError.protocolError("Missing QMP greeting")
                }
                _ = try command("qmp_capabilities")
                return
            }
            lastErr = errno
            Darwin.close(s)
            Thread.sleep(forTimeInterval: 0.03)
        }
        throw QMPError.connectFailed(lastErr)
    }

    deinit {
        close()
    }

    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        isConnected = false
    }

    private func writeAll(_ data: Data) throws {
        guard fd >= 0 else { throw QMPError.disconnected }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    close()
                    throw QMPError.disconnected
                }
                sent += n
            }
        }
    }

    private func readLineJSON() throws -> [String: Any] {
        guard fd >= 0 else { throw QMPError.disconnected }
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let nl = readBuf.firstIndex(of: 0x0a) {
                let lineData = readBuf.subdata(in: 0..<nl)
                readBuf.removeSubrange(0...nl)
                if let obj = try JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    return obj
                }
                throw QMPError.protocolError("Non-object JSON from QMP")
            }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                close()
                throw QMPError.disconnected
            }
            readBuf.append(chunk, count: n)
        }
    }

    @discardableResult
    func command(_ name: String, arguments: [String: Any] = [:]) throws -> Any {
        var payload: [String: Any] = ["execute": name]
        if !arguments.isEmpty {
            payload["arguments"] = arguments
        }
        var data = try JSONSerialization.data(withJSONObject: payload)
        data.append(0x0a)
        try writeAll(data)
        while true {
            let msg = try readLineJSON()
            if let err = msg["error"] {
                throw QMPError.protocolError("\(err)")
            }
            if let ret = msg["return"] {
                return ret
            }
        }
    }

    func screendump(to path: String) throws {
        _ = try command("screendump", arguments: ["filename": path])
    }

    private func scaledX(_ v: Double) -> Int {
        let maxV = Double(lcdWidth - 1)
        let clamped = max(0.0, min(maxV, v))
        return Int((clamped * 32767.0 / maxV).rounded())
    }

    private func scaledY(_ v: Double) -> Int {
        let maxV = Double(lcdHeight - 1)
        let clamped = max(0.0, min(maxV, v))
        return Int((clamped * 32767.0 / maxV).rounded())
    }

    func sendSingleTouch(x: Double, y: Double, down: Bool?) throws {
        var events: [[String: Any]] = [
            ["type": "abs", "data": ["axis": "x", "value": scaledX(x)]],
            ["type": "abs", "data": ["axis": "y", "value": scaledY(y)]],
        ]
        if let down {
            events.append(["type": "btn", "data": ["button": "left", "down": down]])
        }
        _ = try command("input-send-event", arguments: ["events": events])
    }

    func sendMultiTouch(points: [CGPoint], phase: String) throws {
        var events: [[String: Any]] = []
        events.reserveCapacity(points.count * 3)
        for (idx, pt) in points.prefix(2).enumerated() {
            events.append([
                "type": "mtt",
                "data": [
                    "type": phase,
                    "slot": idx,
                    "tracking-id": idx + 1,
                    "axis": "x",
                    "value": 0,
                ],
            ])
            if phase != "end" && phase != "cancel" {
                events.append([
                    "type": "mtt",
                    "data": [
                        "type": "data",
                        "slot": idx,
                        "tracking-id": idx + 1,
                        "axis": "x",
                        "value": scaledX(Double(pt.x)),
                    ],
                ])
                events.append([
                    "type": "mtt",
                    "data": [
                        "type": "data",
                        "slot": idx,
                        "tracking-id": idx + 1,
                        "axis": "y",
                        "value": scaledY(Double(pt.y)),
                    ],
                ])
            }
        }
        _ = try command("input-send-event", arguments: ["events": events])
    }

    func sendKey(qcode: String, down: Bool) throws {
        let events: [[String: Any]] = [[
            "type": "key",
            "data": [
                "down": down,
                "key": ["type": "qcode", "data": qcode],
            ],
        ]]
        _ = try command("input-send-event", arguments: ["events": events])
    }
}

// MARK: - Frame Decoding (Zero-Copy BGRA Shm + PPM Fallback)

struct FrameImage {
    let cgImage: CGImage
    let width: Int
    let height: Int
    let rawRGB: Data?

    static func fromBGRA(_ bgra: Data, width: Int, height: Int, computeRGB: Bool) -> FrameImage? {
        let expected = width * height * 4
        guard bgra.count == expected else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        guard let provider = CGDataProvider(data: bgra as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }
        var rgb: Data? = nil
        if computeRGB {
            let pxCount = width * height
            var out = Data(count: pxCount * 3)
            bgra.withUnsafeBytes { srcRaw in
                out.withUnsafeMutableBytes { dstRaw in
                    guard let s = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                          let d = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                    for i in 0..<pxCount {
                        d[i * 3 + 0] = s[i * 4 + 2]
                        d[i * 3 + 1] = s[i * 4 + 1]
                        d[i * 3 + 2] = s[i * 4 + 0]
                    }
                }
            }
            rgb = out
        }
        return FrameImage(cgImage: image, width: width, height: height, rawRGB: rgb)
    }

    static func loadPPM(at url: URL) -> FrameImage? {
        guard let data = try? Data(contentsOf: url), data.count > 16 else { return nil }
        // Parse P6\n<W> <H>\n255\n header.
        var headerEnd = 0
        var newlines = 0
        for i in 0..<min(data.count, 64) {
            if data[i] == 0x0a {
                newlines += 1
                if newlines == 3 {
                    headerEnd = i + 1
                    break
                }
            }
        }
        guard headerEnd > 0,
              let headerStr = String(data: data.prefix(headerEnd), encoding: .ascii) else {
            return nil
        }
        let lines = headerStr.split(separator: "\n")
        guard lines.count == 3, lines[0] == "P6", lines[2] == "255" else { return nil }
        let dims = lines[1].split(separator: " ")
        guard dims.count == 2, let w = Int(dims[0]), let h = Int(dims[1]), w > 0, h > 0 else {
            return nil
        }
        let pixelCount = w * h
        guard data.count == headerEnd + pixelCount * 3 else { return nil }
        let rgb = data.subdata(in: headerEnd..<data.count)
        var rgba = Data(count: pixelCount * 4)
        rgb.withUnsafeBytes { srcRaw in
            rgba.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                for i in 0..<pixelCount {
                    let s = i * 3
                    let d = i * 4
                    dst[d] = src[s]
                    dst[d + 1] = src[s + 1]
                    dst[d + 2] = src[s + 2]
                    dst[d + 3] = 255
                }
            }
        }
        guard let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(
                width: w,
                height: h,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }
        return FrameImage(cgImage: image, width: w, height: h, rawRGB: rgb)
    }

    var isInitialSetupScreen: Bool {
        guard width == 240, height == 240, let rawRGB else { return false }
        let digest = SHA256.hash(data: rawRGB)
        let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return hex == "6c0c88e13854" || hex == "fbf83ab1bf19"
    }
}

// MARK: - Telemetry Model & Usage HUD View

struct TelemetrySnapshot {
    var mapped: Bool = false
    var backlightOn: Bool = true
    var paused: Bool = false
    var muted: Bool = false
    var speed: Int = 1
    var profile: Int = -1
    var fps: Float = 0
    var cpuPct: Float = 0
    var gpuPct: Float = 0
    var cpuMHz: Float = 342
    var gpuMHz: Float = 133
    var tempC: Float = 24
    var stateSeq: UInt32 = 0

    var profileName: String {
        switch profile {
        case 0: return "STOCK"
        case 1: return "SAFE"
        case 2: return "MAX"
        default: return "GUEST"
        }
    }

    static func from(_ m: Nano6FbMeta) -> TelemetrySnapshot {
        TelemetrySnapshot(
            mapped: m.mapped,
            backlightOn: (m.flags & 1) != 0,
            paused: (m.flags & 2) != 0,
            muted: (m.flags & 4) != 0,
            speed: Int(m.speed),
            profile: Int(m.profile),
            fps: m.fps,
            cpuPct: m.cpu_pct,
            gpuPct: m.gpu_pct,
            cpuMHz: m.cpu_mhz,
            gpuMHz: m.gpu_mhz,
            tempC: m.temp_c,
            stateSeq: m.state_seq
        )
    }
}

@MainActor
final class NanoHudView: NSView {
    static let height: CGFloat = 58
    private var snapshot = TelemetrySnapshot()
    private var cpuHistory: [CGFloat] = []
    private var gpuHistory: [CGFloat] = []
    private let maxSamples = 96

    override var isFlipped: Bool { true }

    func update(_ snap: TelemetrySnapshot, appendHistory: Bool) {
        snapshot = snap
        if appendHistory {
            cpuHistory.append(CGFloat(max(0, min(100, snap.cpuPct))) / 100.0)
            gpuHistory.append(CGFloat(max(0, min(100, snap.gpuPct))) / 100.0)
            if cpuHistory.count > maxSamples { cpuHistory.removeFirst() }
            if gpuHistory.count > maxSamples { gpuHistory.removeFirst() }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor(red: 0.06, green: 0.075, blue: 0.10, alpha: 1.0).cgColor)
        ctx.fill(bounds)

        // Top separator
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.12).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: bounds.width, height: 1))

        let font = NSFont.monospacedSystemFont(ofSize: 10.0, weight: .medium)
        let speedStr = snapshot.paused ? "PAUSED" : "\(max(snapshot.speed, 1))x"
        let line1 = String(
            format: "CPU %3.0f%%  GPU %3.0f%%  %2.0f FPS  %@",
            snapshot.cpuPct, snapshot.gpuPct, snapshot.fps, speedStr
        )
        let line2 = String(
            format: "CLK %.0f/%.0f MHz  %@  %.1f°C%@",
            snapshot.cpuMHz, snapshot.gpuMHz, snapshot.profileName,
            snapshot.tempC, snapshot.backlightOn ? "" : "  SLEEP"
        )

        let attrs1: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(red: 0.86, green: 0.89, blue: 0.92, alpha: 1.0),
        ]
        let attrs2: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(red: 0.62, green: 0.67, blue: 0.74, alpha: 1.0),
        ]
        (line1 as NSString).draw(at: NSPoint(x: 8, y: 4), withAttributes: attrs1)
        (line2 as NSString).draw(at: NSPoint(x: 8, y: 17), withAttributes: attrs2)

        // Rolling sparkline graph area
        let gx: CGFloat = 8
        let gy: CGFloat = 33
        let gw: CGFloat = max(40, bounds.width - 16)
        let gh: CGFloat = 20

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.14).cgColor)
        ctx.setLineWidth(1)
        for frac in [0.0, 0.5, 1.0] as [CGFloat] {
            let y = gy + gh * frac
            ctx.move(to: CGPoint(x: gx, y: y))
            ctx.addLine(to: CGPoint(x: gx + gw, y: y))
        }
        ctx.strokePath()

        drawCurve(ctx: ctx, values: gpuHistory, color: NSColor(red: 1.0, green: 0.62, blue: 0.19, alpha: 0.95), x: gx, y: gy, w: gw, h: gh)
        drawCurve(ctx: ctx, values: cpuHistory, color: NSColor(red: 0.30, green: 0.85, blue: 0.39, alpha: 0.95), x: gx, y: gy, w: gw, h: gh)
    }

    private func drawCurve(ctx: CGContext, values: [CGFloat], color: NSColor, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) {
        guard values.count >= 2 else { return }
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.5)
        let step = w / CGFloat(maxSamples - 1)
        let startIdx = maxSamples - values.count
        for (i, v) in values.enumerated() {
            let px = x + CGFloat(startIdx + i) * step
            let py = y + h - v * h
            if i == 0 {
                ctx.move(to: CGPoint(x: px, y: py))
            } else {
                ctx.addLine(to: CGPoint(x: px, y: py))
            }
        }
        ctx.strokePath()
        ctx.restoreGState()
    }
}

// MARK: - Hardware Button Definition (Device Bezel)

struct BezelButton {
    let id: String
    let label: String
    let qcode: String
    let rect: CGRect
    let isRound: Bool
}

// MARK: - Active Gesture Mode

enum InteractionMode {
    case idle
    case singlePointer
    case mouseSymmetricTwoFinger(points: [CGPoint])
    case mouseParallelTwoFinger(points: [CGPoint])
    case trackpadRotate(angleDeg: Double, radius: Double, points: [CGPoint])
    case trackpadMagnify(angleDeg: Double, radius: Double, points: [CGPoint])
    case scripted
}

// MARK: - Screen View

@MainActor
final class NanoScreenView: NSView {
    private let qmp: QMPClient
    private let model: NanoModel
    private var currentFrame: FrameImage?
    private var mode: InteractionMode = .idle
    private var lastMotionSent: TimeInterval = 0
    private var activeOverlayPoints: [CGPoint] = []
    private var scriptTimer: Timer?
    private var scriptCleanup: (() -> Void)?
    private var heldKeyCodes: Set<String> = []

    var showTouchOverlay: Bool = true {
        didSet { needsDisplay = true }
    }
    var onUserInteraction: (() -> Void)?
    var onDisconnect: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(qmp: QMPClient, model: NanoModel) {
        self.qmp = qmp
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: model.lcdWidth * 2, height: model.lcdHeight * 2))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var latestImage: CGImage? {
        currentFrame?.cgImage
    }

    func updateFrame(_ frame: FrameImage) {
        currentFrame = frame
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(bounds)

        if let img = currentFrame?.cgImage {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
            ctx.interpolationQuality = .none
            ctx.draw(img, in: bounds)
            ctx.restoreGState()
        }

        if model.supportsMultiTouch && showTouchOverlay && activeOverlayPoints.count == 2 {
            drawTwoFingerOverlay(in: ctx, points: activeOverlayPoints)
        }
    }

    private func drawTwoFingerOverlay(in ctx: CGContext, points: [CGPoint]) {
        let sx = bounds.width / CGFloat(model.lcdWidth)
        let sy = bounds.height / CGFloat(model.lcdHeight)
        let p0 = CGPoint(x: points[0].x * sx, y: points[0].y * sy)
        let p1 = CGPoint(x: points[1].x * sx, y: points[1].y * sy)

        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(1.5)
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.move(to: p0)
        ctx.addLine(to: p1)
        ctx.strokePath()
        ctx.setLineDash(phase: 0, lengths: [])

        let radius: CGFloat = max(11.0, 9.0 * sx)
        for p in [p0, p1] {
            let rect = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2)
            ctx.setFillColor(NSColor.white.withAlphaComponent(0.24).cgColor)
            ctx.fillEllipse(in: rect)
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.88).cgColor)
            ctx.setLineWidth(2.0)
            ctx.strokeEllipse(in: rect)
        }
        ctx.restoreGState()
    }

    private func nanoPoint(from event: NSEvent) -> CGPoint {
        let loc = convert(event.locationInWindow, from: nil)
        let maxX = Double(model.lcdWidth - 1)
        let maxY = Double(model.lcdHeight - 1)
        let x = max(0.0, min(maxX, Double(loc.x / bounds.width) * Double(model.lcdWidth)))
        let y = max(0.0, min(maxY, Double(loc.y / bounds.height) * Double(model.lcdHeight)))
        return CGPoint(x: x, y: y)
    }

    private static func symmetricPair(for pt: CGPoint) -> [CGPoint] {
        let cx = 119.5
        let cy = 119.5
        var dx = Double(pt.x) - cx
        var dy = Double(pt.y) - cy
        let dist = hypot(dx, dy)
        if dist < 44.0 {
            if dist < 1e-3 {
                dx = 62.0
                dy = -62.0
            } else {
                let k = 44.0 / dist
                dx *= k
                dy *= k
            }
        }
        let maxR = 108.0
        let clampedDist = hypot(dx, dy)
        if clampedDist > maxR {
            let k = maxR / clampedDist
            dx *= k
            dy *= k
        }
        let p0 = CGPoint(x: max(8.0, min(231.0, cx + dx)), y: max(8.0, min(231.0, cy + dy)))
        let p1 = CGPoint(x: max(8.0, min(231.0, cx - dx)), y: max(8.0, min(231.0, cy - dy)))
        return [p0, p1]
    }

    private static func parallelPair(for pt: CGPoint) -> [CGPoint] {
        let cx = max(54.0, min(185.0, Double(pt.x)))
        let cy = max(28.0, min(211.0, Double(pt.y)))
        return [CGPoint(x: cx - 42.0, y: cy - 16.0), CGPoint(x: cx + 42.0, y: cy + 16.0)]
    }

    private static func orbitPair(angleDeg: Double, radius: Double) -> [CGPoint] {
        let a = angleDeg * .pi / 180.0
        let dx = radius * cos(a)
        let dy = radius * sin(a)
        return [
            CGPoint(x: 119.5 + dx, y: 119.5 + dy),
            CGPoint(x: 119.5 - dx, y: 119.5 - dy),
        ]
    }

    private func sendSingle(x: Double, y: Double, down: Bool?) {
        do {
            try qmp.sendSingleTouch(x: x, y: y, down: down)
        } catch {
            onDisconnect?()
        }
    }

    private func sendMulti(points: [CGPoint], phase: String) {
        do {
            try qmp.sendMultiTouch(points: points, phase: phase)
        } catch {
            onDisconnect?()
        }
    }

    func sendKey(_ qcode: String, down: Bool) {
        do {
            try qmp.sendKey(qcode: qcode, down: down)
        } catch {
            onDisconnect?()
        }
    }

    func tapKey(_ qcode: String, hold: TimeInterval = 0.11) {
        sendKey(qcode, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) { [weak self] in
            self?.sendKey(qcode, down: false)
        }
    }

    func cancelActiveInteraction() {
        scriptTimer?.invalidate()
        scriptTimer = nil
        if let cleanup = scriptCleanup {
            scriptCleanup = nil
            cleanup()
        }
        for kc in heldKeyCodes {
            sendKey(kc, down: false)
        }
        heldKeyCodes.removeAll()
        switch mode {
        case .idle:
            break
        case .singlePointer:
            sendSingle(x: Double(model.lcdWidth) / 2.0, y: Double(model.lcdHeight) / 2.0, down: false)
        case .mouseSymmetricTwoFinger(let pts),
             .mouseParallelTwoFinger(let pts),
             .trackpadRotate(_, _, let pts),
             .trackpadMagnify(_, _, let pts):
            sendMulti(points: pts, phase: "end")
        case .scripted:
            break
        }
        mode = .idle
        activeOverlayPoints = []
        needsDisplay = true
    }

    // MARK: Mouse Events

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onUserInteraction?()
        cancelActiveInteraction()
        let pt = nanoPoint(from: event)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if model.supportsMultiTouch && flags.contains(.option) {
            if flags.contains(.shift) {
                let pair = Self.parallelPair(for: pt)
                mode = .mouseParallelTwoFinger(points: pair)
                activeOverlayPoints = pair
                sendMulti(points: pair, phase: "begin")
            } else {
                let pair = Self.symmetricPair(for: pt)
                mode = .mouseSymmetricTwoFinger(points: pair)
                activeOverlayPoints = pair
                sendMulti(points: pair, phase: "begin")
            }
            needsDisplay = true
            lastMotionSent = ProcessInfo.processInfo.systemUptime
            return
        }

        mode = .singlePointer
        activeOverlayPoints = []
        sendSingle(x: Double(pt.x), y: Double(pt.y), down: true)
        lastMotionSent = ProcessInfo.processInfo.systemUptime
    }

    override func mouseDragged(with event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastMotionSent < 0.012 {
            return
        }
        lastMotionSent = now
        let pt = nanoPoint(from: event)

        switch mode {
        case .singlePointer:
            sendSingle(x: Double(pt.x), y: Double(pt.y), down: nil)
        case .mouseSymmetricTwoFinger:
            let pair = Self.symmetricPair(for: pt)
            mode = .mouseSymmetricTwoFinger(points: pair)
            activeOverlayPoints = pair
            sendMulti(points: pair, phase: "update")
            needsDisplay = true
        case .mouseParallelTwoFinger:
            let pair = Self.parallelPair(for: pt)
            mode = .mouseParallelTwoFinger(points: pair)
            activeOverlayPoints = pair
            sendMulti(points: pair, phase: "update")
            needsDisplay = true
        default:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = nanoPoint(from: event)
        switch mode {
        case .singlePointer:
            sendSingle(x: Double(pt.x), y: Double(pt.y), down: false)
        case .mouseSymmetricTwoFinger:
            let pair = Self.symmetricPair(for: pt)
            sendMulti(points: pair, phase: "end")
        case .mouseParallelTwoFinger:
            let pair = Self.parallelPair(for: pt)
            sendMulti(points: pair, phase: "end")
        default:
            break
        }
        mode = .idle
        activeOverlayPoints = []
        needsDisplay = true
    }

    override func rightMouseDown(with event: NSEvent) {
        guard model.supportsMultiTouch else {
            super.rightMouseDown(with: event)
            return
        }
        window?.makeFirstResponder(self)
        onUserInteraction?()
        cancelActiveInteraction()
        let pt = nanoPoint(from: event)
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.shift) {
            let pair = Self.parallelPair(for: pt)
            mode = .mouseParallelTwoFinger(points: pair)
            activeOverlayPoints = pair
            sendMulti(points: pair, phase: "begin")
        } else {
            let pair = Self.symmetricPair(for: pt)
            mode = .mouseSymmetricTwoFinger(points: pair)
            activeOverlayPoints = pair
            sendMulti(points: pair, phase: "begin")
        }
        needsDisplay = true
        lastMotionSent = ProcessInfo.processInfo.systemUptime
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard model.supportsMultiTouch else { return }
        mouseDragged(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        guard model.supportsMultiTouch else { return }
        mouseUp(with: event)
    }

    // MARK: Native MacBook Trackpad Multi-Touch Gestures

    override func rotate(with event: NSEvent) {
        guard model.supportsMultiTouch else { return }
        onUserInteraction?()
        let phase = event.phase
        if phase == .mayBegin { return }

        if phase == .began || (phase == .changed && {
            if case .trackpadRotate = mode { return false }
            return true
        }()) {
            cancelActiveInteraction()
            let angle = -45.0 - Double(event.rotation) * 1.35
            let radius = 88.0
            let pair = Self.orbitPair(angleDeg: angle, radius: radius)
            mode = .trackpadRotate(angleDeg: angle, radius: radius, points: pair)
            activeOverlayPoints = pair
            sendMulti(points: pair, phase: "begin")
            needsDisplay = true
            lastMotionSent = ProcessInfo.processInfo.systemUptime
            return
        }

        guard case .trackpadRotate(let curAngle, let radius, let curPoints) = mode else { return }

        if phase == .ended || phase == .cancelled {
            sendMulti(points: curPoints, phase: "end")
            mode = .idle
            activeOverlayPoints = []
            needsDisplay = true
            return
        }

        let nextAngle = curAngle - Double(event.rotation) * 1.35
        let pair = Self.orbitPair(angleDeg: nextAngle, radius: radius)
        mode = .trackpadRotate(angleDeg: nextAngle, radius: radius, points: pair)
        activeOverlayPoints = pair

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastMotionSent >= 0.012 {
            lastMotionSent = now
            sendMulti(points: pair, phase: "update")
        }
        needsDisplay = true
    }

    override func magnify(with event: NSEvent) {
        guard model.supportsMultiTouch else { return }
        onUserInteraction?()
        let phase = event.phase
        if phase == .mayBegin { return }

        if phase == .began || (phase == .changed && {
            if case .trackpadMagnify = mode { return false }
            return true
        }()) {
            cancelActiveInteraction()
            let radius = max(36.0, min(108.0, 74.0 * (1.0 + Double(event.magnification))))
            let angle = -45.0
            let pair = Self.orbitPair(angleDeg: angle, radius: radius)
            mode = .trackpadMagnify(angleDeg: angle, radius: radius, points: pair)
            activeOverlayPoints = pair
            sendMulti(points: pair, phase: "begin")
            needsDisplay = true
            lastMotionSent = ProcessInfo.processInfo.systemUptime
            return
        }

        guard case .trackpadMagnify(let angle, let curRadius, let curPoints) = mode else { return }

        if phase == .ended || phase == .cancelled {
            sendMulti(points: curPoints, phase: "end")
            mode = .idle
            activeOverlayPoints = []
            needsDisplay = true
            return
        }

        let nextRadius = max(36.0, min(108.0, curRadius * (1.0 + Double(event.magnification))))
        let pair = Self.orbitPair(angleDeg: angle, radius: nextRadius)
        mode = .trackpadMagnify(angleDeg: angle, radius: nextRadius, points: pair)
        activeOverlayPoints = pair

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastMotionSent >= 0.012 {
            lastMotionSent = now
            sendMulti(points: pair, phase: "update")
        }
        needsDisplay = true
    }

    // MARK: Keyboard (Hardware Buttons + Navigation + Fast-Forward Tab)

    private func defaultQCode(for event: NSEvent) -> String? {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods.contains(.command) || mods.contains(.control) {
            return nil
        }
        if event.keyCode == 48 { return "tab" }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "p": return "p"
        case "=", "+": return "equal"
        case "-", "_": return "minus"
        case "h" where model == .nano7: return "h"
        case " " where model == .nano7: return "spc"
        default: return nil
        }
    }

    private func hardwareQCode(for event: NSEvent) -> String? {
        guard let key = defaultQCode(for: event) else { return nil }
        return UserDefaults.standard.string(forKey: "\(model.rawValue).key.\(key)") ?? key
    }

    override func keyDown(with event: NSEvent) {
        if let qcode = hardwareQCode(for: event) {
            if !event.isARepeat && !heldKeyCodes.contains(qcode) {
                heldKeyCodes.insert(qcode)
                sendKey(qcode, down: true)
            }
            return
        }
        if model == .nano6 {
            switch event.keyCode {
            case 123:
                performSwipe(from: CGPoint(x: 194, y: 120), to: CGPoint(x: 56, y: 120))
                return
            case 124:
                performSwipe(from: CGPoint(x: 45, y: 120), to: CGPoint(x: 194, y: 120))
                return
            case 126:
                performSwipe(from: CGPoint(x: 120, y: 194), to: CGPoint(x: 120, y: 56))
                return
            case 125:
                performSwipe(from: CGPoint(x: 120, y: 56), to: CGPoint(x: 120, y: 194))
                return
            case 53:
                cancelActiveInteraction()
                return
            default:
                break
            }
        }
        super.keyDown(with: event)
    }

    override func keyUp(with event: NSEvent) {
        if let qcode = hardwareQCode(for: event), heldKeyCodes.remove(qcode) != nil {
            sendKey(qcode, down: false)
            return
        }
        super.keyUp(with: event)
    }

    // MARK: Scripted Original Gestures

    func performTwoFingerRotate(clockwise: Bool) {
        guard model.supportsMultiTouch else { return }
        onUserInteraction?()
        cancelActiveInteraction()
        mode = .scripted
        let startDeg = clockwise ? -45.0 : 45.0
        let deltaDeg = clockwise ? 90.0 : -90.0
        let radius = 88.0
        let totalSteps = 30
        var step = 0
        var lastPair = Self.orbitPair(angleDeg: startDeg, radius: radius)

        scriptCleanup = { [weak self] in
            self?.sendMulti(points: lastPair, phase: "end")
        }

        let timer = Timer(timeInterval: 0.019, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if step < totalSteps {
                    let progress = min(1.0, max(0.0, Double(step - 4) / 21.0))
                    let angle = startDeg + progress * deltaDeg
                    let pair = Self.orbitPair(angleDeg: angle, radius: radius)
                    lastPair = pair
                    self.activeOverlayPoints = pair
                    self.sendMulti(points: pair, phase: step == 0 ? "begin" : "update")
                    self.needsDisplay = true
                    step += 1
                } else {
                    self.scriptTimer?.invalidate()
                    self.scriptTimer = nil
                    self.scriptCleanup = nil
                    self.sendMulti(points: lastPair, phase: "end")
                    self.mode = .idle
                    self.activeOverlayPoints = []
                    self.needsDisplay = true
                }
            }
        }
        scriptTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func performTouchAndHoldHome() {
        onUserInteraction?()
        cancelActiveInteraction()
        if model == .nano7 {
            tapKey("h", hold: 0.11)
            return
        }
        mode = .scripted
        let pt = CGPoint(x: 20, y: 20)
        sendSingle(x: Double(pt.x), y: Double(pt.y), down: true)
        scriptCleanup = { [weak self] in
            self?.sendSingle(x: Double(pt.x), y: Double(pt.y), down: false)
        }
        let timer = Timer(timeInterval: 1.35, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scriptTimer = nil
                self.scriptCleanup = nil
                self.sendSingle(x: Double(pt.x), y: Double(pt.y), down: false)
                self.mode = .idle
            }
        }
        scriptTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func performTwoFingerHold() {
        guard model.supportsMultiTouch else { return }
        onUserInteraction?()
        cancelActiveInteraction()
        mode = .scripted
        let pair = Self.parallelPair(for: CGPoint(x: 120, y: 120))
        activeOverlayPoints = pair
        sendMulti(points: pair, phase: "begin")
        needsDisplay = true
        scriptCleanup = { [weak self] in
            self?.sendMulti(points: pair, phase: "end")
        }
        let timer = Timer(timeInterval: 1.4, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scriptTimer?.invalidate()
                self.scriptTimer = nil
                self.scriptCleanup = nil
                self.sendMulti(points: pair, phase: "end")
                self.mode = .idle
                self.activeOverlayPoints = []
                self.needsDisplay = true
            }
        }
        scriptTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func performSwipe(from start: CGPoint, to end: CGPoint, duration: Double = 0.32) {
        onUserInteraction?()
        cancelActiveInteraction()
        mode = .scripted
        let steps = max(6, Int((duration / 0.018).rounded()))
        var idx = 0
        sendSingle(x: Double(start.x), y: Double(start.y), down: true)
        scriptCleanup = { [weak self] in
            self?.sendSingle(x: Double(end.x), y: Double(end.y), down: false)
        }

        let timer = Timer(timeInterval: duration / Double(steps), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                idx += 1
                if idx <= steps {
                    let frac = Double(idx) / Double(steps)
                    let x = Double(start.x) + (Double(end.x) - Double(start.x)) * frac
                    let y = Double(start.y) + (Double(end.y) - Double(start.y)) * frac
                    self.sendSingle(x: x, y: y, down: nil)
                } else {
                    self.scriptTimer?.invalidate()
                    self.scriptTimer = nil
                    self.scriptCleanup = nil
                    self.sendSingle(x: Double(end.x), y: Double(end.y), down: false)
                    self.mode = .idle
                }
            }
        }
        scriptTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func performTap(at pt: CGPoint) {
        sendSingle(x: Double(pt.x), y: Double(pt.y), down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.112) { [weak self] in
            self?.sendSingle(x: Double(pt.x), y: Double(pt.y), down: false)
        }
    }
}

// MARK: - Device Bezel & Container View (Aluminum Frame + Clickable Hardware Buttons + HUD)

@MainActor
final class NanoContainerView: NSView {
    let model: NanoModel
    let screenView: NanoScreenView
    let hudView: NanoHudView

    var showFrame: Bool = true
    var showHud: Bool = false
    var scalePercent: Int = 200
    var onButtonEvent: ((String, Bool) -> Void)?

    private var buttons: [BezelButton] = []
    private var pressedButtonId: String? = nil
    private var bodyRect: CGRect = .zero

    override var isFlipped: Bool { true }

    init(model: NanoModel, screenView: NanoScreenView) {
        self.model = model
        self.screenView = screenView
        self.hudView = NanoHudView()
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(screenView)
        addSubview(hudView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func computeContentSize() -> NSSize {
        let sw = CGFloat(model.lcdWidth * scalePercent) / 100.0
        let sh = CGFloat(model.lcdHeight * scalePercent) / 100.0
        let hudH: CGFloat = showHud ? NanoHudView.height : 0
        if !showFrame {
            return NSSize(width: sw, height: sh + hudH)
        }
        let scale = CGFloat(scalePercent) / 100.0
        switch model {
        case .nano6:
            // Anodized square aluminum clip body with subtle top-edge hardware buttons
            let padX = round(26.0 * scale)
            let padTop = round(36.0 * scale)
            let padBot = round(26.0 * scale)
            return NSSize(width: sw + padX * 2, height: sh + padTop + padBot + hudH)
        case .nano7:
            let padX = round(30.0 * scale)
            let padTop = round(42.0 * scale)
            let padBot = round(68.0 * scale)
            return NSSize(width: sw + padX * 2, height: sh + padTop + padBot + hudH)
        }
    }

    func relayout() {
        let sz = computeContentSize()
        frame = NSRect(origin: .zero, size: sz)
        let sw = CGFloat(model.lcdWidth * scalePercent) / 100.0
        let sh = CGFloat(model.lcdHeight * scalePercent) / 100.0
        let scale = CGFloat(scalePercent) / 100.0
        let hudH: CGFloat = showHud ? NanoHudView.height : 0
        let devH = sz.height - hudH

        buttons = []
        if !showFrame {
            bodyRect = .zero
            screenView.frame = CGRect(x: 0, y: 0, width: sw, height: sh)
        } else {
            let sx = floor((sz.width - sw) / 2.0)
            let sy: CGFloat = model == .nano6 ? round(36.0 * scale) : round(42.0 * scale)
            screenView.frame = CGRect(x: sx, y: sy, width: sw, height: sh)
            let insetX: CGFloat = round(10.0 * scale)
            let topGap: CGFloat = round(14.0 * scale)
            let botGap: CGFloat = round(8.0 * scale)
            bodyRect = CGRect(x: insetX, y: topGap, width: sz.width - insetX * 2, height: devH - topGap - botGap)

            let btnH = max(14.0, round(13.0 * scale))
            let btnY = bodyRect.minY - btnH + 2.0
            if model == .nano6 {
                // Real iPod nano 6G top-edge layout: Vol-, Vol+ on left; Sleep/Wake on right
                let bw = max(32.0, round(36.0 * scale))
                let gap = max(6.0, round(7.0 * scale))
                let leftX = bodyRect.minX + round(22.0 * scale)
                let pwrW = max(38.0, round(44.0 * scale))
                let rightX = bodyRect.maxX - round(22.0 * scale) - pwrW
                buttons = [
                    BezelButton(id: "voldown", label: "−", qcode: "minus", rect: CGRect(x: leftX, y: btnY, width: bw, height: btnH), isRound: false),
                    BezelButton(id: "volup", label: "+", qcode: "equal", rect: CGRect(x: leftX + bw + gap, y: btnY, width: bw, height: btnH), isRound: false),
                    BezelButton(id: "power", label: "⏻", qcode: "p", rect: CGRect(x: rightX, y: btnY, width: pwrW, height: btnH), isRound: false),
                ]
            } else {
                // iPod nano 7G: top-right Sleep/Wake, left-edge Vol+/Play/Vol-, bottom Home
                let pwrW = max(38.0, round(42.0 * scale))
                let rightX = bodyRect.maxX - round(24.0 * scale) - pwrW
                let sideW = max(12.0, round(10.0 * scale))
                let sideX = bodyRect.minX - sideW + 2.0
                let homeD = max(32.0, round(38.0 * scale))
                let homeX = bodyRect.midX - homeD / 2.0
                let homeY = screenView.frame.maxY + floor((bodyRect.maxY - screenView.frame.maxY - homeD) / 2.0)
                buttons = [
                    BezelButton(id: "power", label: "⏻", qcode: "p", rect: CGRect(x: rightX, y: btnY, width: pwrW, height: btnH), isRound: false),
                    BezelButton(id: "volup", label: "+", qcode: "equal", rect: CGRect(x: sideX, y: sy + round(70 * scale), width: sideW, height: round(32 * scale)), isRound: false),
                    BezelButton(id: "play", label: "⏯", qcode: "spc", rect: CGRect(x: sideX, y: sy + round(106 * scale), width: sideW, height: round(28 * scale)), isRound: false),
                    BezelButton(id: "voldown", label: "−", qcode: "minus", rect: CGRect(x: sideX, y: sy + round(138 * scale), width: sideW, height: round(32 * scale)), isRound: false),
                    BezelButton(id: "home", label: "□", qcode: "h", rect: CGRect(x: homeX, y: homeY, width: homeD, height: homeD), isRound: true),
                ]
            }
        }

        hudView.isHidden = !showHud
        hudView.frame = CGRect(x: 0, y: devH, width: sz.width, height: hudH)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // Backdrop
        ctx.setFillColor(NSColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1.0).cgColor)
        ctx.fill(bounds)

        guard showFrame && !bodyRect.isEmpty else { return }

        // Draw top/side hardware buttons first (recessed slightly behind body rim)
        for btn in buttons where !btn.isRound {
            let pressed = btn.id == pressedButtonId
            let r = pressed ? btn.rect.offsetBy(dx: 0, dy: 2.0) : btn.rect
            let path = NSBezierPath(roundedRect: r, xRadius: 4, yRadius: 4)
            (pressed ? NSColor(white: 0.45, alpha: 1.0) : NSColor(white: 0.68, alpha: 1.0)).setFill()
            path.fill()
            NSColor.white.withAlphaComponent(0.35).setStroke()
            path.lineWidth = 1.0
            path.stroke()

            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                .foregroundColor: NSColor(white: 0.15, alpha: 0.9),
            ]
            let s = btn.label as NSString
            let ts = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: r.midX - ts.width / 2, y: r.midY - ts.height / 2 - 0.5), withAttributes: attrs)
        }

        // Anodized silver aluminum body
        let radius: CGFloat = model == .nano6 ? 18 : 22
        let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: radius, yRadius: radius)
        let grad = NSGradient(colors: [
            NSColor(red: 0.84, green: 0.86, blue: 0.88, alpha: 1.0),
            NSColor(red: 0.74, green: 0.76, blue: 0.79, alpha: 1.0),
            NSColor(red: 0.67, green: 0.69, blue: 0.72, alpha: 1.0),
        ])
        grad?.draw(in: bodyPath, angle: 90)
        NSColor.white.withAlphaComponent(0.55).setStroke()
        bodyPath.lineWidth = 1.2
        bodyPath.stroke()

        // Black glass bezel around LCD
        let glassPad: CGFloat = 5
        let glassRect = screenView.frame.insetBy(dx: -glassPad, dy: -glassPad)
        let glassPath = NSBezierPath(roundedRect: glassRect, xRadius: 6, yRadius: 6)
        NSColor(white: 0.06, alpha: 1.0).setFill()
        glassPath.fill()
        NSColor.white.withAlphaComponent(0.18).setStroke()
        glassPath.lineWidth = 1.0
        glassPath.stroke()

        // Round Home button on nano 7
        for btn in buttons where btn.isRound {
            let pressed = btn.id == pressedButtonId
            let path = NSBezierPath(ovalIn: btn.rect)
            (pressed ? NSColor(white: 0.62, alpha: 1.0) : NSColor(white: 0.82, alpha: 1.0)).setFill()
            path.fill()
            NSColor(white: 0.48, alpha: 1.0).setStroke()
            path.lineWidth = 1.2
            path.stroke()

            let sq = btn.rect.insetBy(dx: btn.rect.width * 0.32, dy: btn.rect.height * 0.32)
            let sqPath = NSBezierPath(roundedRect: sq, xRadius: 3, yRadius: 3)
            NSColor(white: 0.40, alpha: 0.85).setStroke()
            sqPath.lineWidth = 1.4
            sqPath.stroke()
        }
    }

    private func buttonAt(_ pt: CGPoint) -> BezelButton? {
        for btn in buttons {
            if btn.rect.insetBy(dx: -4, dy: -4).contains(pt) {
                return btn
            }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if let btn = buttonAt(loc) {
            pressedButtonId = btn.id
            needsDisplay = true
            onButtonEvent?(btn.qcode, true)
            return
        }
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if let pid = pressedButtonId, let btn = buttons.first(where: { $0.id == pid }) {
            pressedButtonId = nil
            needsDisplay = true
            onButtonEvent?(btn.qcode, false)
            return
        }
        super.mouseUp(with: event)
    }
}

// MARK: - App Delegate & Window Controller

struct LaunchConfig {
    var model: NanoModel = .nano6
    var qmpPath: String = ""
    var fbShmPath: String = ""
    var logPath: String = ""
    var framePath: String = ""
    var ringPath: String = ""
    var switchOutPath: String = ""
    var volume = ""
    var stateDir = ""
    var canSwitchModel: Bool = false
    var manual: Bool = false
    var smokeTestSeconds: Double? = nil
    var verifyAudioRing: String? = nil
    var verifyAudioDuration: Double = 3.5
}

@MainActor
final class NanoAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    private let config: LaunchConfig
    private var qmp: QMPClient?
    private var audio: OpaquePointer?
    private var fbReader: OpaquePointer?
    private var fbBGRA = Data(count: 240 * 240 * 4)
    private var logFd: Int32 = -1
    private var logTail = Data()

    private var window: NSWindow?
    private var containerView: NanoContainerView?
    private var screenView: NanoScreenView?
    private var frameTimer: Timer?
    private var audioTimer: Timer?
    private var hudTimer: Timer?
    private var autoSetupTimer: Timer?

    private var hasRenderedFrame = false
    private var pendingAutoSetup = false
    private var autoSetupDeadline: TimeInterval = 0
    private var lastTitleState = ""
    private var telemetry = TelemetrySnapshot()

    private let scaleKey = "Nano6ScalePercent"
    private let muteKey = "Nano6AudioMuted"
    private let overlayKey = "Nano6TouchOverlay"
    private let frameKey = "Nano6ShowDeviceFrame"
    private let hudKey = "Nano6ShowUsageHud"

    private var scalePercent: Int = 200
    private var showFrame: Bool = true
    private var showHud: Bool = false

    init(config: LaunchConfig) {
        self.config = config
        self.pendingAutoSetup = !config.manual && config.model == .nano6
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let defaults = UserDefaults.standard
        let savedScale = defaults.integer(forKey: scaleKey)
        if [100, 150, 200, 300].contains(savedScale) {
            scalePercent = savedScale
        }
        let savedMuted = defaults.bool(forKey: muteKey)
        let savedOverlay = defaults.object(forKey: overlayKey) as? Bool ?? true
        showFrame = defaults.object(forKey: frameKey) as? Bool ?? true
        showHud = defaults.object(forKey: hudKey) as? Bool ?? false

        do {
            let client = try QMPClient(
                socketPath: config.qmpPath,
                lcdWidth: config.model.lcdWidth,
                lcdHeight: config.model.lcdHeight,
                timeoutSeconds: 12.0
            )
            self.qmp = client
        } catch {
            fputs("nano6-ui: failed to connect QMP at \(config.qmpPath): \(error)\n", stderr)
            NSApp.terminate(nil)
            return
        }

        if !config.fbShmPath.isEmpty {
            self.fbReader = config.fbShmPath.withCString { nano6_fb_create($0) }
        } else if !config.logPath.isEmpty {
            let fd = Darwin.open(config.logPath, O_RDONLY)
            if fd >= 0 { self.logFd = fd }
        }

        if !config.ringPath.isEmpty {
            let a = config.ringPath.withCString { nano6_audio_create($0) }
            self.audio = a
            if let a { nano6_audio_set_muted(a, savedMuted) }
        }

        buildMenus()

        let screen = NanoScreenView(qmp: qmp!, model: config.model)
        screen.showTouchOverlay = savedOverlay
        screen.onUserInteraction = { [weak self] in self?.cancelAutoSetup() }
        screen.onDisconnect = { [weak self] in self?.shutdownAndTerminate() }

        let container = NanoContainerView(model: config.model, screenView: screen)
        container.showFrame = showFrame
        container.showHud = showHud
        container.scalePercent = scalePercent
        container.onButtonEvent = { [weak self] qcode, down in
            self?.cancelAutoSetup()
            self?.screenView?.sendKey(qcode, down: down)
        }
        container.relayout()

        let contentSize = container.computeContentSize()
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = config.model.displayName
        win.backgroundColor = NSColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1.0)
        win.delegate = self
        win.isReleasedWhenClosed = false
        win.contentView = container

        let autosaveName = "NanoEmuWindow_\(config.model.rawValue)"
        if !win.setFrameAutosaveName(autosaveName) {
            win.center()
        }
        win.setContentSize(contentSize)

        self.window = win
        self.containerView = container
        self.screenView = screen
        self.autoSetupDeadline = ProcessInfo.processInfo.systemUptime + 15.0

        NSApp.setActivationPolicy(.regular)
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        win.makeFirstResponder(screen)

        let ft = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollDisplay() }
        }
        RunLoop.main.add(ft, forMode: .common)
        self.frameTimer = ft

        let at = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollAudio() }
        }
        RunLoop.main.add(at, forMode: .common)
        self.audioTimer = at

        let ht = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollHudHistory() }
        }
        RunLoop.main.add(ht, forMode: .common)
        self.hudTimer = ht

        pollDisplay()
        pollAudio()

        if let secs = config.smokeTestSeconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + secs) { [weak self] in
                guard let self else { return }
                var st = Nano6AudioStats()
                if let a = self.audio { nano6_audio_get_stats(a, &st) }
                print("smoke rendered=\(self.hasRenderedFrame) fb_shm=\(self.telemetry.mapped) ring_mapped=\(st.ring_mapped) rate=\(st.rate) wr=\(st.ring_wr)")
                fflush(stdout)
                self.shutdownAndTerminate()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { cleanup() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func windowDidResignKey(_ notification: Notification) { screenView?.cancelActiveInteraction() }
    func windowWillClose(_ notification: Notification) { cleanup() }

    private func cleanup() {
        cancelAutoSetup()
        frameTimer?.invalidate(); frameTimer = nil
        audioTimer?.invalidate(); audioTimer = nil
        hudTimer?.invalidate(); hudTimer = nil
        screenView?.cancelActiveInteraction()
        if let a = audio {
            nano6_audio_destroy(a)
            audio = nil
        }
        if let fb = fbReader {
            nano6_fb_destroy(fb)
            fbReader = nil
        }
        if logFd >= 0 {
            Darwin.close(logFd)
            logFd = -1
        }
        logTail.removeAll(keepingCapacity: false)
        qmp?.close()
        qmp = nil
    }

    private func shutdownAndTerminate() {
        cleanup()
        NSApp.terminate(nil)
    }

    private func cancelAutoSetup() {
        pendingAutoSetup = false
        autoSetupTimer?.invalidate()
        autoSetupTimer = nil
    }

    private func drainLogForPresent() -> Bool {
        if config.model == .nano7 { return true }
        if logFd < 0 && !config.logPath.isEmpty {
            logFd = Darwin.open(config.logPath, O_RDONLY)
        }
        guard logFd >= 0 else { return true }
        var buf = [UInt8](repeating: 0, count: 8192)
        var data = logTail
        var readAny = false
        while true {
            let n = Darwin.read(logFd, &buf, buf.count)
            if n <= 0 { break }
            readAny = true
            data.append(buf, count: n)
        }
        guard readAny else { return false }
        let found = data.range(of: Data("present #".utf8)) != nil
        logTail = data.count > 16 ? data.suffix(16) : data
        return found
    }

    private func pollDisplay() {
        guard let qmp, qmp.isConnected, let view = screenView else { return }

        // Fast zero-copy path via fb.shm (60 fps, zero disk writes!)
        if let fb = fbReader {
            var meta = Nano6FbMeta()
            let updated: Bool = fbBGRA.withUnsafeMutableBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                return nano6_fb_poll(fb, base, &meta)
            }
            if meta.mapped {
                telemetry = TelemetrySnapshot.from(meta)
                updateWindowTitle()
                if updated, let frame = FrameImage.fromBGRA(
                    fbBGRA,
                    width: config.model.lcdWidth,
                    height: config.model.lcdHeight,
                    computeRGB: pendingAutoSetup
                ) {
                    hasRenderedFrame = true
                    view.updateFrame(frame)
                    checkAutoSetup(frame: frame)
                }
                return
            }
        }

        // Fallback path via QMP screendump (used for nano7 or when --fb-shm omitted)
        guard !config.framePath.isEmpty else { return }
        if hasRenderedFrame && !drainLogForPresent() {
            return
        }
        do {
            try qmp.screendump(to: config.framePath)
        } catch {
            shutdownAndTerminate()
            return
        }
        guard let frame = FrameImage.loadPPM(at: URL(fileURLWithPath: config.framePath)) else {
            return
        }
        hasRenderedFrame = true
        view.updateFrame(frame)
        checkAutoSetup(frame: frame)
    }

    private func checkAutoSetup(frame: FrameImage) {
        if pendingAutoSetup &&
            ProcessInfo.processInfo.systemUptime < autoSetupDeadline &&
            frame.isInitialSetupScreen {
            pendingAutoSetup = false
            let t = Timer(timeInterval: 0.8, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.autoSetupTimer = nil
                    self?.screenView?.performTap(at: CGPoint(x: 199, y: 50))
                }
            }
            RunLoop.main.add(t, forMode: .common)
            autoSetupTimer = t
        }
    }

    private func pollHudHistory() {
        containerView?.hudView.update(telemetry, appendHistory: true)
    }

    private func pollAudio() {
        if let a = audio {
            nano6_audio_poll(a)
        }
        updateWindowTitle()
    }

    private func updateWindowTitle() {
        var tags: [String] = []
        if telemetry.paused {
            tags.append("Paused")
        } else if telemetry.speed > 1 {
            tags.append("\(telemetry.speed)×")
        }
        if let a = audio {
            if nano6_audio_is_muted(a) {
                tags.append("Muted")
            } else if nano6_audio_is_playing(a) {
                tags.append("Audio")
            }
        }
        let title = tags.isEmpty ? config.model.displayName : "\(config.model.displayName) · \(tags.joined(separator: " · "))"
        if title != lastTitleState {
            lastTitleState = title
            window?.title = title
        }
    }

    private func resizeWindowToLayout() {
        guard let container = containerView, let win = window else { return }
        container.showFrame = showFrame
        container.showHud = showHud
        container.scalePercent = scalePercent
        container.relayout()
        let nextSize = container.computeContentSize()
        let oldTopLeft = NSPoint(x: win.frame.minX, y: win.frame.maxY)
        win.setContentSize(nextSize)
        var f = win.frame
        f.origin.x = oldTopLeft.x
        f.origin.y = oldTopLeft.y - f.height
        win.setFrame(f, display: true)
    }

    // MARK: Native macOS Menu Bar

    private func buildMenus() {
        let mainMenu = NSMenu()
        let appName = config.model.displayName

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About \(appName)", action: #selector(showAbout), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = NSMenuItem(title: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthers)
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // File Menu (State Save / Load / Reset / Screenshot)
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        let saveState = NSMenuItem(title: "Save State", action: #selector(saveStateAction), keyEquivalent: "s")
        saveState.target = self
        fileMenu.addItem(saveState)
        let loadState = NSMenuItem(title: "Load State", action: #selector(loadStateAction), keyEquivalent: "l")
        loadState.target = self
        fileMenu.addItem(loadState)
        let resetItem = NSMenuItem(title: "Reset Device", action: #selector(resetDeviceAction), keyEquivalent: "r")
        resetItem.target = self
        fileMenu.addItem(resetItem)
        fileMenu.addItem(.separator())
        let saveShot = NSMenuItem(title: "Save Screenshot…", action: #selector(saveScreenshot), keyEquivalent: "e")
        saveShot.target = self
        fileMenu.addItem(saveShot)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        // Edit Menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        let copyItem = NSMenuItem(title: "Copy Screen", action: #selector(copyScreen), keyEquivalent: "c")
        copyItem.target = self
        editMenu.addItem(copyItem)
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // Device Menu
        let devItem = NSMenuItem()
        let devMenu = NSMenu(title: "Device")

        let pauseItem = NSMenuItem(title: "Pause", action: #selector(togglePause), keyEquivalent: "p")
        pauseItem.target = self
        devMenu.addItem(pauseItem)

        let ffItem = NSMenuItem(title: "Fast-Forward (1× / 2× / 4×)", action: #selector(cycleSpeed), keyEquivalent: "f")
        ffItem.target = self
        devMenu.addItem(ffItem)

        let profItem = NSMenuItem(title: "Cycle Clock Profile (Stock / Safe / Max)", action: #selector(cycleProfile), keyEquivalent: "k")
        profItem.target = self
        devMenu.addItem(profItem)

        devMenu.addItem(.separator())

        // Hardware Buttons
        let sleepBtn = NSMenuItem(title: "Press Sleep / Wake (P)", action: #selector(pressPowerButton), keyEquivalent: "")
        sleepBtn.target = self
        devMenu.addItem(sleepBtn)
        let volUpBtn = NSMenuItem(title: "Press Volume Up (+)", action: #selector(pressVolUpButton), keyEquivalent: "")
        volUpBtn.target = self
        devMenu.addItem(volUpBtn)
        let volDnBtn = NSMenuItem(title: "Press Volume Down (−)", action: #selector(pressVolDownButton), keyEquivalent: "")
        volDnBtn.target = self
        devMenu.addItem(volDnBtn)
        if config.model == .nano7 {
            let homeBtn = NSMenuItem(title: "Press Home (H)", action: #selector(holdForHome), keyEquivalent: "")
            homeBtn.target = self
            devMenu.addItem(homeBtn)
            let playBtn = NSMenuItem(title: "Press Play / Pause (Space)", action: #selector(pressPlayButton), keyEquivalent: "")
            playBtn.target = self
            devMenu.addItem(playBtn)
        }

        if config.model.supportsMultiTouch {
            devMenu.addItem(.separator())
            let rotCW = NSMenuItem(title: "Rotate Right 90° (Two-Finger)", action: #selector(rotateClockwise), keyEquivalent: "]")
            rotCW.target = self
            devMenu.addItem(rotCW)
            let rotCCW = NSMenuItem(title: "Rotate Left 90° (Two-Finger)", action: #selector(rotateCounterClockwise), keyEquivalent: "[")
            rotCCW.target = self
            devMenu.addItem(rotCCW)
            let homeHold = NSMenuItem(title: "Return to Home (Touch & Hold)", action: #selector(holdForHome), keyEquivalent: "H")
            homeHold.keyEquivalentModifierMask = [.command, .shift]
            homeHold.target = self
            devMenu.addItem(homeHold)
            let twoHold = NSMenuItem(title: "Two-Finger Hold", action: #selector(twoFingerHold), keyEquivalent: "")
            twoHold.target = self
            devMenu.addItem(twoHold)
            let overlayItem = NSMenuItem(title: "Show Two-Finger Overlay", action: #selector(toggleOverlay), keyEquivalent: "t")
            overlayItem.keyEquivalentModifierMask = [.command, .option]
            overlayItem.target = self
            devMenu.addItem(overlayItem)
        }

        devMenu.addItem(.separator())
        let muteItem = NSMenuItem(title: "Mute Audio", action: #selector(toggleMute), keyEquivalent: "M")
        muteItem.keyEquivalentModifierMask = [.command, .shift]
        muteItem.target = self
        devMenu.addItem(muteItem)

        let keys = NSMenuItem(title: "Button Mapping", action: nil, keyEquivalent: "")
        let editor = NSMenu(title: keys.title)
        var buttons = [("P · Sleep/Wake","p"), ("+ · Volume Up","equal"), ("− · Volume Down","minus")]
        if config.model == .nano7 { buttons += [("H · Home","h"),("Space · Play/Pause","spc")] }
        for source in buttons {
            let key = NSMenuItem(title: source.0, action: nil, keyEquivalent: "")
            let choices = NSMenu(title: source.0)
            for dest in buttons {
                let item = NSMenuItem(title: dest.0.components(separatedBy: " · ").last ?? dest.0,
                                      action: #selector(remap(_:)), keyEquivalent: "")
                item.representedObject = [source.1, dest.1]
                item.target = self
                choices.addItem(item)
            }
            key.submenu = choices
            editor.addItem(key)
        }
        keys.submenu = editor
        devMenu.addItem(keys)

        // Dual-Model Switcher
        if !config.switchOutPath.isEmpty {
            devMenu.addItem(.separator())
            if config.model == .nano6 {
                for (title, act) in [("Import Music Folder…", #selector(importMusicFolder)),
                                    ("Mount Folder as New Disk…", #selector(mountFolder)),
                                    ("Export Manual Snapshot…", #selector(exportFolder)),
                                    ("Use Original NAND", #selector(originalDisk))] {
                    let item = NSMenuItem(title: title, action: act, keyEquivalent: "")
                    item.target = self
                    devMenu.addItem(item)
                }
                devMenu.addItem(.separator())
                for (title, mode) in [("RetailOS", "osos"), ("Disk Mode", "disk"), ("Diagnostic Mode", "diag")] {
                    let item = NSMenuItem(title: title, action: #selector(bootMode(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = mode
                    devMenu.addItem(item)
                }
            }
            let targetModel: NanoModel = config.model == .nano6 ? .nano7 : .nano6
            let swItem = NSMenuItem(
                title: "Switch to \(targetModel.displayName)",
                action: #selector(switchModelAction),
                keyEquivalent: "D"
            )
            swItem.keyEquivalentModifierMask = [.command, .shift]
            swItem.target = self
            devMenu.addItem(swItem)
        }

        devItem.submenu = devMenu
        mainMenu.addItem(devItem)

        // View Menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        for (pct, key) in [(100, "1"), (150, "2"), (200, "3"), (300, "4")] {
            let w = config.model.lcdWidth * pct / 100
            let h = config.model.lcdHeight * pct / 100
            let it = NSMenuItem(title: "Zoom \(pct)% (\(w)×\(h))", action: #selector(selectScale(_:)), keyEquivalent: key)
            it.tag = pct
            it.target = self
            viewMenu.addItem(it)
        }
        viewMenu.addItem(.separator())
        let frameItem = NSMenuItem(title: "Device Frame", action: #selector(toggleDeviceFrame), keyEquivalent: "d")
        frameItem.target = self
        viewMenu.addItem(frameItem)
        let hudItem = NSMenuItem(title: "Usage HUD", action: #selector(toggleUsageHud), keyEquivalent: "u")
        hudItem.target = self
        viewMenu.addItem(hudItem)
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Window Menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        winItem.submenu = winMenu
        mainMenu.addItem(winItem)
        NSApp.windowsMenu = winMenu

        // Help Menu
        let helpItem = NSMenuItem()
        let helpMenu = NSMenu(title: "Help")
        let guideItem = NSMenuItem(title: "Controls & Shortcuts", action: #selector(showGestureGuide), keyEquivalent: "?")
        guideItem.target = self
        helpMenu.addItem(guideItem)
        helpItem.submenu = helpMenu
        mainMenu.addItem(helpItem)
        NSApp.helpMenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(togglePause):
            menuItem.state = telemetry.paused ? .on : .off
            return true
        case #selector(cycleSpeed):
            menuItem.title = "Fast-Forward (\(max(telemetry.speed, 1))× → \(telemetry.speed >= 4 ? 1 : max(telemetry.speed, 1) * 2)×)"
            return true
        case #selector(cycleProfile):
            menuItem.title = "Clock Profile: \(telemetry.profileName) (Cycle)"
            return true
        case #selector(toggleMute):
            menuItem.state = (audio.map { nano6_audio_is_muted($0) } ?? telemetry.muted) ? .on : .off
            return true
        case #selector(toggleOverlay):
            menuItem.state = (screenView?.showTouchOverlay ?? true) ? .on : .off
            return config.model.supportsMultiTouch
        case #selector(toggleDeviceFrame):
            menuItem.state = showFrame ? .on : .off
            return true
        case #selector(toggleUsageHud):
            menuItem.state = showHud ? .on : .off
            return true
        case #selector(selectScale(_:)):
            menuItem.state = menuItem.tag == scalePercent ? .on : .off
            return true
        case #selector(remap(_:)):
            guard let pair = menuItem.representedObject as? [String] else { return false }
            let selected = UserDefaults.standard.string(forKey: "\(config.model.rawValue).key.\(pair[0])") ?? pair[0]
            menuItem.state = selected == pair[1] ? .on : .off
            return true
        case #selector(originalDisk):
            return !config.volume.isEmpty
        case #selector(exportFolder):
            return !config.volume.isEmpty && FileManager.default.fileExists(atPath: config.stateDir + "/manual/nand.n6ov")
        case #selector(switchModelAction):
            return config.canSwitchModel
        case #selector(copyScreen), #selector(saveScreenshot):
            return screenView?.latestImage != nil
        default:
            return true
        }
    }

    // MARK: Actions

    @objc private func saveStateAction() { screenView?.tapKey("f13", hold: 0.05) }
    @objc private func loadStateAction() { screenView?.tapKey("f14", hold: 0.05) }
    @objc private func resetDeviceAction() { screenView?.tapKey("f1", hold: 0.05) }
    @objc private func togglePause() { screenView?.tapKey("f5", hold: 0.05) }
    @objc private func cycleSpeed() { screenView?.tapKey("f6", hold: 0.05) }
    @objc private func cycleProfile() { screenView?.tapKey("f11", hold: 0.05) }

    @objc private func pressPowerButton() { screenView?.tapKey("p", hold: 0.12) }
    @objc private func pressVolUpButton() { screenView?.tapKey("equal", hold: 0.12) }
    @objc private func pressVolDownButton() { screenView?.tapKey("minus", hold: 0.12) }
    @objc private func pressPlayButton() { screenView?.tapKey("spc", hold: 0.12) }

    @objc private func rotateClockwise() { screenView?.performTwoFingerRotate(clockwise: true) }
    @objc private func rotateCounterClockwise() { screenView?.performTwoFingerRotate(clockwise: false) }
    @objc private func holdForHome() { screenView?.performTouchAndHoldHome() }
    @objc private func twoFingerHold() { screenView?.performTwoFingerHold() }

    @objc private func toggleMute() {
        if let a = audio {
            let next = !nano6_audio_is_muted(a)
            nano6_audio_set_muted(a, next)
            UserDefaults.standard.set(next, forKey: muteKey)
        }
        screenView?.tapKey("f8", hold: 0.05)
        pollAudio()
    }

    @objc private func toggleOverlay() {
        guard let view = screenView else { return }
        view.showTouchOverlay.toggle()
        UserDefaults.standard.set(view.showTouchOverlay, forKey: overlayKey)
    }

    @objc private func toggleDeviceFrame() {
        showFrame.toggle()
        UserDefaults.standard.set(showFrame, forKey: frameKey)
        resizeWindowToLayout()
    }

    @objc private func toggleUsageHud() {
        showHud.toggle()
        UserDefaults.standard.set(showHud, forKey: hudKey)
        resizeWindowToLayout()
    }

    @objc private func selectScale(_ sender: NSMenuItem) {
        let pct = sender.tag
        guard [100, 150, 200, 300].contains(pct) else { return }
        scalePercent = pct
        UserDefaults.standard.set(pct, forKey: scaleKey)
        resizeWindowToLayout()
    }

    @objc private func remap(_ item: NSMenuItem) {
        guard let pair = item.representedObject as? [String] else { return }
        screenView?.cancelActiveInteraction()
        UserDefaults.standard.set(pair[1], forKey: "\(config.model.rawValue).key.\(pair[0])")
    }

    private func switchDisk(_ volume: String) throws {
        try ("volume=" + volume).write(toFile: config.switchOutPath, atomically: true, encoding: .utf8)
        shutdownAndTerminate()
    }

    @objc private func originalDisk() {
        do { try switchDisk("") } catch { NSAlert(error: error).runModal() }
    }

    private func diskTool(_ args: [String]) throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("nano6-volume")
        tool.arguments = args
        let errors = Pipe()
        tool.standardError = errors
        try tool.run()
        let data = errors.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        if tool.terminationStatus != 0 {
            throw NSError(domain: "NanoDisk", code: Int(tool.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: String(decoding: data, as: UTF8.self)])
        }
    }

    @objc private func importMusicFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Build Library and Restart"
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let save = NSSavePanel()
        save.nameFieldStringValue = "NanoMusic-\(UUID().uuidString.prefix(6)).fat"
        guard save.runModal() == .OK, let url = save.url else { return }
        do {
            let target = url.standardizedFileURL.path
            guard !FileManager.default.fileExists(atPath: target), !target.hasPrefix(source.standardizedFileURL.path + "/") else {
                throw NSError(domain: "NanoDisk", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose a new file outside the source folder."])
            }
            try diskTool(["music", source.path, target])
            try switchDisk(target)
        } catch { NSAlert(error: error).runModal() }
    }

    @objc private func mountFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Copy and Restart"
        guard panel.runModal() == .OK, let source = panel.url else { return }
        let save = NSSavePanel()
        save.nameFieldStringValue = "Nano-\(UUID().uuidString.prefix(6)).fat"
        guard save.runModal() == .OK, let url = save.url else { return }
        do {
            let target = url.standardizedFileURL.path
            guard !FileManager.default.fileExists(atPath: target), !target.hasPrefix(source.standardizedFileURL.path + "/") else {
                throw NSError(domain: "NanoDisk", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose a new file outside the source folder."])
            }
            try diskTool([source.path, target])
            try switchDisk(target)
        } catch { NSAlert(error: error).runModal() }
    }

    @objc private func exportFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Export Here"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        let url = parent.appendingPathComponent("Nano-\(UUID().uuidString.prefix(8))")
        do {
            try diskTool(["export", config.volume, url.path, config.stateDir + "/manual/nand.n6ov"])
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch { NSAlert(error: error).runModal() }
    }

    @objc private func bootMode(_ item: NSMenuItem) {
        guard let mode = item.representedObject as? String else { return }
        do {
            try mode.write(toFile: config.switchOutPath, atomically: true, encoding: .utf8)
            shutdownAndTerminate()
        } catch { NSAlert(error: error).runModal() }
    }

    @objc private func switchModelAction() {
        guard !config.switchOutPath.isEmpty else { return }
        let target: NanoModel = config.model == .nano6 ? .nano7 : .nano6
        try? target.rawValue.write(toFile: config.switchOutPath, atomically: true, encoding: .utf8)
        shutdownAndTerminate()
    }

    @objc private func copyScreen() {
        guard let cg = screenView?.latestImage else { return }
        let rep = NSBitmapImageRep(cgImage: cg)
        let pb = NSPasteboard.general
        pb.clearContents()
        if let png = rep.representation(using: .png, properties: [:]) {
            pb.setData(png, forType: .png)
        }
        if let tiff = rep.tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
        }
    }

    @objc private func saveScreenshot() {
        guard let cg = screenView?.latestImage, let win = window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "ipod-\(config.model.rawValue).png"
        panel.beginSheetModal(for: win) { resp in
            guard resp == .OK, let url = panel.url else { return }
            let rep = NSBitmapImageRep(cgImage: cg)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: url)
            }
        }
    }

    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = "\(config.model.displayName) · NanoEmu"
        alert.informativeText = """
        Native macOS frontend for QEMU iPod nano emulation with zero-copy 60 fps display, PMU hardware buttons, live RTC, LZ4 save states, clock profiles, MBX 3D, multi-touch gestures, and live CoreAudio.
        """
        if let win = window { alert.beginSheetModal(for: win) } else { alert.runModal() }
    }

    @objc private func showGestureGuide() {
        let alert = NSAlert()
        alert.messageText = "\(config.model.displayName) Controls & Shortcuts"
        alert.informativeText = """
        • Hardware Buttons: P = Sleep/Wake, +/= = Vol Up, - = Vol Down (or click bezel buttons)
        • State & Speed: ⌘S Save, ⌘L Load, ⌘R Reset, ⌘P Pause, ⌘F Fast-Forward (Tab hold = 4×)
        • Performance: ⌘K Cycle Clock Profile (Stock/Safe/Max), ⌘U Usage HUD, ⌘D Device Frame
        • Multi-Touch (nano 6G): Trackpad rotate/pinch, ⌥+Drag / Right-Drag, ⌘[ / ⌘] Rotate 90°, ⇧⌘H Hold Home
        • Dual-Model: ⇧⌘D Switch iPod nano 6G ↔ 7G · ⇧⌘M Mute · ⌘C Copy · ⌘E Screenshot
        """
        if let win = window { alert.beginSheetModal(for: win) } else { alert.runModal() }
    }
}

// MARK: - Headless CoreAudio Verification Mode

func runVerifyAudio(ringPath: String, duration: Double) -> Int32 {
    guard let a = ringPath.withCString({ nano6_audio_create($0) }) else {
        fputs("verify-audio: failed to create audio engine\n", stderr)
        return 2
    }
    defer { nano6_audio_destroy(a) }

    let end = Date().addingTimeInterval(duration)
    while Date() < end {
        nano6_audio_poll(a)
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }

    var st = Nano6AudioStats()
    nano6_audio_get_stats(a, &st)
    let json = """
    {"ring_mapped":\(st.ring_mapped),"queue_running":\(st.queue_running),"rate":\(st.rate),"ring_wr":\(st.ring_wr),"callbacks":\(st.callbacks),"frames_played":\(st.frames_played),"nonzero_frames":\(st.nonzero_frames),"peak":\(st.peak),"underruns":\(st.underruns),"skips":\(st.skips)}
    """
    print(json)
    fflush(stdout)
    return (st.ring_mapped && st.callbacks > 0 && st.nonzero_frames > 0 && st.peak > 100) ? 0 : 1
}

// MARK: - Entry Point

func parseArgs() -> LaunchConfig {
    var cfg = LaunchConfig()
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        switch args[i] {
        case "--model" where i + 1 < args.count:
            if let m = NanoModel(rawValue: args[i + 1]) { cfg.model = m }
            i += 2
        case "--qmp" where i + 1 < args.count:
            cfg.qmpPath = args[i + 1]; i += 2
        case "--fb-shm" where i + 1 < args.count:
            cfg.fbShmPath = args[i + 1]; i += 2
        case "--log" where i + 1 < args.count:
            cfg.logPath = args[i + 1]; i += 2
        case "--frame" where i + 1 < args.count:
            cfg.framePath = args[i + 1]; i += 2
        case "--ring" where i + 1 < args.count:
            cfg.ringPath = args[i + 1]; i += 2
        case "--volume" where i + 1 < args.count:
            cfg.volume = args[i + 1]; i += 2
        case "--state-dir" where i + 1 < args.count:
            cfg.stateDir = args[i + 1]; i += 2
        case "--switch-out" where i + 1 < args.count:
            cfg.switchOutPath = args[i + 1]; i += 2
        case "--can-switch":
            cfg.canSwitchModel = true; i += 1
        case "--manual":
            cfg.manual = true; i += 1
        case "--smoke-test" where i + 1 < args.count:
            cfg.smokeTestSeconds = Double(args[i + 1]); i += 2
        case "--verify-audio" where i + 1 < args.count:
            cfg.verifyAudioRing = args[i + 1]; i += 2
        case "--duration" where i + 1 < args.count:
            cfg.verifyAudioDuration = Double(args[i + 1]) ?? 3.5; i += 2
        default:
            i += 1
        }
    }
    return cfg
}

let cfg = parseArgs()
if let ring = cfg.verifyAudioRing {
    exit(runVerifyAudio(ringPath: ring, duration: cfg.verifyAudioDuration))
}
if cfg.qmpPath.isEmpty {
    fputs("Usage: nano6-ui --qmp <sock> [--fb-shm <fb.shm>] [--frame <screen.ppm>] [--ring <audio.ring>] [--model nano6|nano7]\n", stderr)
    exit(2)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = NanoAppDelegate(config: cfg)
    app.delegate = delegate
    app.run()
}
