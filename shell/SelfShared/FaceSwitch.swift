import NanoOnWatchCore
import Observation
import SwiftUI
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

/// Changes the face. The app says what is in the way, where the new face opens and
/// how the other device hears of it; the choice, the fade and the order of things
/// are the same on iPhone and Apple Watch.
@MainActor
@Observable
final class FaceSwitch {
    static let shared = FaceSwitch()

    /// Where the new face opens.
    enum Landing {
        case samePage, settings
        #if os(iOS)
        case home
        /// Every face stays where it was: the way back out of the emulator.
        case keep
        #endif
    }

    /// The face on screen.
    private(set) var face: AppFace
    /// Black over the screen while the faces change; no touches meanwhile.
    private(set) var isCovered = false
    /// Why the face did not change, in an alert.
    var refusal: String?
    /// Android-developer-mode style countdown toast while tapping Version.
    private(set) var hint: String?

    /// The last choice, here or on the other device. It differs from `face` while
    /// something is in the way.
    @ObservationIgnored private var choice: FaceChoice
    /// Nil when the face can change now, else the reason it cannot.
    @ObservationIgnored var blocker: () -> String? = { nil }
    /// Puts the new face on the page that matches the one on screen.
    @ObservationIgnored var land: (AppFace, Landing) -> Void = { _, _ in }
    @ObservationIgnored var tellOther: (Data) -> Void = { _ in }
    @ObservationIgnored private(set) var isChanging = false
    @ObservationIgnored private var versionTaps: [Date] = []
    @ObservationIgnored private var hintTask: Task<Void, Never>?

    static let fadeOut = 0.2, fadeIn = 0.25
    static let dissolve = 0.28

    private init() {
        choice = .load()
        #if DEBUG
        // `-selfFace nano|nano6|clio`: start in that face.
        if let name = UserDefaults.standard.string(forKey: "selfFace"), let face = AppFace(rawValue: name) {
            // Dated now, so what the other device sent earlier does not undo it.
            choice = FaceChoice(face: face.supported, changedAt: .now)
        }
        #endif
        face = choice.face
    }

    /// Chosen on this device: the Appearance page, five taps on Version, or the
    /// system action. False when something is in the way (`refusal` says what).
    @discardableResult
    func change(to new: AppFace, landing: Landing = .samePage) -> Bool {
        let new = new.supported
        if new == face, choice.face == new { return true }
        if let reason = blocker() {
            refusal = reason
            return false
        }
        choice = FaceChoice(face: new, changedAt: Date())
        choice.save()
        if let payload = choice.payload { tellOther(payload) }
        apply(landing)
        return true
    }

    #if os(iOS)
    /// At launch, before anything is drawn: the face the app closed for.
    func start(in new: AppFace) {
        choice = FaceChoice(face: new, changedAt: Date())
        choice.save()
        face = new
    }
    #endif

    /// The other device changed.
    func receive(_ data: Data) {
        guard let new = FaceChoice.decode(data), new.changedAt > choice.changedAt else { return }
        choice = new
        choice.save()
        applyPending()
    }

    /// A change that waited (a recording, a locked screen) happens when its reason
    /// is gone.
    func applyPending() {
        guard choice.face != face, blocker() == nil else { return }
        apply(.samePage)
    }

    /// The other app was opened: it hears of the last choice again, in case the
    /// message was lost. The older one is ignored there.
    func tellAgain() {
        guard choice.changedAt > .distantPast, let payload = choice.payload else { return }
        tellOther(payload)
    }

    /// Settings › About › Version, tapped five times within three seconds
    /// (Android Developer Mode style progressive countdown + haptics).
    func versionTapped() {
        let now = Date()
        versionTaps = versionTaps.filter { now.timeIntervalSince($0) < 3 } + [now]
        let needed = 5
        let remaining = needed - versionTaps.count
        if remaining > 0 {
            hapticTick(success: false)
            if versionTaps.count >= 2 {
                let target = face.other.name
                let key = remaining == 1 ? "Tap %lld more time to switch to %@" : "Tap %lld more times to switch to %@"
                let text = String(format: String(localized: String.LocalizationValue(key)), remaining, target)
                showHint(text)
            }
            return
        }
        versionTaps = []
        hintTask?.cancel()
        hint = nil
        hapticTick(success: true)
        change(to: face.other, landing: .settings)
    }

