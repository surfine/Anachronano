#if NANO_QEMU
import Foundation
import Observation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WebKit

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// nano 7 apps served from Documents/NanoQEMU/apps. Every change goes to the
/// running iPod at once.
@MainActor
@Observable
final class NanoApps {
    static let shared = NanoApps()
    static let limit = 64

    struct Item: Identifiable, Hashable {
        var id: String { folder }
        let folder: String
        let title: String
        let imported: Bool
        let bundled: Bool
    }

    enum Status { case idle, working, done, away, failed }
    enum Issue: LocalizedError {
        case incompatible, newer, full, conflict
        var errorDescription: String? {
            switch self {
            case .incompatible: String(localized: "This app is damaged or doesn't run on iPod nano 7.", table: "SelfEdition")
            case .newer: String(localized: "This app needs a newer version of NanoApps.", table: "SelfEdition")
            case .full: String(localized: "iPod holds up to 64 apps. Turn one off, then try again.", table: "SelfEdition")
            case .conflict: String(localized: "This app conflicts with one already on iPod.", table: "SelfEdition")
            }
        }
    }

    private(set) var items: [Item] = []
    private(set) var enabled: Set<String> = []
    private(set) var usesDiskApps = false
    private(set) var problem: String?
    private(set) var status = Status.idle
    /// The disk has apps of its own to go back to.
    private(set) var canUseDisk = false
    @ObservationIgnored private var icons: [String: UIImage] = [:]
    @ObservationIgnored private var sending: Task<Void, Never>?
    @ObservationIgnored private var launch: String?

    private static let modeKey = "nanoQEMU.apps.mode"
    private static let autobootKey = "nanoQEMU.apps.autobootSettled"
    private static let enabledKey = "nanoQEMU.apps.enabled"
    private static let pendingEnabledKey = "nanoQEMU.apps.pendingEnabled"
    private static let pendingModeKey = "nanoQEMU.apps.pendingMode"
    private static let defaultsOn = [
        "Contacts", "Calendar", "Reminders", "Notes", "Calculator", "Chess",
        "Solitaire", "Sudoku", "Snake", "G2048", "Minesweeper", "Paint",
    ]

    private init() { refresh() }


    var managed: Bool { resolvedMode() == "on" }

    static var folder: URL { NanoQEMUEngine.folder(for: "nano7") }
    static var live: URL { folder.appending(path: "apps", directoryHint: .isDirectory) }
    static var custom: URL { folder.appending(path: "apps-custom", directoryHint: .isDirectory) }
    static var staging: URL { folder.appending(path: "apps-staging", directoryHint: .isDirectory) }
    static var disk: URL { folder.appending(path: "disk", directoryHint: .isDirectory) }
    static var nand: URL { folder.appending(path: "nand.n7pg") }

    /// The live tree path, or nil to leave NANO7_APPS unset. Called before QEMU starts.
    static func prepareForLaunch() -> String? {
        shared.applyPending()
        return shared.prepare()
    }

    private func prepare() -> String? {
        guard managed else {
            unsetenv("NANO7_APPS")
            return nil
        }
        // Without a resident (bundled or copied from the disk) there is no
        // managed list to build; the iPod runs the apps on its disk instead.
        guard FileManager.default.fileExists(atPath: residentSource().path) else {
            UserDefaults.standard.set("off", forKey: Self.modeKey)
            refresh()
            unsetenv("NANO7_APPS")
            return nil
        }
        // Settled once: reading the disk into Files later must not change it.
        UserDefaults.standard.set("on", forKey: Self.modeKey)
        if UserDefaults.standard.stringArray(forKey: Self.enabledKey) == nil {
            storeCommitted(committedEnabled())
        }
        do {
            try materializeLive()
            if !UserDefaults.standard.bool(forKey: Self.autobootKey) { followAutobootSetting() }
            return Self.live.path
        } catch {
            problem = ft("Couldn't prepare the app list. Open Apps, check the selection, then try again.")
            return nil
        }
    }

