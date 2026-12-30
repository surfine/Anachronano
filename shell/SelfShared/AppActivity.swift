#if os(watchOS)
import WatchKit

@MainActor
enum AppActivity {
    static var isActive: Bool { WKApplication.shared().applicationState == .active }
    static var reducesMotion: Bool { WKAccessibilityIsReduceMotionEnabled() }
}
#else
import UIKit

@MainActor
enum AppActivity {
    static var isActive: Bool { UIApplication.shared.applicationState == .active }
    static var reducesMotion: Bool { UIAccessibility.isReduceMotionEnabled }
}
#endif