    private func showHint(_ text: String) {
        hintTask?.cancel()
        withAnimation(.easeOut(duration: 0.16)) { hint = text }
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.18)) { self?.hint = nil }
        }
    }

    private func hapticTick(success: Bool) {
        #if os(watchOS)
        WKInterfaceDevice.current().play(success ? .success : .click)
        #else
        if success {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        #endif
    }

    private func apply(_ landing: Landing) {
        guard !isChanging, choice.face != face else { return }
        isChanging = true
        Task {
            #if os(iOS)
            if AppActivity.isActive, !AppActivity.reducesMotion, let veil = FaceVeil() {
                let new = choice.face
                var quiet = Transaction()
                quiet.disablesAnimations = true
                withTransaction(quiet) {
                    land(new, landing)
                    face = new
                }
                // The new face is drawn, and its first page settled, under the old one.
                try? await Task.sleep(for: .milliseconds(90))
                await veil.lift(duration: Self.dissolve)
                AccessibilityNotification.ScreenChanged().post()
                AccessibilityNotification.Announcement(new.name).post()
                isChanging = false
                applyPending()
                return
            }
            #endif
            let fades = AppActivity.isActive && !AppActivity.reducesMotion
            if fades {
                withAnimation(.linear(duration: Self.fadeOut)) { isCovered = true }
                try? await Task.sleep(for: .seconds(Self.fadeOut))
            }
            let new = choice.face
            var quiet = Transaction()
            quiet.disablesAnimations = true
            withTransaction(quiet) {
                land(new, landing)
                face = new
            }
            if fades {
                // One frame of the new face under the black before it fades in.
                try? await Task.sleep(for: .milliseconds(50))
                withAnimation(.linear(duration: Self.fadeIn)) { isCovered = false }
            }
            AccessibilityNotification.ScreenChanged().post()
            AccessibilityNotification.Announcement(new.name).post()
            isChanging = false
            // Changed again meanwhile.
            applyPending()
        }
    }
}

/// The cover, the version-tap countdown pill and the refusal, over whichever face is on.
struct FaceCurtain: ViewModifier {
    @State private var faces = FaceSwitch.shared

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(!faces.isCovered)
            .overlay(alignment: .bottom) {
                if let hint = faces.hint {
                    Text(hint)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Color(white: 0.12).opacity(0.94), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
                        .padding(.horizontal, 20)
                        .padding(.bottom, 28)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .overlay {
                Color.black
                    .ignoresSafeArea()
                    .opacity(faces.isCovered ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .alert(String(localized: "Can't change the face now"), isPresented: Binding { faces.refusal != nil } set: { if !$0 { faces.refusal = nil } }) {
                Button(String(localized: "OK")) {}
            } message: {
                Text(faces.refusal ?? "")
            }
    }
}

#if os(iOS)
/// The screen as it was, over everything in the window (Now Playing's cover too),
/// so one face dissolves into the other without a flash of black.
@MainActor
private struct FaceVeil {
    private let view: UIView

    init?() {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first,
              let snapshot = window.snapshotView(afterScreenUpdates: false) else { return nil }
        view = UIView(frame: window.bounds)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.layer.zPosition = 10_000
        view.accessibilityElementsHidden = true
        snapshot.frame = view.bounds
        view.addSubview(snapshot)
        window.addSubview(view)
    }

    func lift(duration: TimeInterval) async {
        view.superview?.bringSubviewToFront(view)
        await withCheckedContinuation { done in
            UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseInOut]) {
                view.alpha = 0
            } completion: { _ in done.resume() }
        }
        view.removeFromSuperview()
    }
}
#endif