    /// The disk image can still hold /iOS/.autoboot after Files turned it off.
    /// iOS then starts at power on only if Files says so, or if it is chosen
    /// again inside the iOS app, which removes this mark.
    func followAutobootSetting() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: Self.disk.path) else { return }
        let mark = Self.live.appending(path: ".no-autoboot")
        try? fm.createDirectory(at: Self.live, withIntermediateDirectories: true)
        if fm.fileExists(atPath: Self.disk.appending(path: "iOS/.autoboot").path) {
            try? fm.removeItem(at: mark)
        } else {
            try? Data().write(to: mark)
        }
        UserDefaults.standard.set(true, forKey: Self.autobootKey)
    }

    /// Before iPod restarts on a disk just written from Files.
    func diskApplied() {
        followAutobootSetting()
        if FileManager.default.fileExists(atPath: Self.disk.appending(path: "iOS/.autoboot").path) {
            ensure(["iOS"])
        }
        let engine = NanoQEMUEngine.shared
        guard engine.takesApps, let folder = prepare() else { return }
        engine.appsBeforeReload(folder)
    }

    /// Turn on bundled apps by folder stem. No-op when the iPod is using disk apps.
    func ensure(_ names: [String]) {
        refresh()
        guard managed else { return }
        let known = Set(bundledFolders() + customFolders())
        let next = enabled.union(names.map(Self.folderName).filter(known.contains))
        if next != enabled {
            storeCommitted(Array(next))
            refresh()
            send(stay: false)
        }
    }

    func refresh() {
        usesDiskApps = resolvedMode() != "on"
        enabled = Set(committedEnabled())
        canUseDisk = automaticMode() == "off"
        items = catalog()
    }

    func setEnabled(_ folder: String, _ on: Bool) {
        guard managed else { return }
        var next = enabled
        if on {
            guard next.contains(folder) || next.count < Self.limit else {
                problem = Issue.full.errorDescription
                return
            }
            next.insert(folder)
        } else {
            next.remove(folder)
        }
        commit(next)
    }

    func chooseManagedApps() {
        do {
            try takeOver()
            commit(enabled)
        } catch {
            problem = ft("Couldn't copy the apps from the iPod disk. Try again.")
        }
    }

    private func takeOver() throws {
        if UserDefaults.standard.stringArray(forKey: Self.enabledKey) == nil {
            if diskHasApps() { try seedFromDisk() } else { storeCommitted(Self.defaultFolders()) }
        }
        UserDefaults.standard.set("on", forKey: Self.modeKey)
        refresh()
    }

    func useDiskApps() {
        UserDefaults.standard.set("off", forKey: Self.modeKey)
        refresh()
        send()
    }

    /// Takes in the apps a project brought to the disk, so they also run on
    /// firmware without a NanoApps loader.
    func adoptProjectApps() {
        let fm = FileManager.default
        let diskApps = Self.disk.appending(path: "Apps", directoryHint: .isDirectory)
        let found = Self.nanoapps(in: diskApps)
        let resident = Self.disk.appending(path: "Library/resident.hbapp")
        let bundled = Self.residentVersion(Self.bundledResident) ?? 0
        guard !found.isEmpty else {
            // A layout from before .nanoapp folders needs the disk itself.
            if managed {
                UserDefaults.standard.set("off", forKey: Self.modeKey)
                refresh()
                Task { _ = await NanoQEMUEngine.shared.appsControl(0) }
            }
            return
        }
        do {
            try fm.createDirectory(at: Self.custom, withIntermediateDirectories: true)
            if (Self.residentVersion(resident) ?? 0) > bundled {
                try Self.copyFile(resident, to: Self.custom.appending(path: "resident.hbapp"))
            }
            let known = Set(bundledFolders())
            for folder in found {
                let source = diskApps.appending(path: folder, directoryHint: .isDirectory)
                let dest = Self.custom.appending(path: folder, directoryHint: .isDirectory)
                if known.contains(folder), Self.sameFile(source.appending(path: "manifest.napp"),
                                                         Self.bundledApps.appending(path: "\(folder)/manifest.napp")) { continue }
                try Self.syncTree(source, to: dest)
                icons[folder] = nil
            }
            try takeOver()
            storeCommitted(Array(enabled.union(found).sorted().prefix(Self.limit)))
            refresh()
            send(stay: false)
        } catch {
            problem = ft("Couldn't copy the apps from the iPod disk. Try again.")
        }
    }

    @discardableResult
    func importApp(from source: URL) throws -> Item {
        let granted = source.startAccessingSecurityScopedResource()
        defer { if granted { source.stopAccessingSecurityScopedResource() } }
        if source.pathExtension.lowercased() == "zip" {
            guard (try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 64 << 20 else {
                throw NanoFiles.Issue.tooLarge
            }
            return try install(zip: Data(contentsOf: source, options: .mappedIfSafe))
        }
        return try install { stage in
            try NanoFiles.check(source, in: source)
            let bundle = stage.appending(path: try NanoFiles.name(source.lastPathComponent), directoryHint: .isDirectory)
            if bundle.pathExtension.lowercased() != "nanoapp" { throw NanoFiles.Issue.invalid }
            try NanoFiles.verifyTree(source, excluding: stage)
            try FileManager.default.copyItem(at: source, to: bundle)
            try NanoFiles.validate(bundle)
            return bundle
        }
    }

    @discardableResult
    func install(zip: Data) throws -> Item {
        try install { try NanoFiles.unpack(zip, into: $0, extras: true) }
    }

    private func install(_ unpack: (URL) throws -> URL) throws -> Item {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.custom, withIntermediateDirectories: true)
        let stage = Self.folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let bundle = try unpack(stage)
        let new = try Self.manifest(of: bundle, resident: Self.residentVersion(residentSource()) ?? 0, verify: true)

        if !managed { try takeOver() }
        var next = enabled
        var folder = String(bundle.lastPathComponent.dropLast(8)) + ".nanoapp"
        if folder == "App.nanoapp" { folder = ((try? NanoFiles.name(new.name)) ?? String(new.sbid.dropFirst(3))) + ".nanoapp" }
        for other in Set(bundledFolders() + customFolders()) {
            guard let url = sourceApp(other), let old = try? Self.manifest(of: url, resident: .max, verify: false) else { continue }
            if old.sbid == new.sbid {
                // The same app under another name replaces the one here.
                folder = other
            } else if other.lowercased() == folder.lowercased() {
                throw Issue.conflict
            } else if next.contains(other), old.appID == new.appID || old.name == new.name {
                throw Issue.conflict
            }
        }
        guard next.contains(folder) || next.count < Self.limit else { throw Issue.full }
        let dest = Self.custom.appending(path: folder, directoryHint: .isDirectory)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: bundle, to: dest)
        let brought = stage.appending(path: "Data", directoryHint: .isDirectory)
        try? fm.removeItem(at: Self.extras(folder))
        if fm.fileExists(atPath: brought.path) {
            try fm.createDirectory(at: Self.custom.appending(path: "Data"), withIntermediateDirectories: true)
            try fm.moveItem(at: brought, to: Self.extras(folder))
        }
        icons[folder] = nil
        next.insert(folder)
        commit(next)
        return item(folder, imported: true, bundled: bundledFolders().contains(folder))
    }

    func open(_ folder: String) {
        guard let url = sourceApp(folder),
              let m = try? Self.manifest(of: url, resident: .max, verify: false) else { return }
        launch = m.sbid
        send(home: true)
    }

    func showHome() { send(home: true) }

    func deleteImported(_ folder: String) throws {
        let dest = Self.custom.appending(path: folder, directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try? FileManager.default.removeItem(at: Self.extras(folder))
        icons[folder] = nil
        var next = enabled
        if !bundledFolders().contains(folder) { next.remove(folder) }
        commit(next)
    }

    func clearProblem() { problem = nil }

    // MARK: - Sending to iPod

    private func commit(_ next: Set<String>) {
        storeCommitted(Array(next))
        refresh()
        send()
    }

    private func send(home: Bool = false, stay: Bool = true) {
        sending?.cancel()
        let engine = NanoQEMUEngine.shared
        guard engine.takesApps || engine.holdsApps else {
            // The next start reads the list.
            launch = nil
            status = .idle
            return
        }
        status = .working
        sending = Task {
            try? await Task.sleep(for: .milliseconds(home ? 0 : 350))
            while engine.holdsApps, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)) }
            guard !Task.isCancelled else { return }
            let folder = prepare()
            if folder != nil, let launch {
                try? launch.write(to: Self.live.appending(path: "Apps/.autolaunch"), atomically: true, encoding: .utf8)
            }
            launch = nil
            nano_qemu_bridge_wake()
            var code = await engine.appsControl(stay ? 3 : 0, folder: folder)
            var restarted = false, presses = 0, waited = 0
            while !Task.isCancelled {
                switch code {
                case 4 where !restarted:
                    restarted = true
                    while engine.holdsApps, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)) }
                    guard !Task.isCancelled else { return }
                    guard await engine.appsControl(2) != 0 else { status = .failed; return }
                    if folder == nil { status = .done; return }
                    code = 1
                case 1:
                    waited += 1
                    if waited > 400 { status = .away; return }
                case 3:
                    guard home, presses < 3 else {
                        status = .away
                        // Clears itself once iPod is back on Home.
                        while !Task.isCancelled {
                            try? await Task.sleep(for: .seconds(1))
                            let now = await engine.appsControl(1)
                            guard !Task.isCancelled else { return }
                            if now == 2 { status = .done; return }
                            if now < 0 || now == 4 { status = .failed; return }
                        }
                        return
                    }
                    presses += 1
                    engine.tap(0)
                    try? await Task.sleep(for: .seconds(1.5))
                case 0 where engine.holdsApps:
                    break
                case 0 where !engine.takesApps:
                    status = .idle
                    return
                case 0, 2:
                    status = .done
                    return
                default:
                    status = .failed
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                code = await engine.appsControl(1)
            }
        }
    }

    /// Edits an earlier version left for the next launch.
    private func applyPending() {
        if let mode = UserDefaults.standard.string(forKey: Self.pendingModeKey) {
            if mode == "auto" { UserDefaults.standard.removeObject(forKey: Self.modeKey) }
            else { UserDefaults.standard.set(mode, forKey: Self.modeKey) }
            UserDefaults.standard.removeObject(forKey: Self.pendingModeKey)
        }
        if let pending = UserDefaults.standard.stringArray(forKey: Self.pendingEnabledKey) {
            storeCommitted(pending)
            UserDefaults.standard.removeObject(forKey: Self.pendingEnabledKey)
        }
        try? FileManager.default.removeItem(at: Self.staging)
        refresh()
    }

    private func materializeLive() throws {
        let fm = FileManager.default
        let liveApps = Self.live.appending(path: "Apps", directoryHint: .isDirectory)
        try fm.createDirectory(at: liveApps, withIntermediateDirectories: true)
        try fm.createDirectory(at: Self.live.appending(path: "Library", directoryHint: .isDirectory),
                               withIntermediateDirectories: true)
        let enabled = committedEnabled()
        for folder in enabled {
            guard let source = sourceApp(folder) else { continue }
            try Self.syncTree(source, to: liveApps.appending(path: folder, directoryHint: .isDirectory))
        }
        let keep = Set(enabled)
        if let existing = try? fm.contentsOfDirectory(atPath: liveApps.path) {
            for item in existing where !keep.contains(item) {
                try fm.removeItem(at: liveApps.appending(path: item))
            }
        }
        try Self.syncFile(residentSource(), to: Self.live.appending(path: "Library/resident.hbapp"))
        try materializeExtras(enabled)
    }

    /// The /Data files an app's package brought.
    private static func extras(_ folder: String) -> URL {
        custom.appending(path: "Data/\(folder)", directoryHint: .isDirectory)
    }

    private func materializeExtras(_ enabled: [String]) throws {
        let fm = FileManager.default
        let liveData = Self.live.appending(path: "Data", directoryHint: .isDirectory)
        var keep = Set<String>()
        for folder in enabled {
            let from = Self.extras(folder)
            for name in (try? fm.contentsOfDirectory(atPath: from.path)) ?? [] where keep.insert(name).inserted {
                let source = from.appending(path: name), dest = liveData.appending(path: name)
                // Cloned whole: a package can bring thousands of files.
                let stamp = { (u: URL) in (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
                if fm.fileExists(atPath: dest.path) {
                    if let a = stamp(source), a == stamp(dest) { continue }
                    try fm.removeItem(at: dest)
                }
                try fm.createDirectory(at: liveData, withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: dest)
                try Self.preserveDate(from: source, to: dest)
            }
        }
        for name in (try? fm.contentsOfDirectory(atPath: liveData.path)) ?? [] where !keep.contains(name) {
            try fm.removeItem(at: liveData.appending(path: name))
        }
    }

    // MARK: - Mode and selection

    private func resolvedMode() -> String {
        UserDefaults.standard.string(forKey: Self.modeKey) ?? automaticMode()
    }

    private func automaticMode() -> String {
        // Nothing to manage: the app ships no bundled apps, so the built-in apps
        // on the iPod disk stay in use until the user chooses to manage them.
        guard FileManager.default.fileExists(atPath: Self.bundledResident.path) else { return "off" }
        if diskHasApps() { return "off" }
        if Self.size(of: Self.nand) > 1_000_000_000 { return "off" }
        return "on"
    }

    private func committedEnabled() -> [String] {
        if let saved = UserDefaults.standard.stringArray(forKey: Self.enabledKey) { return saved }
        if resolvedMode() == "on" || automaticMode() == "on" { return Self.defaultFolders() }
        return []
    }

    private func storeCommitted(_ folders: [String]) {
        UserDefaults.standard.set(folders.sorted(), forKey: Self.enabledKey)
    }

    private static func defaultFolders() -> [String] {
        defaultsOn.map(folderName)
    }

    private static func folderName(_ stem: String) -> String {
        stem.hasSuffix(".nanoapp") ? stem : stem + ".nanoapp"
    }

    // MARK: - Catalog

    private func catalog() -> [Item] {
        var seen = Set<String>()
        var list: [Item] = []
        for folder in customFolders() {
            seen.insert(folder)
            list.append(item(folder, imported: true, bundled: bundledFolders().contains(folder)))
        }
        for folder in bundledFolders() where !seen.contains(folder) {
            list.append(item(folder, imported: false, bundled: true))
        }
        return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func item(_ folder: String, imported: Bool, bundled: Bool) -> Item {
        let url = sourceApp(folder) ?? Self.custom.appending(path: folder)
        let title = Self.displayName(of: url) ?? String(folder.dropLast(folder.hasSuffix(".nanoapp") ? 8 : 0))
        return Item(folder: folder, title: title, imported: imported, bundled: bundled)
    }

    private func bundledFolders() -> [String] {
        Self.nanoapps(in: Self.bundledApps)
    }

    private func customFolders() -> [String] {
        Self.nanoapps(in: Self.custom)
    }

    private func sourceApp(_ folder: String) -> URL? {
        let custom = Self.custom.appending(path: folder, directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: custom.path) { return custom }
        let bundled = Self.bundledApps.appending(path: folder, directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        return nil
    }

    private func residentSource() -> URL {
        // An older resident from the disk can't take apps while iPod runs.
        let custom = Self.custom.appending(path: "resident.hbapp")
        if let v = Self.residentVersion(custom), v > (Self.residentVersion(Self.bundledResident) ?? 0) { return custom }
        return Self.bundledResident
    }

    private static var bundledRoot: URL {
        (Bundle.main.resourceURL ?? URL(fileURLWithPath: "/")).appending(path: "NanoApps", directoryHint: .isDirectory)
    }
    private static var bundledApps: URL { bundledRoot.appending(path: "Apps", directoryHint: .isDirectory) }
    private static var bundledResident: URL { bundledRoot.appending(path: "Library/resident.hbapp") }

    private func diskHasApps() -> Bool {
        !Self.nanoapps(in: Self.disk.appending(path: "Apps", directoryHint: .isDirectory)).isEmpty
    }

    private func seedFromDisk() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.custom, withIntermediateDirectories: true)
        let diskApps = Self.disk.appending(path: "Apps", directoryHint: .isDirectory)
        let bundled = Set(bundledFolders())
        var enabled: [String] = []
        for folder in Self.nanoapps(in: diskApps) {
            enabled.append(folder)
            if !bundled.contains(folder) {
                let dest = Self.custom.appending(path: folder, directoryHint: .isDirectory)
                if !fm.fileExists(atPath: dest.path) {
                    try Self.copyTree(diskApps.appending(path: folder, directoryHint: .isDirectory), to: dest)
                }
            }
        }
        storeCommitted(enabled)
        let diskResident = Self.disk.appending(path: "Library/resident.hbapp")
        if fm.fileExists(atPath: diskResident.path) {
            try Self.copyFile(diskResident, to: Self.custom.appending(path: "resident.hbapp"))
        }
    }

    // MARK: - Files

    private static func word(_ d: Data, _ at: Int) -> UInt32 {
        d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) }.littleEndian
    }

    private static func residentVersion(_ url: URL) -> UInt32? {
        guard let d = try? Data(contentsOf: url), d.count > 48, word(d, d.count - 20) == 0x5256_4248,
              d.range(of: Data("/Apps/.autolaunch".utf8)) != nil else { return nil }
        return word(d, d.count - 8)
    }

    private struct Manifest {
        let sbid: String, name: String, appID: UInt32
    }

    private static func fnv(_ d: Data) -> UInt32 {
        d.withUnsafeBytes { b in
            var h: UInt32 = 0x811c_9dc5
            for x in b { h = (h ^ UInt32(x)) &* 0x0100_0193 }
            return h
        }
    }

    /// The checks the resident makes before it shows an app.
    private static func manifest(of app: URL, resident: UInt32, verify: Bool) throws -> Manifest {
        guard let d = try? Data(contentsOf: app.appending(path: "manifest.napp")),
              (88...(64 << 10)).contains(d.count), word(d, 0) == 0x504e_4248, word(d, 4) == 1,
              word(d, 8) == 2, word(d, 12) == 0x10102, Int(word(d, 20)) == d.count - 36,
              word(d, 36) == 0x5041_4248, app.lastPathComponent.utf8.count < 64
        else { throw Issue.incompatible }
        func text(_ at: Int) throws -> String {
            let start = 36 + Int(word(d, 36 + at))
            guard start < d.count, let end = d[start...].firstIndex(of: 0), end > start, end - start < 24,
                  let s = String(data: d[start..<end], encoding: .ascii) else { throw Issue.incompatible }
            return s
        }
        let m = Manifest(sbid: try text(36), name: try text(40), appID: word(d, 44))
        guard m.sbid.hasPrefix("hb.") else { throw Issue.incompatible }
        guard verify else { return m }
        guard word(d, 16) <= resident else { throw Issue.newer }
        guard let code = try? Data(contentsOf: app.appending(path: "app.hbapp")),
              let icon = try? Data(contentsOf: app.appending(path: "icon.bin")),
              code.count >= 24, code.count == Int(word(d, 24)), icon.count == 112 * 112 * 4 + 32,
              word(code, 0) == 0x314c_5248, 24 + Int(word(code, 8)) + 4 * Int(word(code, 16)) == code.count,
              fnv(code) == word(d, 28), fnv(icon) == word(d, 32)
        else { throw Issue.incompatible }
        return m
    }

    private static func nanoapps(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".nanoapp") && !$0.hasPrefix(".") }
            .sorted()
    }

    private static func displayName(of app: URL) -> String? {
        let url = app.appending(path: "manifest.napp")
        guard let data = try? Data(contentsOf: url), data.count > 24 else { return nil }
        guard let range = data.range(of: Data(" rtS".utf8)) else { return nil }
        let start = range.upperBound
        guard start + 24 <= data.count else { return nil }
        func u32(_ offset: Int) -> UInt32 {
            data.subdata(in: offset..<offset+4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
        }
        guard u32(start) == 1, u32(start + 4) == 1, u32(start + 8) == 28 else { return nil }
        let length = Int(u32(start + 20))
        let nameAt = start + 24
        guard length > 0, length <= 64, nameAt + length <= data.count else { return nil }
        let raw = data.subdata(in: nameAt..<nameAt+length)
        let trimmed = raw.split(separator: 0).first ?? raw
        guard let name = String(data: Data(trimmed), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    func icon(for folder: String) -> UIImage? {
        if let image = icons[folder] { return image }
        let image = sourceApp(folder).flatMap { Self.decodeIcon($0.appending(path: "icon.bin")) }
        icons[folder] = image
        return image
    }

    /// icon.bin: 32-byte header, then 112×112 BGRA pixels.
    private static func decodeIcon(_ url: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: url), data.count >= 32 + 112 * 112 * 4 else { return nil }
        let pixels = data.subdata(in: 32..<32 + 112 * 112 * 4)
        var rgba = Data(count: 112 * 112 * 4)
        rgba.withUnsafeMutableBytes { dest in
            pixels.withUnsafeBytes { src in
                let s = src.bindMemory(to: UInt8.self)
                let d = dest.bindMemory(to: UInt8.self)
                for i in stride(from: 0, to: 112 * 112 * 4, by: 4) {
                    d[i] = s[i + 2]
                    d[i + 1] = s[i + 1]
                    d[i + 2] = s[i]
                    d[i + 3] = s[i + 3]
                }
            }
        }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(width: 112, height: 112, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: 112 * 4, space: cs,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true,
                                  intent: .defaultIntent)
        else { return nil }
        return UIImage(cgImage: image)
    }

    private static func copyTree(_ source: URL, to dest: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        for item in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey]) {
            let target = dest.appending(path: item.lastPathComponent)
            if try item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try copyTree(item, to: target)
            } else {
                try copyFile(item, to: target)
            }
        }
        try preserveDate(from: source, to: dest)
    }

    private static func copyFile(_ source: URL, to dest: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.copyItem(at: source, to: dest)
        try preserveDate(from: source, to: dest)
    }

    private static func syncTree(_ source: URL, to dest: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dest.path) {
            try copyTree(source, to: dest)
            return
        }
        let sourceNames = Set(try fm.contentsOfDirectory(atPath: source.path))
        for name in try fm.contentsOfDirectory(atPath: dest.path) where !sourceNames.contains(name) {
            try fm.removeItem(at: dest.appending(path: name))
        }
        for item in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey]) {
            let target = dest.appending(path: item.lastPathComponent)
            if try item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try syncTree(item, to: target)
            } else {
                try syncFile(item, to: target)
            }
        }
    }

    private static func syncFile(_ source: URL, to dest: URL) throws {
        if FileManager.default.fileExists(atPath: dest.path), sameFile(source, dest) { return }
        try copyFile(source, to: dest)
    }

    private static func sameFile(_ a: URL, _ b: URL) -> Bool {
        let size = { (u: URL) in (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize }
        return size(a) == size(b) && FileManager.default.contentsEqual(atPath: a.path, andPath: b.path)
    }

    private static func preserveDate(from source: URL, to dest: URL) throws {
        if let date = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: dest.path)
        }
    }

    private static func size(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

private struct AppsSearch: ViewModifier {
    let on: Bool
    @Binding var query: String
    func body(content: Content) -> some View {
        if on { content.searchable(text: $query, prompt: ft("Search")) } else { content }
    }
}

struct NanoAppsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apps = NanoApps.shared
    @State private var query = ""
    @State private var picking = false
    @State private var store = false
    @State private var confirmDisk = false
    @State private var removing: NanoApps.Item?
    @State private var problem: String?

    private var visible: [NanoApps.Item] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return apps.items }
        return apps.items.filter { $0.title.localizedStandardContains(q) || $0.folder.localizedStandardContains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                #if !APP_STORE_BUILD
                if query.isEmpty {
                    Section {
                        Button { store = true } label: {
                            Label(ft("Find More Apps"), systemImage: "bag")
                        }
                    } footer: {
                        if apps.usesDiskApps { Text(ft("This iPod uses the apps already on its disk.")) }
                    }
                }
                #endif
                if apps.usesDiskApps {
                    Section {
                        Button(ft("Choose Apps")) { apps.chooseManagedApps() }
                    }
                } else {
                    Section {
                        ForEach(visible) { item in
                            Toggle(isOn: Binding(
                                get: { apps.enabled.contains(item.folder) },
                                set: { apps.setEnabled(item.folder, $0) }
                            )) {
                                Label { Text(item.title) } icon: { NanoAppIcon(folder: item.folder) }
                            }
                            .swipeActions(edge: .leading) {
                                if apps.enabled.contains(item.folder) {
                                    Button(ft("Open")) { open(item.folder) }.tint(.accentColor)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if item.imported {
                                    Button(ft("Delete"), role: .destructive) { removing = item }
                                }
                            }
                            .contextMenu {
                                if apps.enabled.contains(item.folder) {
                                    Button(ft("Open on iPod"), systemImage: "arrow.up.forward.app") { open(item.folder) }
                                }
                                if item.imported {
                                    Button(ft("Delete"), systemImage: "trash", role: .destructive) { removing = item }
                                }
                            }
                        }
                    }
                    if query.isEmpty && apps.canUseDisk {
                        Section {
                            Button(ft("Use Apps on the Disk")) { confirmDisk = true }
                                .confirmationDialog(ft("Use the apps on the disk?"), isPresented: $confirmDisk, titleVisibility: .visible) {
                                    Button(ft("Use and Restart")) { apps.useDiskApps(); dismiss() }
                                } message: {
                                    Text(ft("iPod restarts. Apps you got here stay in this list for later."))
                                }
                        }
                    }
                }
            }
            .overlay { if !query.isEmpty && visible.isEmpty && !apps.usesDiskApps { ContentUnavailableView.search(text: query) } }
            .safeAreaInset(edge: .bottom) { NanoAppsStatus() }
            .navigationTitle(ft("Apps"))
            .navigationBarTitleDisplayMode(.inline)
            #if !APP_STORE_BUILD
            .navigationDestination(isPresented: $store) { NanoStoreView() }
            #endif
            .modifier(AppsSearch(on: !apps.usesDiskApps, query: $query))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(ft("Import App"), systemImage: "plus") { picking = true }
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder, .zip, .package]) { result in
                do { try apps.importApp(from: result.get()) }
                catch { problem = (error as? LocalizedError)?.errorDescription ?? ft("Couldn't add that app. Choose a .nanoapp folder or a ZIP that contains one.") }
            }
            .confirmationDialog(ft("Delete this imported app?"), isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }
            ), titleVisibility: .visible, presenting: removing) { item in
                Button(ft("Delete"), role: .destructive) {
                    do { try apps.deleteImported(item.folder) }
                    catch { problem = ft("Couldn't delete that app. Try again.") }
                }
                Button(ft("Cancel"), role: .cancel) {}
            }
            .alert(ft("Couldn't finish"), isPresented: Binding(
                get: { problem != nil || apps.problem != nil },
                set: { if !$0 { problem = nil; apps.clearProblem() } }
            )) {
                Button(ft("OK")) {}
            } message: {
                Text(problem ?? apps.problem ?? "")
            }
            .onAppear { apps.refresh() }
        }
    }

    private func open(_ folder: String) {
        apps.open(folder)
        BodyFirmware.shared.sheet = nil
    }
}

