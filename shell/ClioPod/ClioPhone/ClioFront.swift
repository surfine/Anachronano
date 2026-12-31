import NanoOnWatchCore
import SwiftUI

/// What stands in front of the pages: a photo, a video, the file picker, the
/// line being written for a moment, the form for a new station. The root
/// presents it, with an album's booklet and a work's other recordings, which
/// the library's trail names. Turning the iPhone or folding a Duo replaces the
/// pages, and whatever a page presents itself closes with it.
@MainActor @Observable
final class ClioFront {
    /// The photo the viewer opened on.
    var photo: PhotoAssetRef?
    var showsVideo = false
    var picksFiles = false
    /// The moment being written about, and the line so far.
    var moment: ClioMoment?
    var line = ""
    #if os(iOS)
    /// Songs going into a playlist, or a playlist being edited.
    var playlist: ClioPlaylistTask?
    #endif
    /// A playlist ClioPod may not change, offered as a copy.
    struct Copy { let playlist: MusicEntry, songs: [MusicEntry] }
    var copies: Copy?
}

/// What a reader typed or picked on a page and has not used yet. It outlives
/// the page, which is built anew when the iPhone is turned, and is forgotten
/// when the reader goes to another word (`ClioRuntime.navigationPath`).
@MainActor @Observable
final class ClioDrafts {
    var timerMinutes = 5
    var timerLabel = ""
    var podcastTerm = ""
    var addsStation = false
    var stationLink = ""
    var stationName = ""
    /// The outcome line over Radio's bottom bar (`ClioRuntime.radioSays`).
    var radioLine: String?
    var showsAllTags = false
    /// The album lit in the photo page's row of albums, and the photo last
    /// looked at: the viewer shrinks into its tile, and the page keeps its light.
    var photoMenu = 0
    var lastPhoto: PhotoAssetRef?
}

#if os(iOS)
/// Presents `ClioFront`. It hangs on the root, which stays when the pages
/// change.
struct ClioFrontHost: View {
    let runtime: ClioRuntime
    /// Where a photo's tile and its full screen meet.
    let namespace: Namespace.ID

    var body: some View {
        @Bindable var front = runtime.front
        @Bindable var trail = runtime.libraryTrail
        @Bindable var drafts = runtime.drafts
        let last = runtime.drafts.lastPhoto
        Color.clear
            // The form for a new station points at Radio's add button, always in
            // the window's top corner. Hung on the button itself it ends the
            // app when the iPhone is turned: the new button is not in the
            // window yet, and a bar button does not tell where it is.
            .overlay(alignment: .topTrailing) {
                Color.clear
                    .frame(width: 44, height: 44)
                    .popover(isPresented: $drafts.addsStation, arrowEdge: .top) {
                        ClioAddStationView(runtime: runtime)
                            .presentationCompactAdaptation(.popover)
                    }
                    .padding(.trailing, 17)
            }
            .fullScreenCover(item: $front.photo, onDismiss: { ClioPhotoTriage.shared.endSession() }) { start in
                ClioOpenPhoto(runtime: runtime, start: start)
                    .navigationTransition(.zoom(sourceID: last?.id ?? start.id, in: namespace))
            }
            .fullScreenCover(isPresented: $front.showsVideo, onDismiss: { runtime.playback.stopVideoPlayback() }) {
                ClioVideoPlayerView(runtime: runtime) { front.showsVideo = false }
            }
            #if !PUBLIC_EDITION
            .sheet(isPresented: $trail.showBooklet) {
                if let drill = trail.drill { ClioAlbumBooklet(drill: drill, runtime: runtime) }
            }
            #endif
            .sheet(item: $trail.workPage) { page in
                ClioWorkView(work: page.work, excludingAlbum: page.album, runtime: runtime,
                             palette: trail.lightPalette)
            }
            .fileImporter(isPresented: $front.picksFiles,
                          allowedContentTypes: [.image, .movie, .audio, .xml, .data],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result {
                    Task { await runtime.importFiles(urls) }
                }
            }
            #if !PUBLIC_EDITION
            .alert(String(localized: "Write a Line"),
                   isPresented: Binding(get: { front.moment != nil }, set: { if !$0 { front.moment = nil } }),
                   presenting: front.moment) { moment in
                TextField(String(localized: "What this moment was"), text: $front.line)
                Button(String(localized: "Save")) { ClioMoments.shared.setSentence(front.line, for: moment) }
                Button(String(localized: "Cancel"), role: .cancel) {}
            } message: { moment in
                Text(ClioMomentText.name(moment))
            }
            #endif
    }
}

#endif

/// The photo viewer over the photos the page shows, in the page's light.
#if os(iOS)
private struct ClioOpenPhoto: View {
    let runtime: ClioRuntime
    let start: PhotoAssetRef

    var body: some View {
        let light = ClioPhotoTriage.shared.pageLight
        ClioPhotoViewer(library: runtime.photos, refs: runtime.shownPhotos, start: start,
                        palette: light.palette, sourceID: light.sourceID,
                        onPage: { runtime.drafts.lastPhoto = $0 }, close: { runtime.front.photo = nil })
    }
}

#endif

extension ClioRuntime {
    /// The photos the page shows, in order; the viewer pages through the same
    /// list. Photos marked for deletion wait in "to delete" instead.
    var shownPhotos: [PhotoAssetRef] {
        let rows = photos.menu
        return ClioPhotoTriage.shared.unmarked(
            rows.indices.contains(drafts.photoMenu) ? photos.photos(in: rows[drafts.photoMenu]) : photos.allPhotos)
    }
}
