import Testing
@testable import NanoOnWatchCore

@Suite("Combo key (補充 2: Action Button + volume keys)")
struct ComboKeyTests {
    private func event(_ from: Double, _ to: Double) -> ComboKeyVolumeChange {
        ComboKeyVolumeChange(from: from, to: to)
    }

    // MARK: Event stream — every row of the table

    @Test("No volume press toggles noise control")
    func noPressToggles() {
        #expect(ComboKeyClassifier.action(events: []) == .toggleNoiseControl)
    }

    @Test("Volume down once skips to the next track")
    func volumeDownOnceNext() {
        #expect(ComboKeyClassifier.action(events: [event(0.5, 0.4375)]) == .nextTrack)
    }

    @Test("Volume up once goes to the previous track")
    func volumeUpOncePrevious() {
        #expect(ComboKeyClassifier.action(events: [event(0.5, 0.5625)]) == .previousTrack)
    }

    @Test("Volume down twice seeks forward 30 seconds")
    func volumeDownTwiceForward30() {
        let events = [event(0.5, 0.4375), event(0.4375, 0.375)]
        #expect(ComboKeyClassifier.action(events: events) == .forward30)
    }

    @Test("Volume up twice seeks backward 15 seconds")
    func volumeUpTwiceBackward15() {
        let events = [event(0.5, 0.5625), event(0.5625, 0.625)]
        #expect(ComboKeyClassifier.action(events: events) == .backward15)
    }

    @Test("Coalesced event with two steps still counts as two presses")
    func coalescedTwoSteps() {
        #expect(ComboKeyClassifier.action(events: [event(0.5, 0.375)]) == .forward30)
        #expect(ComboKeyClassifier.action(events: [event(0.5, 0.625)]) == .backward15)
    }

    // MARK: Start/end difference — every row of the table

    @Test("Difference table normal range")
    func differenceTableNormal() {
        #expect(ComboKeyClassifier.action(startVolume: 0.5, endVolume: 0.5) == .toggleNoiseControl)
        #expect(ComboKeyClassifier.action(startVolume: 0.5, endVolume: 0.5625) == .previousTrack)
        #expect(ComboKeyClassifier.action(startVolume: 0.5, endVolume: 0.4375) == .nextTrack)
        #expect(ComboKeyClassifier.action(startVolume: 0.5, endVolume: 0.625) == .backward15)
        #expect(ComboKeyClassifier.action(startVolume: 0.5, endVolume: 0.375) == .forward30)
    }

    // MARK: Starting volume 1 → pushed to 0.9

    @Test("Endpoint 1: no press uses +0.1, up once +0.0375, down once +0.1625")
    func endpointMaxValues() {
        #expect(ComboKeyClassifier.action(startVolume: 1, endVolume: 0.9) == .toggleNoiseControl)
        #expect(ComboKeyClassifier.action(startVolume: 1, endVolume: 0.9625) == .previousTrack)
        #expect(ComboKeyClassifier.action(startVolume: 1, endVolume: 0.8375) == .nextTrack)
        #expect(ComboKeyClassifier.action(startVolume: 1, endVolume: 0.775) == .forward30)
        #expect(ComboKeyClassifier.action(startVolume: 1, endVolume: 1) == .backward15)
    }

    // MARK: Starting volume 0 → pushed to 0.1

    @Test("Endpoint 0: no press uses -0.1, up once -0.1625, down once -0.0375")
    func endpointMinValues() {
        #expect(ComboKeyClassifier.action(startVolume: 0, endVolume: 0.1) == .toggleNoiseControl)
        #expect(ComboKeyClassifier.action(startVolume: 0, endVolume: 0.1625) == .previousTrack)
        #expect(ComboKeyClassifier.action(startVolume: 0, endVolume: 0.0375) == .nextTrack)
        #expect(ComboKeyClassifier.action(startVolume: 0, endVolume: 0.225) == .backward15)
        #expect(ComboKeyClassifier.action(startVolume: 0, endVolume: 0) == .forward30)
    }

