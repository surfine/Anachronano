#if !os(iOS)
import NanoOnWatchCore
import SwiftUI

/// Voice memos on the Mac and Apple TV: recording and the transcripts stay on
/// the iPhone, so the page is the shared page's empty state: the mist light,
/// the same title and `No memos yet`.
struct ClioMemosEmptyView: View {
    var body: some View {
        ZStack {
            ClioLight(palette: ClioLightName.mist.palette, sourceID: ClioLightName.mist.rawValue)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClioScreenTitle(title: String(localized: "memos"))
                        .padding(.top, ClioLayout.titleBelowBar)
                        .padding(.bottom, ClioLayout.titleGap)
                    Text(String(localized: "No memos yet"))
                        .font(ClioType.body17())
                        .clioOnLight(.glow)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, ClioLayout.leading)
                .padding(.bottom, ClioLayout.sectionGap)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clioReadableMeasure()
            }
            .scrollIndicators(.hidden)
            .clioPageBar(title: String(localized: "memos"))
        }
    }
}
#endif
