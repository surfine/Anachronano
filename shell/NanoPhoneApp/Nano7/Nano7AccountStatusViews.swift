import NanoOnWatchCore
import SwiftUI

/// The one-line nano-style hint at the bottom of the Music screen (the same
/// look as the imported-songs hint, Nano7MusicApp).
struct Nano7MusicHint: View {
    let text: String

    var body: some View {
        Text(text)
            .nano7Text(bold: false, size: 14, color: .white, shadow: Color(white: 0, opacity: 0.5))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .padding(.horizontal, 8)
            .frame(width: 224, height: 30)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .circular)
                    .fill(Color(red: 72 / 255, green: 85 / 255, blue: 117 / 255).opacity(0.95))
            )
            .accessibilityLabel(text)
    }
}

/// The full-screen nano 7 style prompt for the states that stop playback:
/// subscription expired and no music access (ticket H). Layout is the existing
/// Genius/message screen (Nano7MessageScreen, inferred: no capture of these
/// states exists for a nano 7 with Apple Music).
struct Nano7AccountStateScreen: View {
    let state: MusicAccountState

    private static var zh: Bool { Nano7Assets.shared.language == "zh_TW" }

    var body: some View {
        switch state {
        case .subscriptionExpired:
            Nano7MessageScreen(icon: 1186, title: Self.zh ? "Apple Music 訂閱已過期" : "Apple Music Subscription Expired",
                               message: Self.zh ? "請在「設定」>「Apple Music」續訂後再播放。"
                                                : "Renew in Settings > Apple Music to play.")
        case .noAccess:
            Nano7MessageScreen(icon: 1186, title: Self.zh ? "無法取用 Apple Music" : "Cannot Access Apple Music",
                               message: AppText.musicNoAccessMessage())
        case .normal, .cloudOnly, .offline:
            EmptyView()
        }
    }
}