    @Test("Pushed baseline volumes passed directly also classify")
    func pushedBaselineValues() {
        #expect(ComboKeyClassifier.action(startVolume: 0.9, endVolume: 0.9) == .toggleNoiseControl)
        #expect(ComboKeyClassifier.action(startVolume: 0.9, endVolume: 0.9625) == .previousTrack)
        #expect(ComboKeyClassifier.action(startVolume: 0.9, endVolume: 0.8375) == .nextTrack)
        #expect(ComboKeyClassifier.action(startVolume: 0.1, endVolume: 0.1) == .toggleNoiseControl)
        #expect(ComboKeyClassifier.action(startVolume: 0.1, endVolume: 0.1625) == .previousTrack)
        #expect(ComboKeyClassifier.action(startVolume: 0.1, endVolume: 0.0375) == .nextTrack)
    }

    // MARK: Unknown cases

    @Test("Three presses, mixed presses and unrelated differences are unknown")
    func unknownCases() {
        let downs = [event(0.5, 0.4375), event(0.4375, 0.375), event(0.375, 0.3125)]
        #expect(ComboKeyClassifier.action(events: downs) == .unknown)
        let mixed = [event(0.5, 0.5625), event(0.5625, 0.5)]
        #expect(ComboKeyClassifier.action(events: mixed) == .unknown)
        #expect(ComboKeyClassifier.action(startVolume: 0.5, endVolume: 0.4) == .unknown)
        #expect(ComboKeyClassifier.action(startVolume: 0.5, endVolume: 0.8) == .unknown)
        #expect(ComboKeyClassifier.action(startVolume: 1.5, endVolume: 0.5) == .unknown)
        #expect(ComboKeyClassifier.action(events: [event(0.5, 1.5)]) == .unknown)
    }

    // MARK: Per-headphone mode memory

    @Test("Each headphone remembers its own mode and defaults to Noise Cancellation")
    func perHeadphoneModes() {
        var state = ComboKeyModeState()
        #expect(state.currentMode(for: "pro") == .noiseCancellation)
        #expect(state.currentMode(for: "max") == .noiseCancellation)
        #expect(state.toggle(for: "pro") == .transparency)
        #expect(state.currentMode(for: "pro") == .transparency)
        #expect(state.currentMode(for: "max") == .noiseCancellation)
        #expect(state.toggle(for: "max") == .transparency)
        #expect(state.toggle(for: "pro") == .noiseCancellation)
        #expect(state.currentMode(for: "max") == .transparency)
        state.set(.transparency, for: "airpods4")
        #expect(state.storedMode(for: "airpods4") == .transparency)
    }

    @Test("Target mode shortcuts values are exact")
    func targetModeValues() {
        #expect(ComboKeyNoiseMode.noiseCancellation.shortcutValue == "降噪")
        #expect(ComboKeyNoiseMode.transparency.shortcutValue == "通透")
    }

    // MARK: Full evaluation — headphone present and absent

    @Test("Toggle with a headphone pauses on Transparency and resumes on Noise Cancellation")
    func toggleWithHeadphonePausesAndResumes() {
        var modes = ComboKeyModeState()
        let first = ComboKeyResolver.resolve(initialVolume: 0.5, events: [], endVolume: 0.5,
                                             headphoneID: "pro", headphoneSlot: 1, modes: &modes)
        #expect(first.action == .toggleNoiseControl)
        #expect(first.headphoneSlot == 1)
        #expect(first.targetMode == .transparency)
        #expect(first.targetModeValue == "通透")
        #expect(first.playback == .pause)

        let second = ComboKeyResolver.resolve(initialVolume: 0.5, events: [], endVolume: 0.5,
                                              headphoneID: "pro", headphoneSlot: 1, modes: &modes)
        #expect(second.targetMode == .noiseCancellation)
        #expect(second.targetModeValue == "降噪")
        #expect(second.playback == .resume)
        #expect(modes.currentMode(for: "pro") == .noiseCancellation)
    }

