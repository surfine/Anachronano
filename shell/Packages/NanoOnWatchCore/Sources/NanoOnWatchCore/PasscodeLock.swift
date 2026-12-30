import Foundation

/// The 4-digit entry field shared by every passcode screen
/// (`TInitialUnlockScreenCntlr` / `TUnlockScreenCntlr` / `TCVolumeLimitPasscodeCtlr`).
///
/// SilverDB string `0x0dad0c90` ("Empty Password Field. Four values required.") fixes the
/// length at four; the User Guide (p.23) fixes the delete key behaviour: one tap removes the
/// last digit, and tapping it on an empty field leaves the screen without setting a passcode.
public struct PasscodeField: Equatable, Sendable {
    public static let length = 4

    public private(set) var digits: [Int] = []

    public init() {}

    public var count: Int { digits.count }
    public var isEmpty: Bool { digits.isEmpty }
    public var isComplete: Bool { digits.count == Self.length }
    public var code: String { digits.map(String.init).joined() }

    /// Returns `true` when the digit was accepted.
    @discardableResult
    public mutating func append(_ digit: Int) -> Bool {
        guard (0...9).contains(digit), digits.count < Self.length else { return false }
        digits.append(digit)
        return true
    }

    /// Returns `false` when the field was already empty.
    @discardableResult
    public mutating func removeLast() -> Bool {
        guard !digits.isEmpty else { return false }
        digits.removeLast()
        return true
    }

    public mutating func clear() {
        digits.removeAll()
    }
}

/// Why a passcode screen is on screen. Mirrors the RetailOS entry points:
/// `GotoEnterFirstPasscode`, `GotoUnlockpasscode`, `GotoEnterPasscodeTurnPassCodeOff`
/// and the change-passcode path behind `HandleSettingsPasscodeLockEnter`.
public enum PasscodePurpose: Sendable, Equatable {
    /// `TUnlockScreenCntlr` — the screen lock is engaged and the device is locked.
    case unlock
    /// `TInitialUnlockScreenCntlr` — no passcode exists yet (`General.RequirePasscodeLock` turned on).
    case set
    /// Settings > General > Passcode Lock > Change Passcode.
    case change
    /// Settings > General > Passcode Lock > Turn Passcode Off.
    case turnOff
    /// Settings > Music > Volume Limit > Lock Volume Limit (`TCVolumeLimitPasscodeCtlr`).
    case volumeLimitSet
    /// Volume Limit > Unlock Volume Limit (`TCVolumeLimitUnlockCtlr`).
    case volumeLimitUnlock
}

public enum PasscodeStage: Sendable, Equatable {
    /// Enter Passcode / Enter Old Passcode.
    case verifyCurrent
    /// Enter Passcode / Enter New Passcode.
    case enterNew
    /// Re-enter Passcode.
    case confirmNew
}

/// Messages shown by the entry screen. All four come from SilverDB.
public enum PasscodeMessage: Sendable, Equatable {
    /// `0x0dad0c80` "Wrong Passcode" / 密碼不正確
    case wrongPasscode
    /// `0x0dad0c81` "Try Again" / 再試一次
    case tryAgain
    /// `0x0dad0c84` "Enter a different passcode" / 輸入其他密碼
    case differentPasscode
}

/// Which SilverDB string the entry screen shows as its title.
public enum PasscodePrompt: Sendable, Equatable {
    /// `0x0dad0c7e` "Enter Passcode" / 輸入密碼
    case enterPasscode
    /// `0x0dad0c7f` "Re-enter Passcode" / 重新輸入密碼
    case reEnterPasscode
    /// `0x0dad0c82` "Enter Old Passcode" / 輸入舊的密碼
    case enterOldPasscode
    /// `0x0dad0c83` "Enter New Passcode" / 輸入新的密碼
    case enterNewPasscode

