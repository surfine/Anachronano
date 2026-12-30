import Foundation
import Testing
@testable import NanoOnWatchCore

@Suite("Screen lock (4-digit passcode) state machine")
struct PasscodeLockTests {
    /// Types a whole code into a session and returns the outcome of the final key.
    private func type(_ digits: [Int], into session: inout PasscodeSession) -> PasscodeOutcome {
        var outcome = PasscodeOutcome.pending
        for digit in digits { outcome = session.tap(digit) }
        return outcome
    }

    @Test("The field takes exactly four digits and the delete key removes one")
    func fieldBasics() {
        var field = PasscodeField()
        #expect(field.isEmpty)

        var accepted: [Bool] = []
        for digit in [1, 2, 3] { accepted.append(field.append(digit)) }
        #expect(accepted.allSatisfy { $0 })
        #expect(!field.isComplete)
        let fourth = field.append(4)
        #expect(fourth)
        #expect(field.isComplete)
        #expect(field.code == "1234")
        let fifth = field.append(5)
        #expect(!fifth, "a fifth digit is rejected")
        let removed = field.removeLast()
        #expect(removed)
        #expect(field.code == "123")
        field.clear()
        let removedFromEmpty = field.removeLast()
        #expect(!removedFromEmpty, "delete on an empty field reports nothing to remove")
    }

    @Test("First-time setup asks for the code twice and stores it")
    func setFlow() {
        var session = PasscodeSession(purpose: .set, current: nil)
        #expect(session.stage == .enterNew)
        #expect(session.prompt == .enterPasscode)
        #expect(type([1, 2, 3, 4], into: &session) == .pending)
        #expect(session.stage == .confirmNew)
        #expect(session.prompt == .reEnterPasscode)
        #expect(session.pending == "1234")
        #expect(type([1, 2, 3, 4], into: &session) == .set("1234"))
    }

    @Test("Setup completes only when the second entry matches")
    func setFlowConfirmation() {
        var session = PasscodeSession(purpose: .set, current: nil)
        #expect(type([1, 2, 3, 4], into: &session) == .pending)
        #expect(session.pending == "1234")
        #expect(type([1, 2, 3, 5], into: &session) == .pending)
        #expect(session.stage == .enterNew, "a mismatch restarts the pair")
        #expect(session.message == .tryAgain)
        #expect(session.pending == nil)
        #expect(session.field.isEmpty)

        #expect(type([9, 8, 7, 6], into: &session) == .pending)
        #expect(type([9, 8, 7, 6], into: &session) == .set("9876"))
    }

    @Test("Unlock accepts the stored code and rejects anything else")
    func unlockFlow() {
        var session = PasscodeSession(purpose: .unlock, current: "2468")
        #expect(session.prompt == .enterPasscode)
        #expect(type([1, 1, 1, 1], into: &session) == .pending)
        #expect(session.message == .wrongPasscode)
        #expect(session.field.isEmpty, "a wrong code clears the field")

        #expect(type([2, 4, 6], into: &session) == .pending)
        #expect(session.message == nil, "typing again clears the error")
        let lastKey = session.tap(8)
        #expect(lastKey == .unlocked)
    }

    @Test("Changing asks for the old code, then a different new code twice")
    func changeFlow() {
        var session = PasscodeSession(purpose: .change, current: "1111")
        #expect(session.prompt == .enterOldPasscode)
        #expect(type([1, 1, 1, 1], into: &session) == .pending)
        #expect(session.stage == .enterNew)
        #expect(session.prompt == .enterNewPasscode)

        #expect(type([1, 1, 1, 1], into: &session) == .pending)
        #expect(session.message == .differentPasscode)
        #expect(session.stage == .enterNew, "the new code may not repeat the old one")
        #expect(session.pending == nil)

        #expect(type([2, 2, 2, 2], into: &session) == .pending)
        #expect(session.stage == .confirmNew)
        #expect(type([2, 2, 2, 2], into: &session) == .changed("2222"))
    }

    @Test("Changing rejects a wrong old code without moving on")
    func changeFlowWrongOldCode() {
        var session = PasscodeSession(purpose: .change, current: "1111")
        #expect(type([9, 9, 9, 9], into: &session) == .pending)
        #expect(session.stage == .verifyCurrent)
        #expect(session.message == .wrongPasscode)
    }

    @Test("Turning the lock off needs the current code")
    func turnOffFlow() {
        var session = PasscodeSession(purpose: .turnOff, current: "0000")
        #expect(session.prompt == .enterPasscode)
        #expect(type([0, 0, 0, 0], into: &session) == .turnedOff)
    }

