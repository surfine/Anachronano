import NanoOnWatchCore
import SwiftUI

/// The photos one after another, from the one on screen, over whatever plays. Each
/// drifts a little while it is seen and melts into the next; a tap ends it there.
struct ClioSlideshow: View {
    let library: PlayerPhotoLibrary
    let refs: [PhotoAssetRef]
    let end: (PhotoAssetRef) -> Void
    @State private var plan: SlideshowPlan
    /// The photo seen, and over it for a moment the one that comes.
    @State private var slides: [Slide] = []
    private var shown: Slide? { slides.last }
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Slide: Identifiable {
        let id: Int
        let index: Int
        let image: UIImage
    }

    init(library: PlayerPhotoLibrary, refs: [PhotoAssetRef], start: Int, shuffle: Bool, end: @escaping (PhotoAssetRef) -> Void) {
        self.library = library
        self.refs = refs
        self.end = end
        _plan = State(initialValue: SlideshowPlan(count: refs.count, startAt: start,
                                                  settings: SlideshowSettings(timePerSlide: 5, repeats: true, shuffle: shuffle)))
    }

    var body: some View {
        ZStack {
            Color.black
            ForEach(slides) { slide in
                ClioSlide(image: slide.image, drifts: !reduceMotion, leans: slide.id.isMultiple(of: 2))
                    .transition(.asymmetric(insertion: .opacity, removal: .identity))
            }
        }
        .ignoresSafeArea()
        .contentShape(.rect)
        .onTapGesture { finish() }
        .accessibilityElement()
        .accessibilityLabel(Text(String(localized: "Slideshow")))
        .accessibilityHint(Text(String(localized: "Tap to stop")))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("clio.slideshow")
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .task { await run() }
    }

    private func run() async {
        var count = 0
        while !Task.isCancelled, let index = plan.current, refs.indices.contains(index) {
            // A photo that cannot be read is passed over.
            if let image = await library.fullScreen(refs[index], pixelsPerUnit: Double(displayScale), landscape: false, zoom: 2) {
                withAnimation(.easeInOut(duration: slides.isEmpty ? 0.3 : 1.2)) { slides.append(Slide(id: count, index: index, image: image)) }
                count += 1
                // The one underneath goes when it is covered.
                try? await Task.sleep(for: .seconds(1.3))
                slides.removeFirst(slides.count - 1)
                try? await Task.sleep(for: .seconds(plan.settings.timePerSlide - 1.3))
            } else {
                try? await Task.sleep(for: .milliseconds(200))
            }
            var random = SystemRandomNumberGenerator()
            if plan.advance(using: &random) == nil { break }
        }
    }

    private func finish() {
        let index = shown?.index ?? plan.current ?? 0
        if refs.indices.contains(index) { end(refs[index]) }
    }
}

private struct ClioSlide: View {
    let image: UIImage
    let drifts: Bool
    let leans: Bool
    @State private var arrived = false

    var body: some View {
        Image(uiImage: image)
            .resizable()
            .scaledToFit()
            .scaleEffect(drifts && arrived ? 1.07 : 1)
            .offset(x: drifts && arrived ? (leans ? 8 : -8) : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Black to the edges, so a wide photo covers a tall one.
            .background(.black)
            .onAppear { withAnimation(.linear(duration: 7)) { arrived = true } }
    }
}
