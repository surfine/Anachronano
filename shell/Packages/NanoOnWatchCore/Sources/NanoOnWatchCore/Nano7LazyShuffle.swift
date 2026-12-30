import Foundation

/// A lazy random permutation of `0..<count`: the n-th index is computed in O(1)
/// memory and O(log n) time from a 64-bit seed (a small Feistel network with cycle
/// walking). "Shuffle All" plays the first index at once and asks for the next
/// only when it is needed, instead of building and shuffling a 50,000-item queue.
public struct PlayerLazyShuffle: Sendable, Equatable {
    public let count: Int
    public let seed: UInt64

    public init(count: Int, seed: UInt64) {
        self.count = max(0, count)
        self.seed = seed
    }

    /// A shuffle with a fresh random seed.
    public static func random(count: Int) -> PlayerLazyShuffle {
        var g = SystemRandomNumberGenerator()
        return PlayerLazyShuffle(count: count, seed: g.next())
    }

    /// The index at `position` (0 is the first song to play).
    public func index(at position: Int) -> Int? {
        guard position >= 0, position < count, count > 0 else { return nil }
        if count == 1 { return 0 }
        // Domain of the Feistel network: the smallest power of two >= count.
        var bits = 1
        while (1 << bits) < count { bits += 1 }
        let half = (bits + 1) / 2
        let mask = UInt64((1 << half) - 1)
        // Round keys derived from the seed (stable, independent of position).
        var keys: [UInt64] = []
        keys.reserveCapacity(6)
        var k = seed &+ 0x9E37_79B9_7F4A_7C15
        for _ in 0..<6 {
            k = Self.mix(k)
            keys.append(k)
        }
        var value = UInt64(position)
        repeat {
            var left = (value >> UInt64(half)) & mask
            var right = value & mask
            for round in 0..<6 {
                let f = Self.mix(right ^ keys[round]) & mask
                let next = left ^ f
                left = right
                right = next
            }
            value = (left << UInt64(half)) | right
        } while value >= UInt64(count)
        return Int(value)
    }

    private static func mix(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A cursor over `PlayerLazyShuffle`: `nextIndex()` yields the whole library once,
/// in shuffled order, without storing the order.
public struct PlayerShuffleCursor: Sendable {
    public let shuffle: PlayerLazyShuffle
    public private(set) var position = 0

    public init(count: Int, seed: UInt64) {
        shuffle = PlayerLazyShuffle(count: count, seed: seed)
    }

    public init(shuffle: PlayerLazyShuffle) {
        self.shuffle = shuffle
    }

    public var remaining: Int { max(0, shuffle.count - position) }

    public mutating func nextIndex() -> Int? {
        guard position < shuffle.count else { return nil }
        defer { position += 1 }
        return shuffle.index(at: position)
    }
}

#if !CLIO_STORE
public typealias Nano7LazyShuffle = PlayerLazyShuffle
public typealias Nano7ShuffleCursor = PlayerShuffleCursor
#endif
