import NanoOnWatchCore
import SwiftUI

/// Chinese and Japanese lyrics beside the record: vertical lines from right to
/// left that move on with the song. The line being sung stands one line in
/// from the right edge, with the one before it still in sight. Sliding looks
/// ahead or back; three seconds after the hand is gone it follows again.
/// Touching a line plays from there.
struct ClioVerticalLyrics: View {
    let runtime: ClioRuntime
    let lyrics: TimedLyrics
    /// The characters' size at the standard text size.
    var standardSize: CGFloat
    /// They grow with the person's text size; a line that no longer fits the
    /// height goes on in a second column.
    @ScaledMetric(relativeTo: .title2) private var hundred: CGFloat = 100
    private var size: CGFloat { standardSize * min(hundred / 100, 1.7) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var current = -1
    @State private var following = true
    @State private var phase = ScrollPhase.idle

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    // The first line stands at the right end of the row. The
                    // order is turned here, not with a right-to-left layout:
                    // `scrollTo` does not move such a row.
                    HStack(alignment: .top, spacing: size * 1.1) {
                        ForEach(Array(lyrics.lines.enumerated()).reversed(), id: \.offset) { index, line in
                            column(index, line.text, height: geo.size.height)
                                .id(index)
                                .accessibilitySortPriority(Double(-index))
                        }
                    }
                    // Room after the last line, so it too can reach its place,
                    // with only the line before it to its right.
                    .padding(.leading, max(0, geo.size.width - size * 3.1))
                    .accessibilityElement(children: .contain)
                }
                .scrollIndicators(.hidden)
                .scrollClipDisabled()
                .mask {
                    // Lines come and go through a soft edge in the page's margin.
                    HStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: 16)
                        Rectangle()
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 16)
                    }
                    .padding(.horizontal, -16)
                }
                .defaultScrollAnchor(.trailing)
                .onScrollPhaseChange { _, new in
                    phase = new
                    if new == .tracking || new == .interacting { following = false }
                }
                .task(id: phase) {
                    guard lyrics.isSynced, !following, phase == .idle else { return }
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    following = true
                    follow(proxy, animated: true)
                }
                .onChange(of: current) { _, _ in
                    if following { follow(proxy, animated: true) }
                }
                .task {
                    current = index(at: .now)
                    await Task.yield()
                    follow(proxy, animated: false)
                }
            }
        }
        .background {
            TimelineView(.periodic(from: .now, by: 0.25)) { tick in
                Color.clear.onChange(of: index(at: tick.date)) { _, new in
                    withAnimation(reduceMotion ? ClioMotion.reduced : ClioMotion.curve(0.30)) { current = new }
                }
            }
        }
        // Sideways here moves the lyrics, not the pages.
        .clioHorizontal()
    }

    private func index(at date: Date) -> Int {
        guard lyrics.isSynced else { return -1 }
        return lyrics.index(at: runtime.playback.elapsedForDisplay(at: date)) ?? -1
    }

    private func follow(_ proxy: ScrollViewProxy, animated: Bool) {
        guard lyrics.isSynced else { return }
        let target = max(0, current - 1)
        withAnimation(animated ? (reduceMotion ? ClioMotion.reduced : ClioMotion.readingLine) : nil) {
            proxy.scrollTo(target, anchor: .trailing)
        }
    }

    @ViewBuilder
    private func column(_ index: Int, _ text: String, height: CGFloat) -> some View {
        let count = max(1, VerticalColumns.columns(text, rows: ClioVerticalPage.rows(height: height, size: size)).count)
        let width = CGFloat(count) * size + CGFloat(count - 1) * size * ClioVerticalPage.columnGap
        Button {
            guard let time = lyrics.lines[index].time else { return }
            following = true
            runtime.playback.seek(to: time)
        } label: {
            ClioVerticalPage(lines: [text], size: size,
                             firstIsBright: !lyrics.isSynced || index == current, sans: true)
                .opacity(!lyrics.isSynced || index == current ? 1 : 0.62)
                .frame(width: width, height: height)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(text))
        .accessibilityAddTraits(index == current ? .isSelected : [])
    }
}
