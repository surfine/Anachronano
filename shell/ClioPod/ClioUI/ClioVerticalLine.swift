import NanoOnWatchCore
import SwiftUI

// The parts every surface outside the app is made of (12-22 design): the line
// of words, the hairline of the song's progress, and the seal. All of it is
// live text and system progress views, so widgets can draw it.

/// Turns a view a quarter clockwise and gives it the room it then takes.
struct ClioQuarterTurn: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let size = view.sizeThatFits(ProposedViewSize(width: proposal.height, height: proposal.width))
        return CGSize(width: size.height, height: size.width)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center,
                              proposal: ProposedViewSize(width: bounds.height, height: bounds.width))
    }
}

/// Lines of text in vertical columns, right to left: the line being sung
/// bright, the ones after it dimmer, as many as the width holds. Latin words
/// lie on their side.
struct ClioVerticalPage: View {
    let lines: [String]
    var size: CGFloat
    /// The first line is the one sung now; false before the singing starts.
    var firstIsBright = true
    var alignment: Alignment = .topTrailing
    /// Ming is for words taken out of the song (widgets, the booklet). The
    /// lyrics page in the app keeps the face of the rest of the app.
    var sans = false
    /// The most columns a line takes, if its words allow it: more of them are
    /// hard to follow for eyes used to level text (2026-12-24).
    var most: Int?
    /// The columns come in one after the other, from the right, as they are read.
    var sweeps = false

    private func face(_ bright: Bool) -> Font {
        sans ? .system(size: size, weight: bright ? .semibold : .regular)
            : ClioType.ming(size: size, bold: bright, for: lines.joined())
    }

    static let rowStep: CGFloat = 1.12
    static let columnGap: CGFloat = 0.42
    static let lineGap: CGFloat = 0.9

    struct Column: Identifiable {
        var id: Int
        var line: Int
        var glyphs: [VerticalColumns.Glyph]
        /// Space between this column and the one to its right.
        var gap: CGFloat
    }

    static func rows(height: CGFloat, size: CGFloat) -> Int {
        guard size > 0 else { return 1 }
        return max(1, Int((height + size * (rowStep - 1)) / (size * rowStep)))
    }

    /// The columns that fit. A later line is only shown whole.
    static func columns(_ lines: [String], in box: CGSize, size: CGFloat, most: Int? = nil) -> [Column] {
        var out: [Column] = []
        var used: CGFloat = 0
        for (index, line) in lines.enumerated() {
            let set = VerticalColumns.columns(line, rows: rows(height: box.height, size: size), most: most)
            var added: [Column] = []
            var width = used
            for (n, glyphs) in set.enumerated() {
                let gap = out.isEmpty && added.isEmpty ? 0 : size * (n == 0 ? lineGap : columnGap)
                guard width + gap + size <= box.width + 0.5 else {
                    if index == 0 { break }
                    return out
                }
                width += gap + size
                added.append(Column(id: out.count + added.count, line: index, glyphs: glyphs, gap: gap))
            }
            out += added
            used = width
        }
        return out
    }

    /// One Latin word, longer than a column is tall.
    private static func isTooLong(_ glyphs: [VerticalColumns.Glyph], rows: Int) -> Bool {
        glyphs.count == 1 && glyphs[0].rows > Double(rows) + 0.001
    }

    /// Smaller than this, one more column reads better than smaller words.
    static let readable: CGFloat = 14

    /// The largest size at which the whole line fits the box. A line set
    /// large must still read as a line: `leastRows` characters to a column,
    /// or all of a shorter phrase. With `most`, that many columns, or a few
    /// more for a very long line; and no word cut in two, when a size not
    /// much smaller allows it.
    static func size(for line: String, in box: CGSize, largest: CGFloat, smallest: CGFloat,
                     leastRows: Int = 1, most: Int? = nil) -> CGFloat {
        let phrases = VerticalColumns.phrases(line)
        let longest = phrases.map { $0.reduce(0) { $0 + $1.rows } }.max() ?? 0
        // Latin letters are narrow: two short words need a row more.
        let latin = phrases.contains { $0.contains { $0.rows > 1 } }
        let least = min(latin && leastRows > 1 ? leastRows + 1 : leastRows, Int(longest.rounded(.up)))

        func best(columns: Int?, from floor: CGFloat) -> CGFloat? {
            var fits: CGFloat?
            var size = largest
            while size >= floor {
                defer { size -= 1 }
                let rows = rows(height: box.height, size: size)
                let set = VerticalColumns.columns(line, rows: rows, most: most)
                let width = CGFloat(set.count) * size + CGFloat(max(0, set.count - 1)) * size * columnGap
                guard rows >= least, width <= box.width, set.count <= columns ?? .max,
                      !set.contains(where: { isTooLong($0, rows: rows) }) else { continue }
                if most == nil || !VerticalColumns.breaksWords(line, rows: rows) { return size }
                fits = fits ?? size
                if size < fits! * 0.6 { break }
            }
            return fits
        }
        if let most {
            for columns in most...(most + 2) {
                if let size = best(columns: columns, from: max(smallest, readable)) { return size }
            }
        }
        return best(columns: nil, from: smallest) ?? smallest
    }

