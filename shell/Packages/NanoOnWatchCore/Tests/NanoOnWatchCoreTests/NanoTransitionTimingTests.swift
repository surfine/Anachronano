import Testing
@testable import NanoOnWatchCore

// Rows marked "firmware" are the nano 6 OS's own transition resources (osos.dec 1.2,
// resource DB at file offset 0x70f358: TMap -> T10N -> ANIM; values in ms there).
// The other rows are still the literal the screen used before the move (decision 14).

@Suite("Transition timing table")
struct NanoTransitionTimingTests {
    static let before: [(String, NanoCurve, Double?, Bool)] = [
        ("navigationStack", .linear, 0.27, false),         // firmware T10N 0x0dad19de/19df, curve 2, 270 ms
        ("passcode", .linear, 0, false),                   // firmware unlock_slide_transitions: none
        ("swipeBackSettle", .easeOut, 0.18, false),        // RootView swipe-back withAnimation
        ("springBoardEditToggle", .easeInOut, 0.2, false), // HomeSpringBoardView x2
        ("springBoardIconMove", .snappy, nil, false),      // HomeSpringBoardView .snappy x2
        ("springBoardWobble", .easeInOut, 0.13, true),     // .easeInOut(0.13).repeatForever(autoreverses: true)
        ("springBoardWobbleStop", .systemDefault, nil, false), // .default
        ("clockPageSettle", .linear, 0.27, false),         // firmware Clock_Transitions, 270 ms linear
        ("clockFaceArrows", .linear, 0.27, false),         // firmware Watch_Overlay_Transitions, 270 ms linear
        ("nowPlayingControlsShow", .linear, 0.12, false),  // firmware T10N 0x0dad1a1a, 120 ms linear
        ("nowPlayingControlsHide", .linear, 0.3, false),   // firmware T10N 0x0dad1a1b, 300 ms linear
        ("volumeOverlayHide", .linear, 0.27, false),       // firmware Volume_Overlay_Transitions OUT
        ("photoAdvance", .easeInOut, 0.35, false),         // photo viewer x2
        ("photoZoom", .easeInOut, 0.2, false),             // photo viewer double tap
        ("vuNeedle", .linear, 0.1, false),                 // voice memo needle
        ("listScrollToTop", .linear, 0.27, false),         // status bar tap; not from firmware
        ("debugAutoScroll", .linear, 0.1, false),          // DebugPerfDriver
    ]

    static let added: [(String, NanoCurve, Double?, Bool, Double)] = [
        ("appLaunch", .quadraticEaseOut, 0.27, false, 0),       // firmware springboard_launch_transition T10N 0x0dad1a20
        ("appLaunchHomeFade", .linear, 0.27, false, 0),         // firmware T10N 0x0dad19fe
        ("popToTop", .linear, 0.245, false, 0),                 // firmware poptotop_transition T10N 0x0dad1a21
        ("contextualMenuPanel", .linear, 0.27, false, 0),       // firmware ButtonContextualMenu_Template T10N 0x0dad18fc
        ("contextualMenuCurtain", .linear, 0.27, false, 0),     // firmware T10N 0x0dad18fb
        ("informationalOverlayAppear", .easeOut, 0.4, false, 0.2), // firmware Notification_Overlay T10N 0x0dad1a14
        ("informationalOverlayLeave", .linear, 0.27, false, 0), // firmware Notification_Overlay T10N 0x0dad1a14
        ("nowPlayingPage", .linear, 0.27, false, 0),            // firmware NowPlaying_ExtraInfo_Transitions
    ]

    @Test("Every row keeps the value the screen used before the move")
    func valuesUnchanged() {
        #expect(NanoTransitions.table.count == Self.before.count + Self.added.count)
        for (name, curve, duration, repeats) in Self.before {
            let row = NanoTransitions.table.first { $0.name == name }
            #expect(row?.timing == NanoTiming(curve, duration, repeatsAutoreversing: repeats), "\(name)")
        }
        for (name, curve, duration, repeats, delay) in Self.added {
            let row = NanoTransitions.table.first { $0.name == name }
            #expect(row?.timing == NanoTiming(curve, duration, repeatsAutoreversing: repeats, delay: delay), "\(name)")
        }
    }

    @Test("Firmware rows use the nano 6 slide: 240 px in 270 ms, linear")
    func firmwareSlide() {
        #expect(NanoTransitions.navigationStack == NanoTiming(.linear, 0.27))
        #expect(NanoTransitions.clockPageSettle == NanoTransitions.navigationStack)
        #expect(NanoTransitions.volumeOverlayHold > NanoTransitions.volumeOverlayHide.duration!)
    }

    @Test("Table names are unique")
    func uniqueNames() {
        #expect(Set(NanoTransitions.table.map(\.name)).count == NanoTransitions.table.count)
    }

    @Test("Routes slide by direction, overlays fade")
    func transitionKinds() {
        #expect(NanoTransitions.routeTransition == .slideByDirection)
        #expect(NanoTransitions.overlayTransition == .opacity)
    }

    @Test("Delay defaults to zero and the alert appear row carries its 200 ms delay")
    func delay() {
        #expect(NanoTiming(.linear, 0.27).delay == 0)
        #expect(NanoTransitions.informationalOverlayAppear.delay == 0.2)
        #expect(NanoTransitions.appLaunch == NanoTiming(.quadraticEaseOut, 0.27))
        #expect(NanoTransitions.popToTop == NanoTiming(.linear, 0.245))
        #expect(NanoTransitions.nowPlayingPage == NanoTiming(.linear, 0.27))
    }
}
