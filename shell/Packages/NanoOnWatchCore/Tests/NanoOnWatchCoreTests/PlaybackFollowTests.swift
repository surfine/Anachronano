import Testing
@testable import NanoOnWatchCore

@Suite("Playback follows system Music player (補充 1)")
struct PlaybackFollowTests {
    @Test("Launch shows the system track when the system player has an item")
    func launchShowsSystemTrackWhenSystemHasCurrentItem() {
        var p = PlaybackFollowPolicy()
        let actions = p.handle(.system(hasItem: true, isPlaying: true))
        #expect(actions.isEmpty)
        #expect(p.state.displayed == .system)
        #expect(p.state.systemPlaying)

        var paused = PlaybackFollowPolicy()
        let pausedActions = paused.handle(.system(hasItem: true, isPlaying: false))
        #expect(pausedActions.isEmpty)
        #expect(paused.state.displayed == .system)
        #expect(!paused.state.systemPlaying)
    }

    @Test("Launch without a system item shows nothing")
    func launchWithoutSystemItemShowsNothing() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: false, isPlaying: false))
        #expect(p.state.displayed == .none)
    }

    @Test("Starting an own source pauses the system player and shows the own source")
    func ownSourcePausesSystemAndBecomesDisplayed() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: true))
        let actions = p.handle(.ownStarted(.imported))
        #expect(actions == [.pauseSystem])
        #expect(p.state.displayed == .imported)
        #expect(p.state.ownSource == .imported)
        #expect(p.state.ownPlaying)
        #expect(!p.state.systemPlaying)
        #expect(p.state.systemHasItem)
    }

    @Test("Starting system music stops the own player and shows the system player")
    func startingSystemMusicStopsOwnPlayerAndShowsSystem() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: false))
        p.handle(.ownStarted(.podcast))
        let actions = p.handle(.system(hasItem: true, isPlaying: true))
        #expect(actions == [.stopOwn(.podcast)])
        #expect(p.state.displayed == .system)
        #expect(p.state.ownSource == nil)
        #expect(!p.state.ownPlaying)
        #expect(p.state.systemPlaying)
    }

    @Test("External system start while an own source is paused still stops it")
    func externalSystemStartWhileOwnPausedStopsOwn() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: false))
        p.handle(.ownStarted(.radio))
        p.handle(.ownPaused(.radio))
        let actions = p.handle(.system(hasItem: true, isPlaying: true))
        #expect(actions == [.stopOwn(.radio)])
        #expect(p.state.displayed == .system)
        #expect(p.state.ownSource == nil)
    }

    @Test("Pausing an own source keeps it displayed while the system player is paused")
    func ownPauseKeepsOwnDisplayedWhileSystemIsPaused() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: false))
        p.handle(.ownStarted(.video))
        let actions = p.handle(.ownPaused(.video))
        #expect(actions.isEmpty)
        #expect(p.state.displayed == .video)
        #expect(p.state.ownSource == .video)
        #expect(!p.state.ownPlaying)
    }

    @Test("Own stop falls back to system only when the system player is still playing")
    func ownStopFallsBackToSystemWhenSystemIsStillPlaying() {
        var p = PlaybackFollowPolicy(state: PlaybackFollowState(
            displayed: .imported, systemHasItem: true, systemPlaying: true,
            ownSource: .imported, ownPlaying: true))
        let actions = p.handle(.ownStopped(.imported))
        #expect(actions.isEmpty)
        #expect(p.state.displayed == .system)
        #expect(p.state.ownSource == nil)
    }

    @Test("Own stop shows nothing when the system player is not playing")
    func ownStopShowsNothingWhenSystemIsNotPlaying() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: false))
        p.handle(.ownStarted(.imported))
        let actions = p.handle(.ownStopped(.imported))
        #expect(actions.isEmpty)
        #expect(p.state.displayed == .none)
    }

    @Test("Switching between own sources stops the previous own player")
    func switchingOwnSourcesStopsPrevious() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: true))
        #expect(p.handle(.ownStarted(.imported)) == [.pauseSystem])
        let actions = p.handle(.ownStarted(.podcast))
        #expect(actions == [.stopOwn(.imported)])
        #expect(p.state.displayed == .podcast)
        #expect(p.state.ownSource == .podcast)
        #expect(p.state.ownPlaying)
    }

    @Test("System pause caused by our own start does not steal the display")
    func systemPausingDoesNotStealDisplayFromOwn() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: true))
        p.handle(.ownStarted(.radio))
        let actions = p.handle(.system(hasItem: true, isPlaying: false))
        #expect(actions.isEmpty)
        #expect(p.state.displayed == .radio)
        #expect(p.state.systemHasItem)
        #expect(!p.state.systemPlaying)
    }

    @Test("Clearing the system item while an own source plays keeps the own source")
    func systemItemClearedWhileOwnPlaysKeepsOwn() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: true))
        p.handle(.ownStarted(.imported))
        let actions = p.handle(.system(hasItem: false, isPlaying: false))
        #expect(actions.isEmpty)
        #expect(p.state.displayed == .imported)
        #expect(p.state.ownSource == .imported)
    }

    @Test("Clearing the system item while system is displayed falls back to an active own source or nothing")
    func systemItemClearedWhileSystemDisplayedFallsBack() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: true))
        let actions = p.handle(.system(hasItem: false, isPlaying: false))
        #expect(actions.isEmpty)
        #expect(p.state.displayed == .none)

        var withOwn = PlaybackFollowPolicy(state: PlaybackFollowState(
            displayed: .system, systemHasItem: true, systemPlaying: true,
            ownSource: .imported, ownPlaying: true))
        withOwn.handle(.system(hasItem: false, isPlaying: false))
        #expect(withOwn.state.displayed == .imported)
    }

    @Test("Sequence: own source starts, then system starts again switches back to system")
    func sequenceOwnThenSystemSwitchBack() {
        var p = PlaybackFollowPolicy()
        #expect(p.handle(.system(hasItem: true, isPlaying: true)).isEmpty)
        #expect(p.state.displayed == .system)

        #expect(p.handle(.ownStarted(.imported)) == [.pauseSystem])
        #expect(p.state.displayed == .imported)
        #expect(p.handle(.system(hasItem: true, isPlaying: false)).isEmpty)
        #expect(p.state.displayed == .imported)

        #expect(p.handle(.system(hasItem: true, isPlaying: true)) == [.stopOwn(.imported)])
        #expect(p.state.displayed == .system)
        #expect(p.state.ownSource == nil)
    }

    @Test("Pausing and resuming an own source keeps its ownership")
    func ownPauseAndResumeKeepsOwnership() {
        var p = PlaybackFollowPolicy()
        p.handle(.system(hasItem: true, isPlaying: false))
        p.handle(.ownStarted(.podcast))
        p.handle(.ownPaused(.podcast))
        #expect(p.state.displayed == .podcast)
        let actions = p.handle(.ownStarted(.podcast))
        #expect(actions.isEmpty)
        #expect(p.state.displayed == .podcast)
        #expect(p.state.ownPlaying)
    }
}
