import Foundation

/// ClioPod's own colophon: the last page of every Booklet and a page in
/// Settings › About. Facts only, laid out like a CD booklet's colophon; the
/// form itself credits Tondal.
enum ClioColophon {
    struct Row: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    static let tondal = URL(string: "https://tondal.rcex.live")!

    static var rows: [Row] {
        [
            Row(label: String(localized: "colophon.made.label"),
                value: "SwiftUI, MusicKit, WidgetKit, ShazamKit"),
            Row(label: String(localized: "colophon.type.label"),
                value: String(localized: "colophon.type.value")),
            Row(label: String(localized: "colophon.lyrics.label"),
                value: String(localized: "colophon.lyrics.value")),
            Row(label: String(localized: "colophon.carol.label"),
                value: String(localized: "colophon.carol.value")),
            Row(label: String(localized: "colophon.sources.label"),
                value: String(localized: "colophon.sources.value")),
            Row(label: String(localized: "colophon.without.label"),
                value: String(localized: "colophon.without.value")),
            Row(label: String(localized: "colophon.listen.label"),
                value: String(localized: "colophon.listen.value")),
            Row(label: String(localized: "colophon.dedicated.label"),
                value: String(localized: "colophon.dedicated.value")),
            Row(label: String(localized: "colophon.thanks.label"),
                value: String(localized: "colophon.thanks.value")),
        ]
    }
}