    @Test("Delete on an empty field leaves the screen without changing anything")
    func deleteCancels() {
        var session = PasscodeSession(purpose: .set, current: nil)
        let firstKey = session.tap(1)
        #expect(firstKey == .pending)
        let firstDelete = session.delete()
        #expect(firstDelete == .pending)
        #expect(session.field.code == "")
        let secondDelete = session.delete()
        #expect(secondDelete == .cancelled)
    }

    @Test("A dismissed passcode screen keeps the half-entered pair")
    func cancelDropsThePair() {
        var session = PasscodeSession(purpose: .set, current: nil)
        #expect(type([1, 2, 3, 4], into: &session) == .pending)
        #expect(session.pending == "1234")
        #expect(session.cancel() == .cancelled)
        #expect(session.pending == nil)
        #expect(session.field.isEmpty)
    }

    @Test("Holding the delete key clears everything and leaves without setting a passcode")
    func holdDeleteClearsAndCancels() {
        var session = PasscodeSession(purpose: .set, current: nil)
        #expect(type([1, 2, 3, 4], into: &session) == .pending)
        #expect(session.pending == "1234")
        #expect(session.stage == .confirmNew)

        let outcome = session.holdDelete()
        #expect(outcome == .cancelled)
        #expect(session.field.isEmpty)
        #expect(session.pending == nil)
        #expect(session.message == nil)
    }

