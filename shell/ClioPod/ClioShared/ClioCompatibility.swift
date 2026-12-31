import SwiftUI

/// Modifiers ClioPod uses that need a newer iOS than this app's 26.0 floor.
extension View {
    @ViewBuilder func clioNavigationCrossFade() -> some View {
        if #available(iOS 27.0, *) {
            navigationTransition(.crossFade)
        } else {
            self
        }
    }

    @ViewBuilder func clioSwipeActionsContainer() -> some View {
        #if os(iOS)
        if #available(iOS 27.0, *) {
            swipeActionsContainer()
        } else {
            self
        }
        #else
        self
        #endif
    }
}
