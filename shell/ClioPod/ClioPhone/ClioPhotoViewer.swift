import NanoOnWatchCore
import SwiftUI

/// A vertical pull belongs to the system's full-screen dismissal. Only
/// explicit controls can change the library or the pending deletion list.
struct ClioPhotoViewer: View {
    let library: PlayerPhotoLibrary
    let refs: [PhotoAssetRef]
    let palette: ClioLightPalette
    let sourceID: String
    let onPage: (PhotoAssetRef) -> Void
    let close: () -> Void
    @State private var current: String
    @State private var motion = ClioMotionState()
    @State private var zoomed = false
    @State private var pinching = false
    @State private var origin: Double?
    @State private var steps: [ClioStep] = []
    @State private var hidden = false
    @State private var naming = false
    @State private var albumName = ""
    @State private var trashDragY: CGFloat = 0
    @State private var trashing = false
    @State private var trashFeedback = 0
    /// When a photo was last set aside: the next one coming up is no page turn.
    @State private var trashedAt = Date.distantPast
    @State private var albumFeedback = 0
    @State private var showHelp = false
    @State private var tutorialStep: Int?
    /// The slideshow is on: in order, or shuffled.
    @State private var slideshow: Bool?
    @AppStorage("clio.photoTriageGuideSeen") private var guideSeen = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var triage: ClioPhotoTriage { .shared }

    init(library: PlayerPhotoLibrary, refs: [PhotoAssetRef], start: PhotoAssetRef,
         palette: ClioLightPalette, sourceID: String,
         onPage: @escaping (PhotoAssetRef) -> Void, close: @escaping () -> Void) {
        self.library = library
        self.refs = refs
        self.palette = palette
        self.sourceID = sourceID
        self.onPage = onPage
        self.close = close
        _current = State(initialValue: start.id)
    }

    private var index: Int? { refs.firstIndex { $0.id == current } }
    private var controlsVisible: Bool { (!hidden && !zoomed) || tutorialStep != nil }
    private var guideActive: Bool { tutorialStep != nil || showHelp }

