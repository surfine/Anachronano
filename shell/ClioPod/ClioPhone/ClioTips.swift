import SwiftUI
import TipKit

// Tips teach the gestures that have no button: touching and holding the
// title, a lyric line or a QuickPlay cover. They never advertise. At most one
// a week, one at a time, and each is gone for good once its gesture is used.
// None sits on the mini player or the grabber (review 2026-12-20).

/// Now Playing: touch and hold the title to pass the song.
struct ClioPassTitleTip: Tip {
    var title: Text { Text(String(localized: "Pass this song")) }
    var message: Text? { Text(String(localized: "Touch and hold the title to send this song as a card.")) }
    var image: Image? { Image(systemName: "hand.point.up.left") }
    var options: [any TipOption] { [Tips.MaxDisplayCount(1)] }
}

/// Lyrics: tap a line to play from it, touch and hold to pass it.
struct ClioLyricLineTip: Tip {
    var title: Text { Text(String(localized: "Play from a line")) }
    var message: Text? { Text(String(localized: "Tap a line to play from there. Touch and hold it to pass the line.")) }
    var image: Image? { Image(systemName: "text.quote") }
    var options: [any TipOption] { [Tips.MaxDisplayCount(1)] }
}

/// Home: covers in QuickPlay can be pinned; the row folds away.
struct ClioQuickplayTip: Tip {
    var title: Text { Text(String(localized: "Keep it on Home")) }
    var message: Text? { Text(String(localized: "Touch and hold a cover to pin it. Pull the row down to fold it.")) }
    var image: Image? { Image(systemName: "pin") }
    var options: [any TipOption] { [Tips.MaxDisplayCount(1)] }
}

/// ClioPod's tip: a step smaller than the system's and narrower than the
/// screen, so a popover keeps the page margin on both sides (F1, 2026-12-21).
struct ClioTipStyle: TipViewStyle {
    /// The widest a tip's content gets: centred on a full-width anchor, the
    /// popover (content plus padding) then leaves at least 20 pt on each side
    /// of a 402 pt phone.
    static let maxWidth: CGFloat = 330

    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if let image = configuration.image {
                image
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                if let title = configuration.title {
                    title.font(.subheadline.weight(.semibold))
                }
                if let message = configuration.message {
                    message
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                configuration.tip.invalidate(reason: .tipClosed)
            } label: {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -14)
            .padding(.trailing, -12)
            .accessibilityLabel(Text(String(localized: "Close")))
        }
        .frame(maxWidth: Self.maxWidth, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
enum ClioTips {
    /// Now Playing's two tips, in order: the title first, then the lyrics.
    static let nowPlaying = TipGroup(.ordered) {
        ClioPassTitleTip()
        ClioLyricLineTip()
    }

    static func configure() {
        #if DEBUG
        // -clioResetTips YES: start over and show every tip now (screenshots).
        if ClioDebug.resetTips {
            try? Tips.resetDatastore()
            Tips.showAllTipsForTesting()
        } else if ClioDebug.isDemo {
            // Demo runs make store screenshots: no tips in them.
            Tips.hideAllTipsForTesting()
        }
        #endif
        // Screenshot runs show the next tip at once instead of a week later.
        try? Tips.configure(ClioDebug.resetTips ? [] : [.displayFrequency(.weekly)])
        #if DEBUG
        if ClioDebug.skipsTitleTip { ClioPassTitleTip().invalidate(reason: .actionPerformed) }
        #endif
    }
}
