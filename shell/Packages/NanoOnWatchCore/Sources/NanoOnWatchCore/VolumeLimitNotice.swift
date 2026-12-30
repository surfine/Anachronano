import Foundation

/// Decides when the Digital Crown has just reached the configured volume limit.
///
/// One notice per approach: arriving at the limit from below fires once, further
/// crown steps while the volume stays at the limit stay silent, and turning back
/// below the limit arms the next approach.
public struct VolumeLimitNotice: Equatable, Sendable {
    /// Whether the last observed volume was at (or above) the limit.
    public private(set) var isAtLimit: Bool

    public init(isAtLimit: Bool = false) {
        self.isAtLimit = isAtLimit
    }

    /// Records the current volume without showing a notice.
    public mutating func sync(volume: Double, limit: Double) {
        isAtLimit = volume >= limit
    }

    /// Feeds the volume after one crown step. Returns true only on the step that
    /// arrives at the limit from below.
    @discardableResult
    public mutating func update(volume: Double, limit: Double) -> Bool {
        let atLimit = volume >= limit
        defer { isAtLimit = atLimit }
        return atLimit && !isAtLimit
    }
}