    var body: some View {
        NavigationStack(path: $steps) {
            GeometryReader { geo in
                let compactHeight = geo.size.height < 500
                ZStack {
                    Color.black.ignoresSafeArea()
                    if let index {
                        let ref = refs[index]
                        deck(index, currentRef: ref)
                            .padding(.top, controlsVisible ? (compactHeight ? 52 : 68) : 0)
                            .padding(.bottom, controlsVisible ? (compactHeight ? 60 : (triage.canOrganize(ref.id) && library.access.canRead ? 116 : 68)) : 0)
                            .ignoresSafeArea(.container, edges: controlsVisible ? [] : .all)
                        if trashDragY < -18 {
                            trashSwipeBadge(progress: min(1, Double(-trashDragY) / 110))
                                .allowsHitTesting(false)
                                .transition(.opacity)
                        }
                        if controlsVisible {
                            VStack(spacing: 0) {
                                header(index, ref)
                                Spacer(minLength: 0)
                                tools(ref, compactHeight: compactHeight)
                            }
                            .transition(.opacity)
                        }
                    }
                    if let step = tutorialStep {
                        tutorialOverlay(step: step, compactHeight: compactHeight)
                            .transition(.opacity)
                    }
                    if showHelp {
                        helpOverlay(compactHeight: compactHeight)
                            .transition(.opacity)
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .clioGrabber(onClose: close)
            .navigationDestination(for: ClioStep.self) { _ in
                ClioMarkedPhotosView(library: library, palette: palette, sourceID: sourceID) { steps = [] }
                    .toolbar(.visible, for: .navigationBar)
            }
        }
        .overlay {
            if let shuffle = slideshow, let index {
                ClioSlideshow(library: library, refs: refs, start: index, shuffle: shuffle) { ref in
                    current = ref.id
                    withAnimation(.easeInOut(duration: 0.3)) { slideshow = nil }
                }
                .transition(.opacity)
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(slideshow != nil || zoomed || pinching || !steps.isEmpty || guideActive || trashing || trashDragY < -4)
        .onAppear {
            if !guideSeen {
                #if DEBUG
                if ClioDebug.isDemo || ClioDebug.photosDemo { return }
                #endif
                tutorialStep = 0
            }
        }
        .onChange(of: current) { _, id in
            if let ref = refs.first(where: { $0.id == id }) { onPage(ref) }
        }
        .onChange(of: refs) { old, new in
            guard !new.isEmpty else { close(); return }
            if index == nil {
                let previous = old.firstIndex { $0.id == current } ?? 0
                current = new[min(previous, new.count - 1)].id
                zoomed = false
            }
        }
        .sensoryFeedback(.selection, trigger: current) { _, _ in trashedAt.timeIntervalSinceNow < -0.6 }
        .sensoryFeedback(.impact(weight: .medium), trigger: trashFeedback)
        .sensoryFeedback(.selection, trigger: albumFeedback)
        .alert(String(localized: "new album"), isPresented: $naming) {
            TextField(String(localized: "Album name"), text: $albumName)
            Button(String(localized: "Cancel"), role: .cancel) { albumName = "" }
            Button(String(localized: "Create")) {
                let name = albumName
                let id = current
                albumName = ""
                Task { _ = await triage.createAlbum(name, with: id) }
            }
            .disabled(albumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func play(shuffle: Bool) {
        withAnimation(.easeInOut(duration: 0.4)) { slideshow = shuffle }
    }

    private func header(_ index: Int, _ ref: PhotoAssetRef) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if let date = ref.created {
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                        .font(ClioType.body17())
                }
                Text(verbatim: "\(index + 1) / \(refs.count)")
                    .font(ClioType.note13()).monospacedDigit().foregroundStyle(.secondary)
                    .accessibilityIdentifier("clio.photoPosition")
            }
            Spacer()
            if !triage.marked.isEmpty {
                ClioGlassCapsuleButton(systemName: "tray", title: String(format: String(localized: "%lld to delete"),
                    triage.marked.count), keepsTitle: true) { steps = [.markedPhotos] }
                    .accessibilityIdentifier("clio.reviewPhotos")
            }
            if refs.count > 1 {
                ClioGlassIconButton(systemName: "play.fill", label: String(localized: "Slideshow")) { play(shuffle: false) }
                    .contextMenu {
                        Button(String(localized: "In Order"), systemImage: "play") { play(shuffle: false) }
                        Button(String(localized: "Shuffle"), systemImage: "shuffle") { play(shuffle: true) }
                    }
                    .accessibilityIdentifier("clio.playSlideshow")
            }
            ClioGlassIconButton(systemName: "questionmark", label: String(localized: "Guide")) {
                withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) {
                    showHelp = true
                }
            }
        }
        .padding(.horizontal, ClioLayout.leading)
        .padding(.top, 20)
    }

    private func tools(_ ref: PhotoAssetRef, compactHeight: Bool = false) -> some View {
        VStack(spacing: compactHeight ? 8 : 12) {
            HStack(spacing: 14) {
                if triage.canOrganize(ref.id), library.access.canRead {
                    let favorite = triage.isFavorite(ref.id, in: library)
                    ClioGlassIconButton(systemName: favorite ? "heart.fill" : "heart",
                                        label: favorite ? String(localized: "Remove from favorites") : String(localized: "Add to favorites")) {
                        triage.toggleFavorite(ref.id, in: library)
                    }
                    .tint(favorite ? .pink : .white)
                }
                if !triage.undoSteps.isEmpty {
                    ClioGlassIconButton(systemName: "arrow.uturn.backward", label: String(localized: "Undo")) {
                        if let id = triage.undo() { current = id }
                    }
                }
                if compactHeight, triage.canOrganize(ref.id), library.access.canRead {
                    albumStrip(ref, padded: false)
                } else {
                    Spacer()
                }
                ClioGlassIconButton(systemName: "trash", label: String(localized: "Mark for deletion")) {
                    commitTrash(ref.id)
                }
                .accessibilityIdentifier("clio.markPhoto")
            }
            .padding(.horizontal, ClioLayout.leading)
            .overlay {
                if tutorialStep == 3 {
                    RoundedRectangle(cornerRadius: 26)
                        .stroke(.white.opacity(0.65), lineWidth: 1.5)
                        .padding(.horizontal, ClioLayout.leading - 6)
                        .padding(.vertical, -4)
                        .allowsHitTesting(false)
                }
            }

            if !compactHeight, triage.canOrganize(ref.id), library.access.canRead {
                albumStrip(ref, padded: true)
                    .overlay {
                        if tutorialStep == 2 {
                            RoundedRectangle(cornerRadius: 20)
                                .stroke(.white.opacity(0.65), lineWidth: 1.5)
                                .padding(.horizontal, ClioLayout.leading - 6)
                                .padding(.vertical, -4)
                                .allowsHitTesting(false)
                        }
                    }
            }
        }
        .frame(maxWidth: compactHeight ? .infinity : 540)
        .padding(.bottom, 8)
    }

    /// One-tap album sort strip (Slidebox-style): user's albums sorted by most
    /// recently used, plus "+ new album" at the start.
    private func albumStrip(_ ref: PhotoAssetRef, padded: Bool = true) -> some View {
        let albums = triage.sortAlbums(in: library)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    naming = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                        Text(String(localized: "new album"))
                            .font(ClioType.note13())
                            .lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .glassEffect(.regular.interactive(), in: .capsule)
                }
                .buttonStyle(ClioPressFade())

                ForEach(albums) { album in
                    let active = triage.contains(ref.id, album: album)
                    Button {
                        triage.toggle(ref.id, album: album)
                        albumFeedback += 1
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: active ? "checkmark" : "folder")
                                .font(.system(size: 12, weight: active ? .bold : .medium))
                            Text(album.title)
                                .font(ClioType.note13(album.title))
                                .lineLimit(1)
                        }
                        .foregroundStyle(active ? .black : .white)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background {
                            if active {
                                Capsule().fill(.white)
                            }
                        }
                        .glassEffect(active ? .clear : .regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(ClioPressFade())
                }
            }
            .padding(.horizontal, padded ? ClioLayout.leading : 4)
        }
        .environment(\.colorScheme, .dark)
    }

    private func trashSwipeBadge(progress: Double) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 8) {
                Image(systemName: "trash.fill")
                    .font(.system(size: 15, weight: .semibold))
                Text(progress >= 0.85 ? String(localized: "Release to trash") : String(localized: "Swipe up to trash"))
                    .font(ClioType.secondary15())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
            .frame(height: 42)
            .background(Capsule().fill(Color.red.opacity(0.35 + 0.45 * progress)))
            .glassEffect(.regular, in: .capsule)
            .scaleEffect(0.92 + 0.08 * progress)
            .opacity(min(1, progress * 1.4))
            .padding(.bottom, 136)
        }
    }

    /// `velocity` is the finger's, upward.
    private func commitTrash(_ id: String, velocity: CGFloat = 0) {
        guard !trashing else { return }
        trashing = true
        trashFeedback += 1
        trashedAt = .now
        if reduceMotion {
            triage.mark(id)
            trashDragY = 0
            trashing = false
            return
        }
        withAnimation(ClioMotion.release(velocity: Double(-velocity), distance: Double(-620 - trashDragY), response: 0.28)) {
            trashDragY = -620
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(220))
            triage.mark(id)
            trashDragY = 0
            trashing = false
        }
    }

    private func deck(_ index: Int, currentRef: PhotoAssetRef) -> some View {
        GeometryReader { geo in
            let width = geo.size.width
            let nearby = refs[max(0, index - 1)...min(refs.count - 1, index + 1)]
            ClioMotionView(motion: motion) { now in
                ZStack {
                    ForEach(nearby) { ref in
                        let delta = (nearby.firstIndex(of: ref) ?? index) - index
                        let isCurrent = delta == 0
                        let liftProgress = isCurrent ? min(1, max(0, -trashDragY / 360)) : 0
                        ClioZoomablePhoto(library: library, ref: ref, onZoom: { zoomed = $0 },
                                          onPinch: { pinching = $0 }, onTap: { point in
                            guard !guideActive else { return }
                            if !zoomed && point.x < width * 0.2 { turn(-1, width: width) }
                            else if !zoomed && point.x > width * 0.8 { turn(1, width: width) }
                            else if !zoomed { hidden.toggle() }
                        })
                        .frame(width: width, height: geo.size.height)
                        .scaleEffect(isCurrent ? (1 - 0.08 * liftProgress) : 1)
                        .opacity(isCurrent ? (1 - 0.35 * liftProgress) : 1)
                        .offset(x: CGFloat(delta) * width + motion.value("pageX", at: now),
                                y: isCurrent ? trashDragY : 0)
                        .allowsHitTesting(isCurrent && !guideActive)
                        .accessibilityHidden(!isCurrent)
                    }
                }
            }
            .clipped()
            .contentShape(.rect)
            .gesture(ClioHorizontalPan(accepts: { _ in !zoomed && !pinching && !guideActive && !trashing }, onChanged: { value in
                guard !pinching, !zoomed, !guideActive, !trashing else { return }
                if origin == nil { origin = motion.grab("pageX") }
                let x = (origin ?? 0) + value.translation.width
                let edge = (x > 0 && index == 0) || (x < 0 && index == refs.count - 1)
                motion.track("pageX", edge ? ClioGesture.rubberBand(x, limit: width) : x)
            }, onEnded: { value in
                origin = nil
                let v = value.velocity.width
                let projected = ClioGesture.project(x: motion.value("pageX"), v: v)
                let step = abs(projected) > width / 2 && value.translation.width != 0 ? (projected < 0 ? 1 : -1) : 0
                turn(step, width: width, velocity: v)
            }))
            .gesture(ClioUpwardPan(accepts: { !zoomed && !pinching && !guideActive && !trashing }, onChanged: { value in
                guard !zoomed, !pinching, !guideActive, !trashing else { return }
                trashDragY = min(0, value.translation.height)
            }, onEnded: { value in
                guard !trashing else { return }
                let projected = ClioGesture.project(x: Double(-trashDragY), v: Double(-value.velocity.height))
                if projected > 130 || -trashDragY > 110 {
                    commitTrash(currentRef.id, velocity: max(0, -value.velocity.height))
                } else {
                    withAnimation(reduceMotion ? ClioMotion.reduced
                                  : ClioMotion.release(velocity: Double(value.velocity.height),
                                                       distance: Double(-trashDragY), response: 0.32)) {
                        trashDragY = 0
                    }
                }
            }))
            .accessibilityElement(children: .contain)
            .accessibilityAdjustableAction { direction in
                turn(direction == .increment ? 1 : -1, width: width)
            }
        }
    }

    // MARK: Walkthrough & Gesture Guide

    private struct TutorialItem {
        let icon: String
        let title: String
        let detail: String
    }

    private var tutorialItems: [TutorialItem] {
        [
            TutorialItem(
                icon: "arrow.left.and.right",
                title: String(localized: "Swipe or tap edges"),
                detail: String(localized: "Swipe left or right to move through photos. Tap either edge to flip faster.")
            ),
            TutorialItem(
                icon: "arrow.up.trash",
                title: String(localized: "Swipe up to trash"),
                detail: String(localized: "Swipe up on any photo to mark it for deletion. Nothing is deleted until you confirm.")
            ),
            TutorialItem(
                icon: "folder.badge.plus",
                title: String(localized: "Tap an album to sort"),
                detail: String(localized: "Tap any album below to sort the photo right away, or tap + to create a new album.")
            ),
            TutorialItem(
                icon: "heart",
                title: String(localized: "Favorite, undo, or zoom"),
                detail: String(localized: "Tap the heart to favorite, undo any step, double-tap to zoom, or pull down to close.")
            ),
        ]
    }

    private func tutorialOverlay(step: Int, compactHeight: Bool = false) -> some View {
        let items = tutorialItems
        let safeStep = min(max(0, step), items.count - 1)
        let item = items[safeStep]
        let isLast = safeStep == items.count - 1

        return ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    advanceTutorial(from: safeStep, total: items.count)
                }

            VStack {
                Spacer()
                VStack(spacing: compactHeight ? 10 : 14) {
                    HStack(spacing: 6) {
                        ForEach(0..<items.count, id: \.self) { i in
                            Circle()
                                .fill(i == safeStep ? Color.white : Color.white.opacity(0.28))
                                .frame(width: 7, height: 7)
                        }
                    }

                    Image(systemName: item.icon)
                        .font(.system(size: compactHeight ? 24 : 28, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.top, 2)

                    Text(item.title)
                        .font(ClioType.row22(item.title))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)

                    Text(item.detail)
                        .font(ClioType.secondary15(item.detail))
                        .foregroundStyle(.white.opacity(0.78))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 12) {
                        Button {
                            finishTutorial()
                        } label: {
                            Text(String(localized: "Skip"))
                                .font(ClioType.secondary15())
                                .foregroundStyle(.white.opacity(0.75))
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                        }
                        .buttonStyle(ClioPressFade())

                        Button {
                            advanceTutorial(from: safeStep, total: items.count)
                        } label: {
                            Text(isLast ? String(localized: "Done") : String(localized: "Next"))
                                .font(ClioType.label(size: 16))
                                .foregroundStyle(.black)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(Capsule().fill(.white))
                        }
                        .buttonStyle(ClioPressFade())
                    }
                    .padding(.top, 4)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, compactHeight ? 16 : 22)
                .frame(maxWidth: compactHeight ? 420 : 360)
                .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.black.opacity(0.62)))
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .padding(.horizontal, ClioLayout.leading)
                .padding(.bottom, compactHeight ? 16 : (safeStep >= 2 ? 128 : 156))
                if compactHeight { Spacer() }
            }
        }
    }

    private func advanceTutorial(from step: Int, total: Int) {
        if step + 1 < total {
            withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) {
                tutorialStep = step + 1
            }
        } else {
            finishTutorial()
        }
    }

    private func finishTutorial() {
        guideSeen = true
        withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) {
            tutorialStep = nil
        }
    }

    private func helpOverlay(compactHeight: Bool = false) -> some View {
        let rows: [(String, String, String)] = [
            ("arrow.left.and.right", String(localized: "Swipe left / right"), String(localized: "Browse photos")),
            ("hand.tap", String(localized: "Tap edges"), String(localized: "Quick flip")),
            ("arrow.up", String(localized: "Swipe up"), String(localized: "Mark for deletion")),
            ("folder", String(localized: "Tap an album"), String(localized: "Sort into album")),
            ("heart", String(localized: "Tap heart"), String(localized: "Favorite")),
            ("plus.magnifyingglass", String(localized: "Double-tap or pinch"), String(localized: "Zoom")),
            ("arrow.down", String(localized: "Pull down"), String(localized: "Close")),
        ]
        return ZStack {
            Color.black.opacity(0.6)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) { showHelp = false }
                }

            ScrollView {
                VStack(spacing: compactHeight ? 12 : 16) {
                    HStack {
                        Text(String(localized: "Photo gestures"))
                            .font(ClioType.row22())
                            .foregroundStyle(.white)
                        Spacer()
                        Button {
                            withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) { showHelp = false }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 32, height: 32)
                                .background(Circle().fill(.white.opacity(0.14)))
                        }
                        .buttonStyle(ClioPressFade())
                        .accessibilityLabel(Text(String(localized: "Close")))
                    }

                    VStack(alignment: .leading, spacing: compactHeight ? 8 : 11) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 12) {
                                Image(systemName: row.0)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.85))
                                    .frame(width: 24, alignment: .center)
                                Text(row.1)
                                    .font(ClioType.secondary15(row.1))
                                    .foregroundStyle(.white)
                                Spacer(minLength: 8)
                                Text(row.2)
                                    .font(ClioType.note13(row.2))
                                    .foregroundStyle(.white.opacity(0.65))
                            }
                        }
                    }

                    Button {
                        withAnimation(reduceMotion ? ClioMotion.reduced : .easeInOut(duration: 0.2)) {
                            showHelp = false
                            tutorialStep = 0
                        }
                    } label: {
                        Text(String(localized: "Start walkthrough"))
                            .font(ClioType.label(size: 15))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(Capsule().fill(.white))
                    }
                    .buttonStyle(ClioPressFade())
                    .padding(.top, 4)
                }
                .padding(compactHeight ? 18 : 24)
                .frame(maxWidth: compactHeight ? 420 : 360)
                .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.black.opacity(0.72)))
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
                .padding(.horizontal, ClioLayout.leading)
                .padding(.vertical, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            .defaultScrollAnchor(.center, for: .alignment)
        }
    }

    private func turn(_ step: Int, width: CGFloat, velocity: Double = 0) {
        guard step != 0, let i = index, refs.indices.contains(i + step), !zoomed, !pinching else {
            motion.animate("pageX", to: 0)
            return
        }
        let x = motion.value("pageX")
        current = refs[i + step].id
        if reduceMotion { motion.set("pageX", 0); return }
        motion.animate("pageX", to: 0, velocity: velocity, from: x + CGFloat(step) * width)
    }
}

