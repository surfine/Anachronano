import Foundation
import NanoOnWatchCore

/// 自用版的外觀（使用者要求的擴充，非韌體）：iPhone 有原機的 nano 7 畫面、只有機身的
/// 3D nano 6，以及 ClioPod 的畫面；Apple Watch 有原機的 nano 6 畫面以及 ClioPod 的畫面。
/// 所有外觀用同一套引擎。這個資料夾只編進自用版，ClioPod 的執行檔裡沒有它。
nonisolated enum AppFace: String, Codable, Sendable, CaseIterable {
    case nano, nano6, clio

    /// The faces this device offers. The iPhone's third face (nano 6) has no watch
    /// counterpart: the watch's own `.nano` already is the nano 6.
    static var choices: [AppFace] {
        #if os(watchOS)
        [.nano, .clio]
        #else
        [.nano, .nano6, .clio]
        #endif
    }

    /// The face as this device can show it: the watch treats `.nano6` as `.nano`.
    var supported: AppFace {
        #if os(watchOS)
        self == .nano6 ? .nano : self
        #else
        self
        #endif
    }

    /// The next face on this device, in `choices` order (five taps on Version, "其他外觀").
    var other: AppFace {
        let c = Self.choices
        let i = c.firstIndex(of: self) ?? 0
        return c[(i + 1) % c.count]
    }

    #if os(watchOS)
    static let nanoName = "nano 6"
    #else
    static let nanoName = "nano 7"
    #endif

    var name: String {
        switch self {
        case .nano: return Self.nanoName
        case .nano6: return "nano 6"
        case .clio: return "ClioPod"
        }
    }
}

/// Which face was chosen, and when: iPhone and Apple Watch change together, and
/// when both were changed apart the later choice counts.
nonisolated struct FaceChoice: Codable, Equatable, Sendable {
    /// The `clio.` prefix is what `WCSessionTransport` hands on.
    static let syncKey = "clio.self.face"
    static let defaultsKey = "self.face.choice"

    var face: AppFace
    var changedAt: Date

    static func load(_ defaults: UserDefaults = .standard) -> FaceChoice {
        if let saved = defaults.data(forKey: defaultsKey).flatMap(decode) { return saved }
        #if PUBLIC_EDITION && os(iOS)
        // New installs open on the ClioPod page; the nano bodies open from there.
        return FaceChoice(face: .clio, changedAt: .distantPast)
        #else
        // Never chosen: the nano, as before the faces could change.
        return FaceChoice(face: .nano, changedAt: .distantPast)
        #endif
    }

    func save(_ defaults: UserDefaults = .standard) { defaults.set(payload, forKey: Self.defaultsKey) }

    var payload: Data? { try? JSONEncoder().encode(self) }

    static func decode(_ data: Data) -> FaceChoice? {
        guard let c = try? JSONDecoder().decode(FaceChoice.self, from: data) else { return nil }
        // The watch cannot show the iPhone's third face; its own nano is the nano 6.
        return FaceChoice(face: c.face.supported, changedAt: c.changedAt)
    }
}

/// The few words of the switch itself, for the pages of both faces. The
/// wording comes from the String Catalog, so it follows the app's language:
/// English, Traditional Chinese or Simplified Chinese.
@MainActor
enum FaceText {
    static var appearance: String { String(localized: "Appearance") }
}
