import NanoOnWatchCore
import SwiftUI

/// The 4-digit passcode entry screen shared by the screen lock, first-time setup, the change
/// flow and the volume-limit lock (`TUnlockScreenCntlr` / `TInitialUnlockScreenCntlr` /
/// `TCVolumeLimitPasscodeCtlr`).
///
/// Assets: the delete key is SilverImagesDB `0968` (25x20). The digit keys carry no bitmap in
/// the firmware — their records hold only the label string, a font and a click sound — so they
/// are drawn with the label font. The firmware stores no per-key coordinates, so the grid below
/// is a 3x4 layout of 80x48 keys under a 48pt title strip; see the batch notes. On a taller
/// canvas the keys grow with the height (`NanoPasscodeLayout`).
public struct PasscodeScreenView: View {
    @Bindable var store: PlayerOSStore
    @Environment(\.nanoCanvas) private var canvas

    private var layout: NanoPasscodeLayout { NanoPasscodeLayout(canvas: canvas) }
    private var keyHeight: CGFloat { CGFloat(layout.keyHeight) }

    /// `nil` in the last row marks the empty cell; the trailing one is the delete key.
    private static let keyRows: [[Int?]] = [[1, 2, 3], [4, 5, 6], [7, 8, 9], [nil, 0, nil]]

    public init(store: PlayerOSStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 0) {
                header
                    .frame(width: 240, height: 48)
                    .padding(.top, layout.topInset)
                keypad
                    .frame(width: 240, height: keyHeight * 4)
            }
        }
        .nanoScreenFrame()
        .simultaneousGesture(swipeBack)
    }

    // MARK: - Header

    private var header: some View {
        let session = store.passcodeSession
        return VStack(spacing: 5) {
            Text(headline(for: session))
                .font(.nanoBold(13))
                .foregroundStyle(session?.message == nil ? Color.white : Color(hex: 0xFF5A4A))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            slots(for: session)
        }
        .frame(width: 240, height: 48)
    }

    /// The prompt, or the SilverDB error string while one is showing.
    private func headline(for session: PasscodeSession?) -> String {
        guard let session else { return "" }
        let zh = store.settings.language == .zhTW
        if let message = session.message {
            switch message {
            case .wrongPasscode: return zh ? "密碼不正確" : "Wrong Passcode"       // 0x0dad0c80
            case .tryAgain: return zh ? "再試一次" : "Try Again"                   // 0x0dad0c81
            case .differentPasscode: return zh ? "輸入其他密碼" : "Enter a different passcode" // 0x0dad0c84
            }
        }
        switch session.prompt {
        case .enterPasscode: return zh ? "輸入密碼" : "Enter Passcode"            // 0x0dad0c7e
        case .reEnterPasscode: return zh ? "重新輸入密碼" : "Re-enter Passcode"   // 0x0dad0c7f
        case .enterOldPasscode: return zh ? "輸入舊的密碼" : "Enter Old Passcode" // 0x0dad0c82
        case .enterNewPasscode: return zh ? "輸入新的密碼" : "Enter New Passcode" // 0x0dad0c83
        }
    }

    private func slots(for session: PasscodeSession?) -> some View {
        let digits = session?.field.digits ?? []
        return HStack(spacing: 8) {
            ForEach(0..<PasscodeField.length, id: \.self) { index in
                ZStack {
                    RoundedRectangle(cornerRadius: 3)
                        .stroke(Color.white.opacity(0.55), lineWidth: 1)
                    if index < digits.count {
                        Text(String(digits[index]))
                            .font(.nanoBold(13))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 18, height: 18)
            }
        }
    }

    // MARK: - Keypad

    private var keypad: some View {
        VStack(spacing: 0) {
            ForEach(Array(Self.keyRows.enumerated()), id: \.offset) { rowIndex, row in
                HStack(spacing: 0) {
                    ForEach(Array(row.enumerated()), id: \.offset) { columnIndex, digit in
                        keyCell(row: row, column: columnIndex, digit: digit)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func keyCell(row: [Int?], column: Int, digit: Int?) -> some View {
        if let digit {
            Button {
                _ = store.passcodeTap(digit)
            } label: {
                Text(String(digit))
                    .font(.nanoBold(26))
                    .foregroundStyle(.white)
                    .frame(width: 80, height: keyHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NanoPlainStyle())
            .nanoTarget(String(digit)) { _ = store.passcodeTap(digit) }
        } else if row.count == 3, row == Self.keyRows.last, column == 2 {
            deleteKey
        } else {
            Color.clear.frame(width: 80, height: keyHeight)
        }
    }

    /// Tap removes one digit; press and hold clears everything and leaves the screen
    /// without setting a passcode (User Guide p.23).
    private var deleteKey: some View {
        let hold = LongPressGesture(minimumDuration: 0.45)
            .onEnded { _ in _ = store.passcodeHoldDelete() }
        let tap = TapGesture()
            .onEnded { _ in _ = store.passcodeDelete() }
        return NanoImage("n6_0968")
            .frame(width: 25, height: 20)
            .frame(width: 80, height: keyHeight)
            .contentShape(Rectangle())
            .gesture(hold.exclusively(before: tap))
            .nanoTarget("delete") { _ = store.passcodeDelete() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(store.settings.language == .zhTW ? "刪除" : "Delete"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { _ = store.passcodeDelete() }
            .accessibilityAction(named: Text(store.settings.language == .zhTW ? "全部清除" : "Clear All")) {
                _ = store.passcodeHoldDelete()
            }
    }

    // MARK: - Gestures

    /// Right-swipe leaves a setup/change screen. A locked screen ignores it.
    private var swipeBack: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                guard value.translation.width > 72,
                      abs(value.translation.width) > abs(value.translation.height)
                else { return }
                _ = store.passcodeCancel()
            }
    }
}
