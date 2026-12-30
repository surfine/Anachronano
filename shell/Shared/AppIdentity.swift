import Foundation

/// What differs between the App Store edition (ClioPod) and the personal edition,
/// which builds with SELF_EDITION and also carries the nano faces.
///
/// The two editions sit on one phone: the personal one is "iPod", the App Store
/// one is "ClioPod". Every name the system keeps per app (the widget kinds, the
/// Control Center kinds, the link scheme) therefore carries the edition in it, or
/// the system would mix the two apps' widgets, controls and links together.
/// The App Store edition keeps the names it always had, so the widgets and
/// controls already on people's home screens keep working.
nonisolated enum AppIdentity {
    #if !SELF_EDITION
    static let appGroupID = "group.me.aaronlau.ClioPod"
    /// The scheme the widgets and Live Activities open this app with.
    static let urlScheme = "cliopod"
    /// The app's own name, as the widgets show it when nothing plays.
    static let appName = "cliopod"
    static let widgetKind = "ClioNowPlayingWidget"
    static let lyricsWidgetKind = "ClioLyricsWidget"
    static let momentsWidgetKind = "ClioMomentsWidget"
    static let nowPlayingLockWidgetKind = "ClioNowPlayingLockWidget"
    static let quickplayLockWidgetKind = "ClioQuickplayLockWidget"
    static let playbackControlKind = "me.aaronlau.ClioPod.control.playback"
    static let nextControlKind = "me.aaronlau.ClioPod.control.next"
    static let openControlKind = "me.aaronlau.ClioPod.control.open"
    static let quickplayControlKind = "me.aaronlau.ClioPod.quickplay"
    static let saveMomentControlKind = "me.aaronlau.ClioPod.saveMoment"
    static let recordMemoControlKind = "me.aaronlau.ClioPod.recordMemo"
    static let logSubsystem = "me.aaronlau.ClioPod"
    /// The watch library's folder and store; changing it would lose what is synced.
    static let watchLibrary = "ClioLibrary"
    #else
    static let appGroupID = "group.me.aaronlau.Anachronano"
    /// The App Store edition keeps "cliopod", so this one answers to "n7screen":
    /// a tap on this edition's widget opens this app, not the other one.
    static let urlScheme = "n7screen"
    static let appName = "iPod"
    static let widgetKind = "Nano7NowPlayingWidget"
    static let lyricsWidgetKind = "Nano7LyricsWidget"
    static let momentsWidgetKind = "Nano7MomentsWidget"
    static let nowPlayingLockWidgetKind = "Nano7NowPlayingLockWidget"
    static let quickplayLockWidgetKind = "Nano7QuickplayLockWidget"
    static let playbackControlKind = "me.aaronlau.Anachronano.control.playback"
    static let nextControlKind = "me.aaronlau.Anachronano.control.next"
    static let openControlKind = "me.aaronlau.Anachronano.control.open"
    static let quickplayControlKind = "me.aaronlau.Anachronano.quickplay"
    static let saveMomentControlKind = "me.aaronlau.Anachronano.saveMoment"
    static let recordMemoControlKind = "me.aaronlau.Anachronano.recordMemo"
    static let logSubsystem = "me.aaronlau.Anachronano"
    static let watchLibrary = "NanoLibrary"
    #endif
}
