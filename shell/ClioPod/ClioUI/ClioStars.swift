import SwiftUI

/// Five stars under one finger: tap one, or slide along them. The star already
/// chosen, touched again, clears the rating.
struct ClioStarRow: View {
    let stars: Int
    var size: CGFloat = 24
    /// Each star's width; its height is the row's.
    var step: CGFloat = 40
    var height: CGFloat = 44
    /// Called when the finger lifts.
    let choose: (Int) -> Void

    @State private var sliding: Int?
    @State private var began: Int?

    var body: some View {
        let shown = sliding ?? stars
        HStack(spacing: 0) {
            ForEach(1...5, id: \.self) { n in
                Image(systemName: n <= shown ? "star.fill" : "star")
                    .font(.system(size: size, weight: .medium))
                    .clioOnLight(n <= shown ? .focus : .glow)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: step, height: height)
            }
        }
        .contentShape(.rect)
        #if !os(tvOS)
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if began == nil { began = stars }
                    sliding = star(at: value.location.x)
                }
                .onEnded { value in
                    let tapped = abs(value.translation.width) < 8
                    let n = star(at: value.location.x)
                    choose(tapped && n == began ? 0 : n)
                    sliding = nil
                    began = nil
                }
        )
        #endif
        .sensoryFeedback(.selection, trigger: shown)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(String(localized: "Rating")))
        .accessibilityValue(Text(ClioStars.spoken(stars)))
        .accessibilityAdjustableAction { direction in
            choose(min(5, max(0, stars + (direction == .increment ? 1 : -1))))
        }
        .accessibilityIdentifier("clio.stars")
    }

    /// Left of the first star is none.
    private func star(at x: CGFloat) -> Int { x < 0 ? 0 : min(5, Int(x / step) + 1) }
}

enum ClioStars {
    /// "★★★", for the end of a row.
    static func text(_ n: Int) -> String { String(repeating: "★", count: n) }
    static func spoken(_ n: Int) -> String {
        n == 0 ? String(localized: "No stars") : String(localized: "\(n) stars")
    }
}