    public var stringID: UInt32 {
        switch self {
        case .enterPasscode: 0x0dad0c7e
        case .reEnterPasscode: 0x0dad0c7f
        case .enterOldPasscode: 0x0dad0c82
        case .enterNewPasscode: 0x0dad0c83
        }
    }
}

public enum PasscodeOutcome: Sendable, Equatable {
    /// Nothing finished yet; the screen stays up.
    case pending
    /// `UnlockVerified` / `SystemPasscodeVerified`
    case unlocked
    /// A new passcode was confirmed (`SystemPasscodeAccepted`).
    case set(String)
    /// The passcode was replaced.
    case changed(String)
    /// `HandleTurnPasscodeOff`
    case turnedOff
    /// The delete key was tapped on an empty field, or the screen was dismissed.
    case cancelled
}

/// One passcode entry flow: a value-type state machine, no UI, fully testable.
public struct PasscodeSession: Equatable, Sendable {
    public private(set) var purpose: PasscodePurpose
    public private(set) var stage: PasscodeStage
    public private(set) var field = PasscodeField()
    public private(set) var message: PasscodeMessage?
    /// The first entry of a set/change pair, waiting for its confirmation.
    public private(set) var pending: String?
    /// The passcode currently stored on the device, if any.
    public private(set) var current: String?

    public init(purpose: PasscodePurpose, current: String?) {
        self.purpose = purpose
        self.current = current
        switch purpose {
        case .unlock, .turnOff, .change, .volumeLimitUnlock:
            self.stage = .verifyCurrent
        case .set, .volumeLimitSet:
            self.stage = .enterNew
        }
    }

    /// Title string for the current stage.
    public var prompt: PasscodePrompt {
        switch stage {
        case .verifyCurrent:
            purpose == .change ? .enterOldPasscode : .enterPasscode
        case .enterNew:
            purpose == .change ? .enterNewPasscode : .enterPasscode
        case .confirmNew:
            .reEnterPasscode
        }
    }

    /// Tap a digit key (0...9).
    public mutating func tap(_ digit: Int) -> PasscodeOutcome {
        guard field.append(digit) else { return .pending }
        message = nil
        guard field.isComplete else { return .pending }
        let code = field.code
        switch stage {
        case .verifyCurrent:
            guard code == current else {
                field.clear()
                message = .wrongPasscode
                return .pending
            }
            switch purpose {
            case .unlock, .volumeLimitUnlock:
                field.clear()
                return .unlocked
            case .turnOff:
                field.clear()
                return .turnedOff
            case .change:
                field.clear()
                stage = .enterNew
                return .pending
            case .set, .volumeLimitSet:
                field.clear()
                return .pending
            }
        case .enterNew:
            if purpose == .change, code == current {
                // "Enter a different passcode": the new code may not repeat the old one.
                field.clear()
                message = .differentPasscode
                return .pending
            }
            pending = code
            field.clear()
            stage = .confirmNew
            return .pending
        case .confirmNew:
            guard code == pending else {
                field.clear()
                pending = nil
                stage = .enterNew
                message = .tryAgain
                return .pending
            }
            field.clear()
            let accepted = code
            pending = nil
            return purpose == .change ? .changed(accepted) : .set(accepted)
        }
    }

    /// Tap the delete key. Removes the last digit; on an empty field it leaves the screen
    /// without changing anything (User Guide p.23).
    public mutating func delete() -> PasscodeOutcome {
        message = nil
        guard field.removeLast() else { return .cancelled }
        return .pending
    }

    /// Press and hold the delete key: clears every digit and leaves the screen without
    /// setting a passcode (User Guide p.23, "持續點一下 ✕ 來清除所有數字").
    public mutating func holdDelete() -> PasscodeOutcome {
        field.clear()
        pending = nil
        message = nil
        return .cancelled
    }

    /// Dismiss the screen (e.g. right-swipe back) without changing anything.
    public mutating func cancel() -> PasscodeOutcome {
        field.clear()
        pending = nil
        message = nil
        return .cancelled
    }
}