private struct NanoAppsStatus: View {
    private var apps: NanoApps { .shared }
    var body: some View {
        switch apps.status {
        case .away:
            HStack {
                Text(ft("Changes appear when iPod returns to the Home Screen."))
                    .font(.footnote)
                Spacer()
                Button(ft("Go Home")) { apps.showHome(); BodyFirmware.shared.sheet = nil }
                    .buttonStyle(.bordered)
            }
            .padding()
            .background(.bar)
        case .failed:
            Text(ft("iPod couldn't update its apps. Restart iPod, then try again."))
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .background(.bar)
        default:
            EmptyView()
        }
    }
}

private struct NanoAppIcon: View {
    let folder: String
    var size: CGFloat = 29
    var body: some View {
        if let image = NanoApps.shared.icon(for: folder) {
            Image(uiImage: image)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size / 4, style: .continuous))
        } else {
            Image(systemName: "app")
                .frame(width: size, height: size)
        }
    }
}

#if !APP_STORE_BUILD
// MARK: - napps.store

/// The store's own site. The visitor passes its download check there, and the
/// package it hands over is installed instead of saved.
@MainActor
@Observable
final class NanoStore: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static let home = URL(string: "https://napps.store/#featured")!
    enum Phase: Equatable { case idle, installing, installed(NanoApps.Item), failed(String) }

    private(set) var phase = Phase.idle
    private(set) var loading = true
    private(set) var unreachable = false
    @ObservationIgnored let web: WKWebView
    @ObservationIgnored private var incoming = Data()
    #if DEBUG
    static weak var debug: NanoStore?
    func run(_ js: String) async -> String {
        do { return "\(try await web.callAsyncJavaScript(js, contentWorld: .page) ?? "nil")" }
        catch { return "error \(error)" }
    }
    #endif

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.applicationNameForUserAgent = "Version/27.0 Mobile/15E148 Safari/604.1"
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        let words = [ft("Get"), ft("Getting…"), ft("Added")]
        let json = String(data: (try? JSONEncoder().encode(words)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        config.userContentController.addUserScript(WKUserScript(
            source: "(\(Self.script))(\(json));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        config.userContentController.add(Relay(self), name: "nanoStore")
        web.navigationDelegate = self
        web.uiDelegate = self
        web.allowsBackForwardNavigationGestures = true
        #if DEBUG
        Self.debug = self
        #endif
        load()
    }

    func load() {
        unreachable = false
        loading = true
        web.load(URLRequest(url: web.url ?? Self.home))
    }

    private final class Relay: NSObject, WKScriptMessageHandler {
        weak var store: NanoStore?
        init(_ store: NanoStore) { self.store = store }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            store?.userContentController(controller, didReceive: message)
        }
    }

    private static func ours(_ url: URL?) -> Bool {
        url?.scheme == "https" && (url?.host() == "napps.store" || url?.host() == "www.napps.store")
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let origin = message.frameInfo.securityOrigin
        guard message.frameInfo.isMainFrame, origin.protocol == "https",
              origin.host == "napps.store" || origin.host == "www.napps.store",
              let body = message.body as? [String: String] else { return }
        switch body["step"] {
        case "begin":
            incoming = Data()
            phase = .installing
        case "part":
            guard phase == .installing else { return }
            guard let part = body["data"].flatMap({ Data(base64Encoded: $0) }), incoming.count + part.count <= 64 << 20 else {
                incoming = Data()
                phase = .failed(NanoApps.Issue.incompatible.errorDescription ?? "")
                return
            }
            incoming.append(part)
        case "end":
            guard phase == .installing else { return }
            let zip = incoming
            incoming = Data()
            do {
                phase = .installed(try NanoApps.shared.install(zip: zip))
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch {
                let text = (error as? NanoApps.Issue)?.errorDescription ?? NanoApps.Issue.incompatible.errorDescription ?? ""
                phase = .failed(text)
                web.evaluateJavaScript("window.nanoStoreFailed && window.nanoStoreFailed()", in: nil, in: .page)
            }
        case "fail":
            incoming = Data()
            phase = .failed(ft("The download didn't finish. Try again."))
        default: break
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        let url = action.request.url
        guard action.targetFrame?.isMainFrame ?? true else { return .allow }
        if Self.ours(url) || url?.scheme == "about" { return .allow }
        if let url, url.scheme == "https" || url.scheme == "http" { await UIApplication.shared.open(url) }
        return .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if Self.ours(action.request.url) { webView.load(action.request) }
        else if let url = action.request.url, url.scheme == "https" || url.scheme == "http" { UIApplication.shared.open(url) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard let top = webView.window?.rootViewController else { return false }
        var host = top
        while let next = host.presentedViewController { host = next }
        return await withCheckedContinuation { c in
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: ft("Cancel"), style: .cancel) { _ in c.resume(returning: false) })
            alert.addAction(UIAlertAction(title: ft("OK"), style: .default) { _ in c.resume(returning: true) })
            host.present(alert, animated: true)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loading = false }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { load() }

    private func failed(_ error: Error) {
        let e = error as NSError
        if e.code == NSURLErrorCancelled || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }
        loading = false
        unreachable = true
    }

    private static let script = #"""
    (words) => {
      if (!/^(www\.)?napps\.store$/.test(location.hostname)) return;
      const post = (m) => window.webkit.messageHandlers.nanoStore.postMessage(m);
      const blobs = new Map();
      const make = URL.createObjectURL.bind(URL), drop = URL.revokeObjectURL.bind(URL);
      URL.createObjectURL = (b) => { const u = make(b); if (b instanceof Blob) blobs.set(u, b); return u; };
      URL.revokeObjectURL = (u) => { blobs.delete(u); drop(u); };
      const encode = (part) => new Promise((ok, no) => {
        const r = new FileReader();
        r.onload = () => ok(String(r.result).split(",")[1] || "");
        r.onerror = no;
        r.readAsDataURL(part);
      });
      const click = HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click = function () {
        const blob = this.hasAttribute("download") && blobs.get(this.href);
        if (!blob) return click.call(this);
        (async () => {
          post({ step: "begin" });
          try {
            if (blob.size > 64 << 20) throw 0;
            for (let i = 0; i < blob.size; i += 786432) post({ step: "part", data: await encode(blob.slice(i, i + 786432)) });
            post({ step: "end" });
          } catch (e) { post({ step: "fail" }); }
        })();
      };
      const swap = { "Download ZIP": words[0], "Preparing download…": words[1], "Downloaded!": words[2] };
      const fix = () => {
        document.querySelectorAll("[data-download-app], .downloadCaptcha").forEach((n) => {
          const t = n.firstChild;
          if (t && t.nodeType === 3 && swap[t.data]) t.data = swap[t.data];
        });
      };
      window.nanoStoreFailed = () => document.querySelectorAll(".downloadComplete").forEach((n) => { n.textContent = words[0]; });
      document.addEventListener("DOMContentLoaded", () => {
        const css = document.createElement("style");
        css.textContent = ".appInstallHelp{display:none!important}";
        document.head.append(css);
        new MutationObserver(fix).observe(document.body, { childList: true, subtree: true, characterData: true });
        fix();
      });
    }
    """#
}

private struct NanoStoreWeb: UIViewRepresentable {
    let web: WKWebView
    func makeUIView(context: Context) -> WKWebView { web }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

struct NanoStoreView: View {
    @State private var store: NanoStore?
    private var apps: NanoApps { .shared }

    var body: some View {
        ZStack {
            if let store {
                NanoStoreWeb(web: store.web)
                    .opacity(store.unreachable ? 0 : 1)
                if store.unreachable {
                    ContentUnavailableView {
                        Label(ft("Can't Reach napps.store"), systemImage: "wifi.exclamationmark")
                    } description: {
                        Text(ft("Check your internet connection, then try again."))
                    } actions: {
                        Button(ft("Try Again")) { store.load() }
                    }
                } else if store.loading {
                    ProgressView()
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let store { banner(store.phase) }
        }
        .navigationTitle("napps.store")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(role: .close) { BodyFirmware.shared.sheet = nil }
            }
        }
        .onAppear { if store == nil { store = NanoStore() } }
    }

    @ViewBuilder
    private func banner(_ phase: NanoStore.Phase) -> some View {
        if phase != .idle {
            HStack(spacing: 12) {
                switch phase {
                case .idle: EmptyView()
                case .installing:
                    ProgressView()
                    Text(ft("Installing…"))
                    Spacer()
                case .failed(let text):
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(text).font(.subheadline)
                    Spacer()
                case .installed(let item):
                    NanoAppIcon(folder: item.folder, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.headline).lineLimit(1)
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if apps.status == .working {
                        ProgressView()
                    } else if apps.status != .failed && NanoQEMUEngine.shared.takesApps {
                        Button(ft("Open")) {
                            apps.open(item.folder)
                            BodyFirmware.shared.sheet = nil
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 12)
            .background(.bar)
        }
    }

    private var detail: String {
        switch apps.status {
        case .working: ft("Installing…")
        case .done: ft("On iPod's Home Screen")
        case .away: ft("Shows when iPod returns Home")
        case .failed: ft("Restart iPod to see it")
        case .idle: ft("Shows the next time iPod starts")
        }
    }
}
#endif
#endif
