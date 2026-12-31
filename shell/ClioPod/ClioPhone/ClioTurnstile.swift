import SwiftUI
#if os(iOS)
import UIKit

/// Home and its pages change like a turnstile: the lines of one page turn
/// away about a post at the left, the one the reader chose last, and the
/// lines of the next turn in behind them. Going back plays it the other way.
///
/// The system has no public way to draw a navigation transition of one's own,
/// so the lines do the moving and the stack changes between the two halves
/// without an animation; the light behind cross-fades. Swiping back stays the
/// system's: a page under the finger follows the finger.
@MainActor @Observable
final class ClioTurnstile {
    static let shared = ClioTurnstile()

    /// Home is on screen again.
    @ObservationIgnored fileprivate var homeIsBack = false
    /// Home's words have turned away.
    private(set) var wordsAway = false
    @ObservationIgnored fileprivate var busy = false
    @ObservationIgnored fileprivate weak var stack: UINavigationController?

    /// The first half: every line has left, so the two pages' words never
    /// lie over each other. A little more than their time: on a full page
    /// the lines start a few frames late.
    static let half: Duration = .seconds(ClioMotion.turnChosenDelay + ClioMotion.turnOutDuration + 0.06)
    /// The same going back, where no line was chosen.
    static let halfBack: Duration = .seconds(Double(ClioMotion.turnRows) * ClioMotion.turnOutStagger
                                             + ClioMotion.turnOutDuration + 0.06)

    /// Home's `word` opens its page.
    func open(_ word: String, _ change: @escaping () -> Void) {
        guard !busy else { return }
        guard !UIAccessibility.isReduceMotionEnabled, let stack else { change(); return }
        busy = true
        if ClioPageChange.shared.zooms {
            Task {
                await ClioZoom.shared.open(in: stack, word: word, fromHome: true, change)
                busy = false
            }
            return
        }
        ClioLeaving.shared.back = false
        wordsAway = true
        Task {
            try? await Task.sleep(for: Self.half)
            swap(change)
            // Under the page the words stand in place again: swiping back
            // shows Home as it is.
            try? await Task.sleep(for: .milliseconds(300))
            place { wordsAway = false }
            busy = false
        }
    }

    func back(_ change: @escaping () -> Void) {
        guard !busy else { return }
        guard !UIAccessibility.isReduceMotionEnabled, let stack else { change(); return }
        busy = true
        if ClioPageChange.shared.zooms {
            Task {
                await ClioZoom.shared.close(in: stack, toHome: true, change)
                busy = false
            }
            return
        }
        ClioLeaving.shared.back = true
        ClioLeaving.shared.now = true
        Task {
            try? await Task.sleep(for: Self.halfBack)
            place { wordsAway = true }
            homeIsBack = false
            swap { ClioLeaving.shared.now = false; change() }
            // Home is not drawn while it is covered. Wait for it, and then for
            // a frame, or the words come back before anyone can see them turn.
            for _ in 0..<30 where !homeIsBack { try? await Task.sleep(for: .milliseconds(10)) }
            try? await Task.sleep(for: .milliseconds(35))
            wordsAway = false
            busy = false
        }
    }

    /// One level of a page for another: a list for what was chosen in it.
    func turn(forward: Bool, _ change: @escaping () -> Void) {
        if busy {
            Task {
                await settled()
                turn(forward: forward, change)
            }
            return
        }
        if ClioQuiet.active { change(); return }
        guard !UIAccessibility.isReduceMotionEnabled, let stack else {
            withAnimation(ClioMotion.reduced, change)
            return
        }
        busy = true
        if ClioPageChange.shared.zooms {
            Task {
                if forward {
                    await ClioZoom.shared.open(in: stack, fromHome: false, change)
                } else {
                    await ClioZoom.shared.close(in: stack, toHome: false, change)
                }
                busy = false
            }
            return
        }
        ClioLeaving.shared.back = !forward
        ClioLeaving.shared.now = true
        Task {
            try? await Task.sleep(for: forward ? Self.half : Self.halfBack)
            swap { ClioLeaving.shared.now = false; change() }
            busy = false
        }
    }

    /// The page has hidden the system's back button behind one of its own. A
    /// back action would bring it back, so there is none meanwhile.
    @ObservationIgnored var pageHidesBack = false { didSet { post?.refresh() } }
    @ObservationIgnored fileprivate weak var post: ClioTurnstilePost.Post?

    /// Returns once the change that was asked for has been made. What a new
    /// page loads must wait for this, or it arrives before its page and is lost.
    func settled() async {
        while busy { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func swap(_ change: () -> Void) {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.15
        stack?.view.layer.add(fade, forKey: "clio.turnstile")
        place(change)
    }

    private func place(_ change: () -> Void) {
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still, change)
    }
}

/// Finds the stack for the turnstile; on a page, also has the back button
/// turn the page away instead of sliding it.
struct ClioTurnstilePost: UIViewControllerRepresentable {
    var back: (() -> Void)?

    func makeUIViewController(context: Context) -> Post { Post() }
    func updateUIViewController(_ post: Post, context: Context) { post.back = back }

    final class Post: UIViewController {
        var back: (() -> Void)?

        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            ClioTurnstile.shared.stack = navigationController
            guard back != nil else {
                ClioTurnstile.shared.homeIsBack = true
                if !ClioTurnstile.shared.busy { ClioZoom.shared.forget() }
                return
            }
            page = navigationController?.topViewController
            ClioTurnstile.shared.post = self
            refresh()
        }

        private weak var page: UIViewController?

        func refresh() {
            page?.navigationItem.backAction = ClioTurnstile.shared.pageHidesBack || ClioPageChange.shared.zooms ? nil : UIAction { [weak self] _ in
                guard let back = self?.back else { return }
                ClioTurnstile.shared.back(back)
            }
        }
    }
}

extension View {
    /// Hides the system's back button while the page shows its own, or while
    /// its big header is the way back. Say it once per page: an outer `false`
    /// undoes an inner `true`.
    func clioHidesBack(_ hides: Bool = false) -> some View {
        modifier(ClioHidesBack(own: hides))
    }
}

private struct ClioHidesBack: ViewModifier {
    let own: Bool
    @Environment(\.clioHeaderBack) private var back

    func body(content: Content) -> some View {
        let hides = own || (back != nil && ClioPageChange.shared.zooms)
        content
            .navigationBarBackButtonHidden(hides)
            .onChange(of: hides, initial: true) { ClioTurnstile.shared.pageHidesBack = hides }
            .onDisappear { ClioTurnstile.shared.pageHidesBack = false }
    }
}
#else
/// The Mac and Apple TV pages change in place: every turnstile call simply
/// makes its change, and the same names are here for the shared pages.
@MainActor @Observable
final class ClioTurnstile {
    static let shared = ClioTurnstile()

    private(set) var wordsAway = false
    var pageHidesBack = false { didSet {} }

    func open(_ word: String, _ change: @escaping () -> Void) {
        change()
    }

    func back(_ change: @escaping () -> Void) {
        change()
    }

    func turn(forward: Bool, _ change: @escaping () -> Void) {
        withAnimation(ClioMotion.animation(reduceMotion: false)) { change() }
    }

    func settled() async {}
}

/// No UIKit navigation stack to find on a Mac or TV page.
struct ClioTurnstilePost: View {
    var back: (() -> Void)? = nil
    var body: some View { Color.clear }
}

extension View {
    /// No system back button to hide outside iOS.
    func clioHidesBack(_ hides: Bool = false) -> some View { self }
}
#endif
