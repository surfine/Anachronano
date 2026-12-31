import Foundation

/// The podcast playback speed as a key reads it: 1×, 1.25×, 1.5×.
enum ClioSpeedLabel {
    static func label(_ rate: Double) -> String {
        var s = String(format: "%.2f", rate)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s + "×"
    }
}
