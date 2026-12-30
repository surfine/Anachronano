import CoreGraphics
import Foundation
import Testing
@testable import NanoOnWatchCore

// Invariants from docs/NANO6-INVARIANTS.md that had no test before this round. Finite
// domains are checked exhaustively; the others with fixed-seed random cases, and the
// document gives the argument for why the cases cover the claim.

@Suite("Invariants: passcode state machine")
struct PasscodeInvariantTests {
    /// I-P1. For a stored code, exactly one of the 10,000 entries is accepted, on every
    /// purpose that checks the stored code.
    @Test("Exactly the stored code passes, over all 10,000 entries",
          arguments: [PasscodePurpose.unlock, .turnOff, .change, .volumeLimitUnlock])
    func onlyStoredCodePasses(purpose: PasscodePurpose) {
        for stored in ["0000", "2468", "9999", "1357"] {
            var accepted: [String] = []
            for n in 0..<10_000 {
                let code = String(format: "%04d", n)
                var s = PasscodeSession(purpose: purpose, current: stored)
                var last = PasscodeOutcome.pending
                for ch in code { last = s.tap(Int(String(ch))!) }
                let passed = last != .pending || s.stage != .verifyCurrent
                if passed { accepted.append(code) }
                if !passed { #expect(s.message == .wrongPasscode && s.field.isEmpty) }
            }
            #expect(accepted == [stored], "\(purpose) stored \(stored)")
        }
    }

    private enum Action: CaseIterable, Hashable { case zero, one, delete, hold, cancel }

    /// I-P2. Bounded model check. The session compares whole codes only for equality
    /// (with `current` and `pending`) and never looks at a digit's value, so a 2-letter
    /// alphabet ({0,1}^4 = 16 codes) realises every equality pattern among the at most
    /// three codes in play. Every state reachable from every start is visited (BFS),
    /// and the invariants below hold in each.
    @Test("Every reachable state keeps the passcode invariants (exhaustive over {0,1})")
    func reachableStates() {
        let purposes: [PasscodePurpose] = [.unlock, .set, .change, .turnOff, .volumeLimitSet, .volumeLimitUnlock]
        var visited = 0
        for purpose in purposes {
            for current in [nil, "0000", "0101"] as [String?] {
                let start = PasscodeSession(purpose: purpose, current: current)
                var seen: Set<String> = []
                var queue = [start]
                func key(_ s: PasscodeSession) -> String {
                    "\(s.stage)|\(s.field.code)|\(String(describing: s.message))|\(s.pending ?? "-")"
                }
                seen.insert(key(start))
                while let s = queue.popLast() {
                    visited += 1
                    // Invariants of a resting state.
                    #expect(s.field.count < PasscodeField.length, "a complete field is always consumed")
                    #expect((s.stage == .confirmNew) == (s.pending != nil))
                    #expect(s.purpose == purpose && s.current == current, "purpose and stored code never change")
                    if purpose == .change, let p = s.pending { #expect(p != current, "a new code differs from the old") }
                    for a in Action.allCases {
                        var next = s
                        let out: PasscodeOutcome
                        switch a {
                        case .zero: out = next.tap(0)
                        case .one: out = next.tap(1)
                        case .delete: out = next.delete()
                        case .hold: out = next.holdDelete()
                        case .cancel: out = next.cancel()
                        }
                        switch out {
                        case .unlocked, .turnedOff:
                            #expect(s.stage == .verifyCurrent && s.field.code + (a == .zero ? "0" : "1") == current)
                        case let .set(code):
                            #expect(purpose == .set || purpose == .volumeLimitSet)
                            #expect(s.stage == .confirmNew && code == s.pending)
                        case let .changed(code):
                            #expect(purpose == .change && code == s.pending && code != current)
                        case .cancelled:
                            #expect(a != .zero && a != .one)
                        case .pending:
                            break
                        }
                        if out == .pending, seen.insert(key(next)).inserted { queue.append(next) }
                    }
                }
            }
        }
        #expect(visited > 100)
    }
}

@Suite("Invariants: geometry")
struct GeometryInvariantTests {
    private static let sizes: [CGSize] = ScreenMaskTable.bundled.sizes.map { CGSize(width: $0.widthPt, height: $0.heightPt) }

    /// I-G1. toCanvas ∘ toScreen = id and toScreen ∘ toCanvas = id (affine with scale > 0).
    @Test("Screen and canvas coordinates are inverse maps", arguments: PropertySeeds.all)
    func inverse(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for size in Self.sizes {
            for mode in NanoDisplayMode.allCases {
                let g = NanoCanvasGeometry(screenSize: size, mode: mode)
                #expect(g.scale > 0)
                for _ in 0..<50 {
                    let p = CGPoint(x: rng.double(-50...300), y: rng.double(-50...350))
                    let a = g.toCanvas(g.toScreen(p)), b = g.toScreen(g.toCanvas(p))
                    #expect(abs(a.x - p.x) < 1e-9 && abs(a.y - p.y) < 1e-9)
                    #expect(abs(b.x - p.x) < 1e-9 && abs(b.y - p.y) < 1e-9)
                }
            }
        }
    }

    /// I-G2. Insets over a band cover the insets of any band inside it, and are never
    /// negative. (`insets` is a max over the rows a band touches.)
    @Test("Safe insets are monotone in the band", arguments: PropertySeeds.all)
    func insetsMonotone(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for size in Self.sizes {
            for mode in NanoDisplayMode.allCases {
                let g = NanoCanvasGeometry(screenSize: size, mode: mode)
                for _ in 0..<60 {
                    let y0 = rng.double(0...g.canvasHeight - 2), y1 = rng.double(y0 + 1...g.canvasHeight)
                    let s0 = rng.double(y0...y1 - 0.5), s1 = rng.double(s0 + 0.25...y1)
                    let outer = g.safeInsets(canvasY0: y0, canvasY1: y1)
                    let inner = g.safeInsets(canvasY0: s0, canvasY1: s1)
                    #expect(inner.left >= 0 && inner.right >= 0)
                    #expect(inner.left <= outer.left + 1e-9 && inner.right <= outer.right + 1e-9)
                    let span = g.safeSpan(canvasY0: y0, canvasY1: y1)
                    #expect(span.lowerBound >= 0 && span.upperBound <= 240)
                }
            }
        }
    }

    /// I-G3. Fill-mode canvas: 240 wide, height = 240 × h / w, and it covers the screen.
    @Test("Fill canvas covers the screen at one scale", arguments: PropertySeeds.all)
    func fillCovers(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for _ in 0..<100 {
            let w = rng.double(120...260), h = w * rng.double(1.0...1.4)
            let g = NanoCanvasGeometry(screenSize: CGSize(width: w, height: h), mode: .fill)
            #expect(abs(g.scale * 240 - w) < 1e-9)
            #expect(abs(g.canvasHeight * g.scale - h) < 1e-9)
            let corner = g.toScreen(CGPoint(x: 240, y: g.canvasHeight))
            #expect(abs(corner.x - w) < 1e-9 && abs(corner.y - h) < 1e-9)
        }
    }
}

@Suite("Invariants: playback queue")
struct QueueInvariantTests {
    private static func tracks(_ n: Int) -> [MusicTrack] {
        (0..<n).map { MusicTrack(id: "t\($0)", title: "T\($0)", artist: "", album: "", genre: "", duration: 200, fileName: "t\($0).m4a") }
    }

    /// I-Q1. A shuffle is a permutation; with a kept track it comes first. Exhaustive
    /// over n ≤ 6 and every kept index, then random sizes.
    @Test("Shuffle is a permutation and keeps the chosen first track", arguments: PropertySeeds.all)
    func shufflePermutation(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        var cases: [(Int, Int?)] = []
        for n in 0...6 { cases.append((n, nil)); for k in 0..<n { cases.append((n, k)) } }
        for _ in 0..<30 { let n = rng.int(7...200); cases.append((n, rng.bool() ? nil : rng.int(0...n - 1))) }
        for (n, k) in cases {
            let list = Self.tracks(n)
            let keep = k.map { list[$0].id }
            let out = PlaybackState.shuffledOrder(list, keepingFirst: keep, seed: rng.next())
            #expect(out.map(\.id).sorted() == list.map(\.id).sorted(), "n \(n)")
            if let keep { #expect(out.first?.id == keep) }
        }
    }

    /// I-Q2. Toggling shuffle keeps the playing track and the queue's contents; toggling
    /// it twice restores the original order.
    @Test("Shuffle on and off keeps the current track and restores the order", arguments: PropertySeeds.all)
    func shuffleRoundTrip(seed: UInt64) {
        var rng = SeededRandom(seed: seed)
        for _ in 0..<40 {
            let list = Self.tracks(rng.int(1...40))
            var p = PlaybackState(seed: rng.next())
            p.play(list, startAt: rng.int(0...list.count - 1))
            let current = p.currentTrack?.id
            p.toggleShuffle()
            #expect(p.currentTrack?.id == current)
            #expect(p.queue.map(\.id).sorted() == list.map(\.id).sorted())
            p.toggleShuffle()
            #expect(p.currentTrack?.id == current)
            #expect(p.queue.map(\.id) == list.map(\.id))
        }
    }
}