    @Test("Headphone slots 2 and 3 keep independent modes")
    func slotsKeepIndependentModes() {
        var modes = ComboKeyModeState()
        let slot2 = ComboKeyResolver.resolve(initialVolume: 0.5, events: [], endVolume: 0.5,
                                             headphoneID: "max", headphoneSlot: 2, modes: &modes)
        #expect(slot2.headphoneSlot == 2)
        #expect(slot2.targetMode == .transparency)
        let slot3 = ComboKeyResolver.resolve(initialVolume: 0.5, events: [], endVolume: 0.5,
                                             headphoneID: "pro", headphoneSlot: 1, modes: &modes)
        #expect(slot3.headphoneSlot == 1)
        #expect(slot3.targetMode == .transparency)
        #expect(modes.currentMode(for: "max") == .transparency)
        #expect(modes.currentMode(for: "pro") == .transparency)
        #expect(modes.currentMode(for: "airpods4") == .noiseCancellation)
        let slot3Next = ComboKeyResolver.resolve(initialVolume: 0.5, events: [], endVolume: 0.5,
                                                 headphoneID: "airpods4", headphoneSlot: 3, modes: &modes)
        #expect(slot3Next.headphoneSlot == 3)
    }

    @Test("No headphone returns slot 0 and a blank target mode")
    func noHeadphone() {
        var modes = ComboKeyModeState()
        let outcome = ComboKeyResolver.resolve(initialVolume: 0.5, events: [], endVolume: 0.5,
                                               headphoneID: nil, headphoneSlot: 0, modes: &modes)
        #expect(outcome.action == .toggleNoiseControl)
        #expect(outcome.headphoneSlot == 0)
        #expect(outcome.targetMode == nil)
        #expect(outcome.targetModeValue == "")
        #expect(outcome.playback == nil)
        #expect(modes.storedMode(for: "pro") == nil)
    }

    @Test("Playback actions work with or without a headphone and leave modes alone")
    func playbackActionsLeaveModesAlone() {
        var modes = ComboKeyModeState(modes: ["pro": .transparency])
        let next = ComboKeyResolver.resolve(initialVolume: 0.5, events: [event(0.5, 0.4375)], endVolume: 0.4375,
                                            headphoneID: "pro", headphoneSlot: 1, modes: &modes)
        #expect(next.action == .nextTrack)
        #expect(next.playback == .nextTrack)
        #expect(next.targetModeValue == "")
        #expect(next.headphoneSlot == 1)
        #expect(modes.currentMode(for: "pro") == .transparency)

        let prev = ComboKeyResolver.resolve(initialVolume: 0.5, events: [event(0.5, 0.5625)], endVolume: 0.5625,
                                            headphoneID: nil, headphoneSlot: 0, modes: &modes)
        #expect(prev.action == .previousTrack)
        #expect(prev.playback == .previousTrack)
        #expect(prev.headphoneSlot == 0)

        let forward = ComboKeyResolver.resolve(initialVolume: 0.5,
                                               events: [event(0.5, 0.4375), event(0.4375, 0.375)], endVolume: 0.375,
                                               headphoneID: "pro", headphoneSlot: 1, modes: &modes)
        #expect(forward.action == .forward30)
        #expect(forward.playback == .forward(30))

        let backward = ComboKeyResolver.resolve(initialVolume: 0.5,
                                                events: [event(0.5, 0.5625), event(0.5625, 0.625)], endVolume: 0.625,
                                                headphoneID: "pro", headphoneSlot: 1, modes: &modes)
        #expect(backward.action == .backward15)
        #expect(backward.playback == .backward(15))
    }

    @Test("Empty KVO events fall back to the start/end difference")
    func fallbackWhenNoEvents() {
        var modes = ComboKeyModeState()
        let outcome = ComboKeyResolver.resolve(initialVolume: 1, events: [], endVolume: 0.9625,
                                               headphoneID: "pro", headphoneSlot: 1, modes: &modes)
        #expect(outcome.action == .previousTrack)
        #expect(outcome.playback == .previousTrack)
        #expect(outcome.headphoneSlot == 1)
        #expect(outcome.targetModeValue == "")

        let unknown = ComboKeyResolver.resolve(initialVolume: 0.5, events: [], endVolume: 0.2,
                                               headphoneID: "pro", headphoneSlot: 1, modes: &modes)
        #expect(unknown.action == .unknown)
        #expect(unknown.targetModeValue == "")
        #expect(unknown.playback == nil)
        #expect(unknown.headphoneSlot == 1)
    }
}
