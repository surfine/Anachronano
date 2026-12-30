import Darwin
import Foundation

/// Hardware identifiers ("iPhone18,3") → the model names shown in Settings › General ›
/// About › Model. The names follow Apple's device types (the CoreSimulator
/// `*.simdevicetype/Contents/Resources/profile.plist` of Xcode 27.2 / iOS 27.2: each
/// profile's `modelIdentifier`). An identifier not in the table is shown as it is.
public enum Nano7DeviceModel {
    public static let names: [String: String] = [
        "iPhone8,1": "iPhone 6s",
        "iPhone8,2": "iPhone 6s Plus",
        "iPhone8,4": "iPhone SE (1st generation)",
        "iPhone9,1": "iPhone 7",
        "iPhone9,2": "iPhone 7 Plus",
        "iPhone10,4": "iPhone 8",
        "iPhone10,5": "iPhone 8 Plus",
        "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS",
        "iPhone11,4": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini",
        "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd generation)",
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro",
        "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17",
        "iPhone18,4": "iPhone Air",
        "iPhone18,5": "iPhone 17e",
        "iPhone19,2": "iPhone 18 Pro",
        "iPhone19,3": "iPhone 18 Pro Max",
        "iPhone19,4": "iPhone Duo",
    ]

    /// The name for `identifier`; the identifier itself when there is no entry.
    public static func name(for identifier: String) -> String {
        let id = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        return names[id] ?? id
    }

    /// Simulator: the device it models (`SIMULATOR_MODEL_IDENTIFIER`, e.g. "iPhone18,3")
    /// rather than `uname`, which says "arm64". Device: `machine`.
    public static func identifier(environment: [String: String], machine: String) -> String {
        let sim = environment["SIMULATOR_MODEL_IDENTIFIER"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !sim.isEmpty { return sim }
        return machine.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The running device's identifier.
    public static func currentIdentifier(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        var u = utsname()
        uname(&u)
        let machine = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return identifier(environment: environment, machine: machine)
    }

    /// What About › Model shows.
    public static func currentName(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        name(for: currentIdentifier(environment: environment))
    }
}