    var body: some View {
        GeometryReader { geo in
            let columns = Self.columns(lines, in: geo.size, size: size, most: most)
            let rows = Self.rows(height: geo.size.height, size: size)
            HStack(alignment: .top, spacing: 0) {
                ForEach(columns.reversed()) { column in
                    let bright = column.line == 0 && firstIsBright
                    VStack(spacing: size * (Self.rowStep - 1)) {
                        ForEach(Array(Self.runs(column.glyphs).enumerated()), id: \.offset) { _, run in
                            runView(run, bright: bright, squeezed: Self.isTooLong(column.glyphs, rows: rows))
                        }
                    }
                    .frame(width: size)
                    .clioOnLight(bright ? .focus : .secondary)
                    .padding(.trailing, column.gap)
                    .id(sweeps ? "\(lines.first ?? "") \(column.id)" : "\(column.id)")
                    .transition(sweeps ? Self.sweep(column.id, from: size) : .identity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: alignment)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(lines.first ?? ""))
    }

    /// Column `n`, counted from the right, comes in after the ones before it.
    private static func sweep(_ n: Int, from distance: CGFloat) -> AnyTransition {
        .asymmetric(insertion: .opacity.combined(with: .offset(x: distance * 0.7))
                        .animation(.smooth(duration: 0.45).delay(0.1 + Double(n) * 0.09)),
                    removal: .opacity.animation(.smooth(duration: 0.2)))
    }

    /// Upright characters next to each other, set as one text: a widget draws
    /// every line of a song ahead of time, and a view per character is slow.
    private static func runs(_ glyphs: [VerticalColumns.Glyph]) -> [VerticalColumns.Glyph] {
        var out: [VerticalColumns.Glyph] = []
        for glyph in glyphs {
            if case let .upright(s) = glyph, case let .upright(last)? = out.last {
                out[out.count - 1] = .upright(last + "\n" + s)
            } else {
                out.append(glyph)
            }
        }
        return out
    }

    @ViewBuilder
    private func runView(_ run: VerticalColumns.Glyph, bright: Bool, squeezed: Bool) -> some View {
        switch run {
        case .pause:
            Color.clear.frame(width: size, height: size * 0.5)
        case let .upright(s):
            let rows = CGFloat(s.count { $0 == "\n" } + 1)
            Text(verbatim: s)
                .font(face(bright))
                .lineHeight(.exact(points: size * Self.rowStep))
                .multilineTextAlignment(.center)
                .fixedSize()
                .frame(width: size, height: size * (rows * Self.rowStep - (Self.rowStep - 1)))
        case let .turned(s):
            ClioQuarterTurn {
                Text(verbatim: s)
                    .font(VerticalColumns.isCJK(s.first ?? " ")
                          ? face(bright)
                          : .system(size: size * 0.92, weight: bright ? .semibold : .regular,
                                    design: sans ? .default : .serif))
                    .lineLimit(1)
                    .minimumScaleFactor(squeezed ? 0.4 : 1)
                    .fixedSize(horizontal: !squeezed, vertical: true)
                    .rotationEffect(.degrees(90))
            }
        }
    }
}

/// Where the song is, as a hairline. The system moves it by itself while the
/// song plays; a classical work has one segment per movement; live radio has
/// no length and shows a dot.
struct ClioProgressLine: View {
    var axis: Axis = .vertical
    var start: Date?
    var elapsed: TimeInterval = 0
    var duration: TimeInterval?
    var segments: (count: Int, playing: Int)?
    var thickness: CGFloat = 2

    var body: some View {
        Group {
            if let duration, duration > 0 {
                if let segments {
                    if axis == .vertical {
                        VStack(spacing: 3) { parts(segments, duration) }
                    } else {
                        HStack(spacing: 3) { parts(segments, duration) }
                    }
                } else {
                    live(duration)
                }
            } else {
                Circle().fill(.white).frame(width: thickness * 2.5, height: thickness * 2.5)
                    .frame(maxWidth: axis == .horizontal ? .infinity : nil,
                           maxHeight: axis == .vertical ? .infinity : nil,
                           alignment: axis == .vertical ? .top : .leading)
            }
        }
        #if canImport(WidgetKit)
        .widgetAccentable()
        #endif
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func parts(_ segments: (count: Int, playing: Int), _ duration: TimeInterval) -> some View {
        ForEach(0..<segments.count, id: \.self) { i in
            if i == segments.playing {
                live(duration)
            } else {
                still(i < segments.playing ? 1 : 0)
            }
        }
    }

    private func still(_ fraction: CGFloat) -> some View {
        Capsule().fill(.white.opacity(fraction >= 1 ? 1 : 0.3))
            .frame(width: axis == .vertical ? thickness : nil, height: axis == .horizontal ? thickness : nil)
    }

    @ViewBuilder
    private func live(_ duration: TimeInterval) -> some View {
        if let start {
            // The system bar's own track is too faint to read as a line.
            Group {
                if axis == .vertical {
                    ClioQuarterTurn { bar(start, duration).rotationEffect(.degrees(90)) }
                        .frame(width: thickness)
                } else {
                    bar(start, duration)
                }
            }
            .background { still(0) }
        } else {
            let fraction = min(1, max(0, elapsed / duration))
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    Capsule().fill(.white.opacity(0.3))
                    Capsule().fill(.white)
                        .frame(width: axis == .horizontal ? max(thickness, geo.size.width * fraction) : nil,
                               height: axis == .vertical ? max(thickness, geo.size.height * fraction) : nil)
                }
            }
            .frame(width: axis == .vertical ? thickness : nil, height: axis == .horizontal ? thickness : nil)
        }
    }

    /// The system's own bar, the only one that runs without a timeline.
    private func bar(_ start: Date, _ duration: TimeInterval) -> some View {
        ProgressView(timerInterval: start...start.addingTimeInterval(duration), countsDown: false) {
            EmptyView()
        } currentValueLabel: {
            EmptyView()
        }
        .progressViewStyle(.linear)
        .tint(.white)
        .labelsHidden()
        .scaleEffect(x: 1, y: thickness / 4)
        .frame(height: thickness)
    }
}

/// The seal: one character that stands for the song where a cover won't fit.
/// The title's first character, or the composer's surname for classical music.
enum ClioSeal {
    static func character(title: String, composer: String? = nil) -> String {
        if let composer = composer?.trimmingCharacters(in: .whitespaces), !composer.isEmpty {
            let parts = composer.split { $0 == " " || $0 == "・" || $0 == "·" || $0 == "‧" || $0 == "．" }
            if let name = parts.last?.first(where: { $0.isLetter }) { return String(name).uppercased() }
        }
        return title.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "c"
    }

