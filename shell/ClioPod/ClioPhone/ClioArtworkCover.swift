import MusicKit
import SwiftUI

/// A square cover: a real image, MusicKit artwork drawn by the system (library
/// artwork has no downloadable URL), or the seeded stand-in when there is none.
/// 6 pt corners in lists, 12 pt for the large cover.
struct ClioArtworkCover: View {
    var image: ClioImage? = nil
    var artwork: Artwork? = nil
    let seed: String
    var cornerRadius: CGFloat = ClioLayout.coverSmallRadius

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(clioImage: image)
                        .resizable()
                        .scaledToFill()
                } else if let artwork {
                    GeometryReader { geo in
                        ArtworkImage(artwork, width: geo.size.width, height: geo.size.height)
                    }
                } else {
                    ClioCoverView(seed: seed, cornerRadius: 0)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .accessibilityHidden(true)
    }
}
