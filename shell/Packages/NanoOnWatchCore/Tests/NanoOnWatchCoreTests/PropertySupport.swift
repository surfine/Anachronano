import Foundation
import Observation

/// SplitMix64: small, fast and fully determined by its seed, so every property test
/// replays the same cases on every run. A failing case names its seed and index.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func double(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &self) }
    mutating func bool() -> Bool { Bool.random(using: &self) }
    mutating func pick<T>(_ items: [T]) -> T { items[int(0...(items.count - 1))] }

    /// A word of 0…`maxLength` characters from `alphabet`.
    mutating func string(from alphabet: [Character], maxLength: Int) -> String {
        String((0..<int(0...maxLength)).map { _ in pick(alphabet) })
    }
}

/// Fixed seeds shared by the property tests.
enum PropertySeeds {
    static let all: [UInt64] = [1, 2, 3, 0x6E616E6F, 0xDEAD_BEEF, 42, 2011, 0xC0FFEE]
}

/// How many of `steps` change what `read` observes (Observation framework): tracking
/// is armed before each step and counts a step when it fires.
@MainActor
func observedChanges(_ read: @escaping @MainActor () -> Void, steps: Int, step: @MainActor (Int) -> Void) -> Int {
    final class Flag: @unchecked Sendable { var fired = false }
    var changes = 0
    for i in 0..<steps {
        let flag = Flag()
        withObservationTracking { read() } onChange: { flag.fired = true }
        step(i)
        if flag.fired { changes += 1 }
    }
    return changes
}
