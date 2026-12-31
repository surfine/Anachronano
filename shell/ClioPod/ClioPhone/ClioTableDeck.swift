import NanoOnWatchCore
import SwiftUI

/// The flat half of an iPhone Duo standing on a table, in reach of the hand:
/// the song and all its controls, or QuickPlay when nothing plays. Now Playing
/// lays the same half under its words, so nothing here moves when it opens.
struct ClioTableDeck: View {
    let runtime: ClioRuntime
    let table: ClioSpread.Table
    let namespace: Namespace.ID

    var body: some View {
        Group {
            if runtime.playback.nowPlaying != nil, runtime.playback.source != .video {
                ClioNowPlayingView(runtime: runtime, deck: namespace)
            } else {
                #if PUBLIC_EDITION
                Color.clear
                #else
                quickplay
                #endif
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: table.height)
        .padding(.top, table.fold)
    }

    private var quickplay: some View {
        GeometryReader { geo in
            let side = ClioQuickplayRow.tileSide
            let tiles = max(4, Int((geo.size.width - 2 * ClioLayout.leading + 10) / (side + 10)))
            ClioQuickplayGrid(runtime: runtime)
                .environment(\.clioSlot, ClioSpreadSlot(depth: 0, isLeading: true, short: false, rowHeight: 0,
                                                        tileColumns: tiles))
                .padding(.horizontal, ClioLayout.leading)
                .padding(.top, ClioLayout.sectionGap)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