    static func font(_ character: String, size: CGFloat) -> Font {
        ClioType.containsCJK(character) ? ClioType.ming(size: size, bold: true)
            : .system(size: size, weight: .semibold, design: .serif)
    }
}

extension ClioType {
    /// The booklet's Ming face at a fixed size, for words fitted to a box; the
    /// system serif where it is not bundled (the watch).
    static func ming(size: CGFloat, bold: Bool = false) -> Font {
        #if NANO_WIDGET_EXTENSION && os(iOS)
        return .system(size: size, weight: bold ? .semibold : .regular, design: .serif)
        #else
        registerFonts()
        guard mingAvailable else { return .system(size: size, weight: bold ? .semibold : .regular, design: .serif) }
        return .custom((bold ? Weight.medium : .regular).mingPostScript, fixedSize: size)
        #endif
    }

    /// The same for `text`. A character the fonts on the device lack would stand
    /// out in another face: the whole of the text takes the system's then, until
    /// the full fonts are here.
    static func ming(size: CGFloat, bold: Bool = false, for text: String) -> Font {
        if !ClioFontRegistration.fullBookletFontsActive, !ClioFontRegistration.missingCharacters(in: text).isEmpty {
            return .system(size: size, weight: bold ? .semibold : .regular)
        }
        return ming(size: size, bold: bold)
    }
}