    @Test("A settings blob written before the new keys still decodes")
    func settingsBackwardCompatibility() throws {
        // Take a real encoded blob and strip the two keys this batch added.
        var object = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(NanoSettings())
        ) as! [String: Any]
        object.removeValue(forKey: "requirePasscodeLock")
        object.removeValue(forKey: "backlight")
        object.removeValue(forKey: "sleepWakeAction")
        object.removeValue(forKey: "groupCompilations")
        object.removeValue(forKey: "volumeLimit")
        object.removeValue(forKey: "photoDuration")
        object.removeValue(forKey: "photoTransition")
        object.removeValue(forKey: "photoRepeat")
        object.removeValue(forKey: "photoShuffle")
        object.removeValue(forKey: "photoTVOut")
        object.removeValue(forKey: "photoTVSignal")
        object.removeValue(forKey: "weightKg")
        object.removeValue(forKey: "powerSongID")
        // A key that is gone (the turned screen, dropped 2026-12-24) does no harm.
        object["displayRotation"] = 90
        let legacy = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(NanoSettings.self, from: legacy)
        #expect(decoded.requirePasscodeLock == false)
        #expect(decoded.backlight == .seconds10)
        #expect(decoded.sleepWakeAction == .playPause)
        #expect(decoded.groupCompilations == false)
        #expect(decoded.volumeLimit == 1.0)
        #expect(decoded.photoDuration == .seconds3)
        #expect(decoded.photoTransition == .fade)
        #expect(decoded.photoRepeat)
        #expect(!decoded.photoShuffle)
        #expect(decoded.photoTVOut == .off)
        #expect(decoded.photoTVSignal == .ntsc)
        #expect(decoded.weightKg == 65)
        #expect(decoded.powerSongID == nil)
    }

    @MainActor
    @Test("The store locks, unlocks, and never lets a locked screen be dismissed")
    func storeLockLifecycle() {
        let defaults = UserDefaults(suiteName: "NanoOnWatchPasscode-\(UUID().uuidString)")!
        let store = NanoOSStore(defaults: defaults)

        store.beginPasscode(.set)
        for digit in [1, 3, 5, 7] { _ = store.passcodeTap(digit) }
        for digit in [1, 3, 5, 7] { _ = store.passcodeTap(digit) }
        #expect(store.passcode == "1357")
        #expect(store.settings.requirePasscodeLock)
        #expect(store.passcodeSession == nil)

        store.openApp(.settings)
        store.lockScreen()
        #expect(store.isScreenLocked)
        #expect(store.navigationStack.isEmpty || store.navigationStack == [.clock])
        #expect(store.passcodeSession?.purpose == .unlock)

        #expect(store.passcodeCancel() == .pending, "a locked screen cannot be swiped away")
        #expect(store.isScreenLocked)
        store.popToHome()
        store.openApp(.music)
        #expect(store.navigationStack.isEmpty || store.navigationStack == [.clock], "no app opens behind the lock")

        for digit in [1, 3, 5] { _ = store.passcodeTap(digit) }
        #expect(store.passcodeDelete() == .pending)
        #expect(store.passcodeDelete() == .pending)
        #expect(store.passcodeDelete() == .pending)
        // The fourth tap empties the field: nothing left to delete, and the lock holds.
        #expect(store.passcodeDelete() == .cancelled)
        #expect(store.isScreenLocked, "clearing the field does not dismiss the lock")
        #expect(store.passcodeSession != nil)

        for digit in [1, 3, 5, 7] { _ = store.passcodeTap(digit) }
        #expect(!store.isScreenLocked)
        #expect(store.passcodeSession == nil)

        store.resetAllSettings()
        #expect(store.settings.requirePasscodeLock, "a settings reset is not a way around the lock")
        #expect(store.passcode == "1357")

        let reloaded = NanoOSStore(defaults: defaults)
        #expect(reloaded.passcode == "1357")
        #expect(reloaded.isScreenLocked, "a device with the lock on wakes locked")
    }

    @MainActor
    @Test("Turning the lock off through the store clears the stored code")
    func storeTurnOff() {
        let defaults = UserDefaults(suiteName: "NanoOnWatchPasscodeOff-\(UUID().uuidString)")!
        let store = NanoOSStore(defaults: defaults)
        store.beginPasscode(.set)
        for digit in [4, 3, 2, 1] { _ = store.passcodeTap(digit) }
        for digit in [4, 3, 2, 1] { _ = store.passcodeTap(digit) }
        #expect(store.passcode == "4321")

        store.beginPasscode(.turnOff)
        for digit in [4, 3, 2, 1] { _ = store.passcodeTap(digit) }
        #expect(store.passcode == nil)
        #expect(!store.settings.requirePasscodeLock)
        store.lockScreen()
        #expect(!store.isScreenLocked, "nothing to lock once the passcode is gone")
    }

    @MainActor
    @Test("Volume limit locks and unlocks with its own 4-digit code")
    func storeVolumeLimitPasscode() {
        let defaults = UserDefaults(suiteName: "NanoOnWatchVolume-\(UUID().uuidString)")!
        let store = NanoOSStore(defaults: defaults)
        #expect(store.volumeLimitPasscode == nil)
        #expect(store.volumeLimitUnlocked)

        store.beginVolumeLimitPasscode(lock: true)
        #expect(store.passcodeSession?.purpose == .volumeLimitSet)
        for digit in [1, 2, 3, 4] { _ = store.passcodeTap(digit) }
        #expect(store.volumeLimitPasscode == nil, "the second entry is required")
        for digit in [1, 2, 3, 4] { _ = store.passcodeTap(digit) }
        #expect(store.volumeLimitPasscode == "1234")
        #expect(store.volumeLimitUnlocked)
        #expect(store.passcodeSession == nil)

        let reloaded = NanoOSStore(defaults: defaults)
        #expect(reloaded.volumeLimitPasscode == "1234")
        #expect(!reloaded.volumeLimitUnlocked, "a locked limit needs the code again after relaunch")
        reloaded.beginVolumeLimitPasscode(lock: false)
        for digit in [9, 9, 9, 9] { _ = reloaded.passcodeTap(digit) }
        #expect(!reloaded.volumeLimitUnlocked, "a wrong code leaves the limit locked")
        for digit in [1, 2, 3, 4] { _ = reloaded.passcodeTap(digit) }
        #expect(reloaded.volumeLimitUnlocked)

        reloaded.setVolumeLimit(2.0)
        #expect(reloaded.settings.volumeLimit == 1.0)
        reloaded.setVolumeLimit(-1.0)
        #expect(reloaded.settings.volumeLimit == 0.0)
    }

    @MainActor
    @Test("Reset keeps the screen lock, clears the volume-limit code, and applies the chosen language")
    func storeResetFlow() {
        let defaults = UserDefaults(suiteName: "NanoOnWatchReset-\(UUID().uuidString)")!
        let store = NanoOSStore(defaults: defaults)
        store.beginPasscode(.set)
        for digit in [1, 3, 5, 7] { _ = store.passcodeTap(digit) }
        for digit in [1, 3, 5, 7] { _ = store.passcodeTap(digit) }
        store.beginVolumeLimitPasscode(lock: true)
        for digit in [2, 4, 6, 8] { _ = store.passcodeTap(digit) }
        for digit in [2, 4, 6, 8] { _ = store.passcodeTap(digit) }
        store.settings.brightness = 0.5
        store.settings.groupCompilations = true
        store.settings.language = .en

        store.performReset(language: .en)
        #expect(store.settings.brightness == 1.0)
        #expect(!store.settings.groupCompilations)
        #expect(store.settings.language == .en, "the reset flow applies the language chosen after Reset")
        #expect(store.volumeLimitPasscode == nil)
        #expect(store.volumeLimitUnlocked)
        #expect(store.passcode == "1357")
        #expect(store.settings.requirePasscodeLock)
        #expect(store.navigationStack == [.settings])
    }

    @MainActor
    @Test("The contextual menu closes on navigation and never covers the lock screen")
    func contextualMenuState() {
        let defaults = UserDefaults(suiteName: "NanoOnWatchMenu-\(UUID().uuidString)")!
        let store = NanoOSStore(defaults: defaults)
        store.localLibrary = LibraryFixtures.library
        let track = store.catalog.songs[0]
        store.openContextualMenu(for: track)
        #expect(store.contextualMenu?.kind == .track(track.id))
        #expect(store.contextualMenu?.title == track.title)
        store.push(.musicAlbums(.artist(MusicCatalog.artistKey(track))))
        #expect(store.contextualMenu == nil, "a menu action dismisses the overlay")
        #expect(store.informationalOverlay == nil)

        store.openContextualMenu(for: track)
        store.showInformationalOverlay(title: "無法使用 Genius", message: "請連接 iTunes 來啟用 Genius。")
        #expect(store.informationalOverlay != nil)
        store.dismissInformationalOverlay()
        #expect(store.informationalOverlay == nil)

        store.beginPasscode(.set)
        for digit in [1, 2, 3, 4] { _ = store.passcodeTap(digit) }
        for digit in [1, 2, 3, 4] { _ = store.passcodeTap(digit) }
        store.openContextualMenu(for: track)
        store.showInformationalOverlay(title: "x", message: "y")
        store.lockScreen()
        #expect(store.contextualMenu == nil)
        #expect(store.informationalOverlay == nil)
        #expect(store.isScreenLocked)
    }

    @MainActor
    @Test("Selecting a radio station returns to the tuner and starts the radio")
    func storeRadioSelection() {
        let defaults = UserDefaults(suiteName: "NanoOnWatchRadio-\(UUID().uuidString)")!
        let store = NanoOSStore(defaults: defaults)
        store.radio.setLocalStations(RadioFixtures.stations)
        store.push(.radio)
        store.push(.radioMenu)
        store.push(.radioLocalStations)
        let station = RadioFixtures.stations[2]
        store.tuneRadio(to: station)
        #expect(store.currentRoute == .radio)
        #expect(store.radio.frequencyMHz == store.radio.frequency(of: station))
        #expect(store.radio.currentStation == station)
        #expect(store.radio.isPlaying)
        #expect(store.radio.history.isEmpty, "no song until the stream sends one")
    }

    @MainActor
    @Test("The first-run hint shows once and is remembered")
    func firstRunHint() {
        let defaults = UserDefaults(suiteName: "NanoOnWatchHint-\(UUID().uuidString)")!
        let store = NanoOSStore(defaults: defaults)
        store.maybeShowFirstRunHint()
        #expect(store.isShowingFirstRunHint)
        store.dismissFirstRunHint()
        #expect(!store.isShowingFirstRunHint)

        let reloaded = NanoOSStore(defaults: defaults)
        reloaded.maybeShowFirstRunHint()
        #expect(!reloaded.isShowingFirstRunHint, "the hint is one-time")
    }

    @MainActor
    @Test("Fitness weight and PowerSong persist")
    func fitnessSettingsPersist() {
        let defaults = UserDefaults(suiteName: "NanoOnWatchFitness-\(UUID().uuidString)")!
        let store = NanoOSStore(defaults: defaults)
        store.settings.weightKg = 72
        store.settings.powerSongID = "t1"

        let reloaded = NanoOSStore(defaults: defaults)
        #expect(reloaded.settings.weightKg == 72)
        #expect(reloaded.settings.powerSongID == "t1")
    }

    @Test("Settings saved by a build that still had stride calibration still load")
    func legacyCalibrationKeysIgnored() throws {
        let legacy = #"{"weightKg":70,"walkCalibrated":true,"walkCalibrationFactor":0.92,"runCalibrated":false,"runCalibrationFactor":1.0}"#
        let decoded = try JSONDecoder().decode(NanoSettings.self, from: Data(legacy.utf8))
        #expect(decoded.weightKg == 70)
        #expect(decoded.clockFace == NanoSettings().clockFace)
    }
}