/// One page of the viewer. Zoom is 1x to 4x around the pinch or tap point;
/// past about 1.5x it asks the library again for a sharper image. A zoomed
/// photo pans 1:1, coasts when thrown, and gives at its edges before
/// springing back; a pinch past the limits gives too.
struct ClioZoomablePhoto: View {
    let library: PlayerPhotoLibrary
    let ref: PhotoAssetRef
    let onZoom: (Bool) -> Void
    var onPinch: (Bool) -> Void = { _ in }
    var onTap: (CGPoint) -> Void
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var pan = ClioMotionState()
    @State private var panOrigin = CGSize.zero
    @State private var pinchOrigin = CGSize.zero
    @State private var sharp = false
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let maxScale: CGFloat = 4
    private static let tapScale: CGFloat = 2.5

    var body: some View {
        GeometryReader { geo in
            let box = geo.size
            let fitted = fittedSize(in: box)
            ClioMotionView(motion: pan) { now in
                ZStack {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(width: fitted.width, height: fitted.height)
                            .scaleEffect(scale)
                            .offset(x: pan.value("x", at: now), y: pan.value("y", at: now))
                            .accessibilityLabel(Text(String(localized: "photo")))
                    } else {
                        Text(String(localized: "Loading…"))
                            .font(ClioType.secondary15())
                            .clioOnLight(.glow)
                    }
                }
                .frame(width: box.width, height: box.height)
            }
            // A zoomed photo stays inside its page.
            .clipShape(Rectangle().inset(by: scale > 1.01 ? 0 : -4000))
            .contentShape(.rect)
            .onTapGesture(count: 2) { location in
                let center = CGPoint(x: box.width / 2, y: box.height / 2)
                if scale > 1.01 {
                    zoom(to: 1, pan: .zero, fitted: fitted, box: box)
                } else {
                    // Keep the tapped point under the finger.
                    let s = Self.tapScale
                    zoom(to: s, pan: CGSize(width: (center.x - location.x) * (s - 1),
                                            height: (center.y - location.y) * (s - 1)),
                         fitted: fitted, box: box)
                }
            }
            .onTapGesture { point in onTap(point) }
            .simultaneousGesture(MagnifyGesture()
                .onChanged { value in
                    if !pinching {
                        pinching = true
                        onPinch(true)
                        pinchOrigin = CGSize(width: pan.grab("x"), height: pan.grab("y"))
                    }
                    let wanted = baseScale * value.magnification
                    // Past the limits the pinch gives, then holds.
                    let next = wanted > Self.maxScale ? Self.maxScale * (1 + 0.25 * (1 - 1 / (wanted / Self.maxScale)))
                        : wanted < 1 ? 1 - 0.4 * (1 - wanted) : wanted
                    let center = CGPoint(x: box.width / 2, y: box.height / 2)
                    let anchor = CGPoint(x: value.startLocation.x - center.x, y: value.startLocation.y - center.y)
                    // Zoom about the pinch point: the content under it stays put.
                    let ratio = next / max(baseScale, 0.01)
                    pan.track("x", anchor.x - (anchor.x - pinchOrigin.width) * ratio)
                    pan.track("y", anchor.y - (anchor.y - pinchOrigin.height) * ratio)
                    scale = next
                }
                .onEnded { _ in
                    pinching = false
                    onPinch(false)
                    let s = min(Self.maxScale, max(1, scale))
                    let p = CGSize(width: pan.value("x"), height: pan.value("y"))
                    zoom(to: s < 1.01 ? 1 : s, pan: s < 1.01 ? .zero : p, fitted: fitted, box: box)
                })
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if !panning {
                        panning = true
                        panOrigin = CGSize(width: pan.grab("x"), height: pan.grab("y"))
                    }
                    let limit = limits(fitted: fitted, box: box, scale: scale)
                    pan.track("x", giving(panOrigin.width + value.translation.width, within: limit.width, room: box.width))
                    pan.track("y", giving(panOrigin.height + value.translation.height, within: limit.height, room: box.height))
                }
                .onEnded { value in
                    panning = false
                    // Coast where the throw points, stopping at the edges.
                    let limit = limits(fitted: fitted, box: box, scale: scale)
                    let x = pan.value("x"), y = pan.value("y")
                    let tx = clamp(ClioGesture.project(x: x, v: value.velocity.width), limit.width)
                    let ty = clamp(ClioGesture.project(x: y, v: value.velocity.height), limit.height)
                    pan.animate("x", to: tx, velocity: value.velocity.width, spring: ClioSpring(response: 0.55))
                    pan.animate("y", to: ty, velocity: value.velocity.height, spring: ClioSpring(response: 0.55))
                },
                     including: scale > 1.01 ? .all : .subviews)
            .task(id: box.width) {
                guard box.width > 0 else { return }
                image = await library.fullScreen(ref, pixelsPerUnit: Double(displayScale),
                                                 landscape: false, zoom: zoom(for: box))
            }
            .task(id: sharp) {
                guard sharp, box.width > 0 else { return }
                if let better = await library.fullScreen(ref, pixelsPerUnit: Double(displayScale), landscape: false,
                                                         zoom: zoom(for: box) * Self.maxScale) {
                    image = better
                }
            }
            .accessibilityZoomAction { action in
                switch action.direction {
                case .zoomIn: zoom(to: min(Self.maxScale, scale * 1.5), pan: currentPan, fitted: fitted, box: box)
                case .zoomOut:
                    let s = scale / 1.5
                    zoom(to: s < 1.01 ? 1 : s, pan: s < 1.01 ? .zero : currentPan, fitted: fitted, box: box)
                }
            }
        }
        .onChange(of: scale > 1.01) { _, isZoomed in onZoom(isZoomed) }
        .onDisappear {
            scale = 1; baseScale = 1
            pan.set("x", 0); pan.set("y", 0)
        }
    }

    @State private var pinching = false
    @State private var panning = false
    private var currentPan: CGSize { CGSize(width: pan.value("x"), height: pan.value("y")) }

    /// Scale and pan together, on one spring, from wherever they are.
    private func zoom(to target: CGFloat, pan wanted: CGSize, fitted: CGSize, box: CGSize) {
        let limit = limits(fitted: fitted, box: box, scale: target)
        let p = CGSize(width: clamp(wanted.width, limit.width), height: clamp(wanted.height, limit.height))
        let spring = reduceMotion ? ClioSpring(response: 0.2) : ClioSpring(response: 0.38)
        withAnimation(reduceMotion ? ClioMotion.reduced : .spring(response: 0.38, dampingFraction: 1)) {
            scale = target
        }
        baseScale = target
        pan.animate("x", to: p.width, spring: spring)
        pan.animate("y", to: p.height, spring: spring)
        if target > 1.5 { sharp = true }
    }

    /// The shared sizing is in 240-unit canvas widths: scale it to this screen.
    private func zoom(for box: CGSize) -> Double {
        max(1, Double(box.width) / PlayerPhoneCanvas.canvasWidth)
    }

    private func fittedSize(in box: CGSize) -> CGSize {
        let w = CGFloat(max(1, ref.pixelWidth)), h = CGFloat(max(1, ref.pixelHeight))
        let s = min(box.width / w, box.height / h)
        return CGSize(width: w * s, height: h * s)
    }

    /// How far a photo zoomed to `scale` can move each way before its edge
    /// leaves the screen edge.
    private func limits(fitted: CGSize, box: CGSize, scale: CGFloat) -> CGSize {
        CGSize(width: max(0, (fitted.width * scale - box.width) / 2),
               height: max(0, (fitted.height * scale - box.height) / 2))
    }

    private func clamp(_ v: Double, _ limit: Double) -> Double { min(limit, max(-limit, v)) }

    /// Free within the limit, rubber band past it.
    private func giving(_ v: Double, within limit: Double, room: Double) -> Double {
        let held = clamp(v, limit)
        return held + ClioGesture.rubberBand(v - held, limit: room)
    }
}
