#if NANO_QEMU
import Foundation
import UniformTypeIdentifiers
import zlib
import Observation
import NanoOnWatchCore
import SwiftUI

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// The nano 7 data volume as a folder, NanoQEMU/disk. Apply rebuilds
/// nand.next.n7pg from the folder; a running iPod reloads it in place.
@MainActor
@Observable
final class NanoDiskModel {
    enum Phase: Equatable {
        case idle
        case extracting
        case estimating
        case applying(done: UInt64, total: UInt64)
        case ready(bytes: UInt64)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var hasDisk = false
    private(set) var files = 0
    private(set) var folders = 0
    private(set) var bytes: UInt64 = 0
    private(set) var hasPending = false
    private(set) var hasKernel = false
    private(set) var images: [String] = []
    private(set) var autoboot: String?
    /// The launch-argument test path runs once per process, not every time the page shows.
    private static var launchArgumentsDone = false

    static var folder: URL { NanoQEMUEngine.folder(for: "nano7") }
    static var disk: URL { folder.appending(path: "disk", directoryHint: .isDirectory) }
    static var iosDir: URL { disk.appending(path: "iOS", directoryHint: .isDirectory) }
    static var current: URL { folder.appending(path: "nand.n7pg") }
    static var pristine: URL { folder.appending(path: "nand.pristine.n7pg") }
    static var next: URL { folder.appending(path: "nand.next.n7pg") }

    init() {
        refresh()
        if hasPending { phase = .ready(bytes: UInt64(max(0, Self.size(of: Self.next)))) }
    }

    var isWorking: Bool {
        switch phase {
        case .extracting, .estimating, .applying: true
        default: false
        }
    }

    /// The never-booted disk image that supplies the firmware partition;
    /// the disk folder supplies everything in the data volume.
    private static var base: URL? {
        let fm = FileManager.default
        if fm.fileExists(atPath: pristine.path) { return pristine }
        if fm.fileExists(atPath: current.path) { return current }
        return nil
    }

    func refresh() {
        let fm = FileManager.default
        hasDisk = fm.fileExists(atPath: Self.disk.path)
        hasPending = fm.fileExists(atPath: Self.next.path)
        if hasDisk {
            let counts = Self.scan(Self.disk)
            files = counts.files
            folders = counts.folders
            bytes = counts.bytes
        } else {
            files = 0; folders = 0; bytes = 0
        }
        let kernel = Self.iosDir.appending(path: "xnu_ios.bin")
        hasKernel = fm.fileExists(atPath: kernel.path)
        let names = (try? fm.contentsOfDirectory(atPath: Self.iosDir.path)) ?? []
        if let text = try? String(contentsOf: Self.iosDir.appending(path: ".autoboot"), encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            autoboot = trimmed.isEmpty ? nil : trimmed
        } else {
            autoboot = nil
        }
        let watch = Self.iosDir.appending(path: "xnu_watchos.bin")
        let watchActive = hasKernel && fm.fileExists(atPath: watch.path) && fm.contentsEqual(atPath: watch.path, andPath: kernel.path)
        images = names.filter {
            if watchActive { return $0 == autoboot }
            return $0.hasPrefix("iOS ") && $0.hasSuffix(".img") && !["iOS 8.img", "iOS 9.img"].contains($0)
        }.sorted()
    }

    /// Write the folder's data volume into a new nand.next.n7pg. The running
    /// emulator keeps its disk image open, so it takes effect at the next app launch
    /// unless a live reload succeeds.
    func apply() async {
        guard !isWorking, let base = Self.base else {
            phase = .failed(ft("Couldn't find the iPod disk. Copy nand.n7pg, name the copy nand.pristine.n7pg, put it in the NanoQEMU folder, then try again."))
            return
        }
        guard FileManager.default.fileExists(atPath: Self.disk.path) else {
            phase = .failed(ft("The files haven't been read from the iPod yet. Close this page and open it again."))
            return
        }
        phase = .estimating
        let basePath = base.path, diskPath = Self.disk.path, outPath = Self.next.path
        let estimate = await Task.detached { Self.estimate(base: basePath, root: diskPath) }.value
        if let message = estimate.error {
            phase = .failed(Self.prettyError(message))
            return
        }
        let needed = Int64(estimate.bytes) + Self.size(of: Self.next) + (32 << 20)
        if let free = Self.freeBytes(), free < needed {
            phase = .failed(String(format: ft("This iPhone doesn't have enough space to write the iPod disk. Free about %@, then try again."),
                                   Self.megabytes(needed)))
            return
        }
        let relay = ProgressRelay { [weak self] done, total in
            self?.phase = .applying(done: done, total: total)
        }
        let ctx = Unmanaged.passUnretained(relay).toOpaque()
        phase = .applying(done: 0, total: estimate.bytes)
        let result = await Task.detached {
            Self.replace(base: basePath, root: diskPath, out: outPath, ctx: ctx)
        }.value
        withExtendedLifetime(relay) {}
        if let message = result.error {
            phase = .failed(Self.prettyError(message))
        } else {
            phase = .ready(bytes: result.bytes)
            NanoApps.shared.diskApplied()
            let engine = NanoQEMUEngine.shared
            if !engine.isSix && (engine.state == .running || engine.state == .paused) {
                engine.hotReloadNano7NAND(toastText: ft("Restarting the iPod with the new files"))
            }
        }
        refresh()
    }

    /// Write or remove /iOS/.autoboot. Non-nil makes the resident boot that
    /// image straight from power-on; nil returns to the normal desktop.
    func setAutoboot(_ image: String?) {
        let url = Self.iosDir.appending(path: ".autoboot")
        do {
            try NanoFiles.check(Self.iosDir, in: Self.disk)
            if let image {
                guard hasKernel, images.contains(image) else { throw NanoFiles.Issue.release }
                try (image + "\n").write(to: url, atomically: true, encoding: .utf8)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch { phase = .failed(error.localizedDescription) }
        refresh()
    }

    /// Replace the folder with the data volume of the current iPod disk.
    func extract(overwrite: Bool) async {
        guard !isWorking else { return }
        guard let source = [Self.current, Self.pristine].first(where: {
            FileManager.default.fileExists(atPath: $0.path)
        }) else {
            phase = .failed(ft("Couldn't read the iPod files. Make sure the iPod has finished starting, then try again."))
            return
        }
        phase = .extracting
        let src = source.path, dst = Self.disk.path
        let result = await Task.detached { () -> (Int32, String) in
            let fm = FileManager.default
            let target = URL(fileURLWithPath: dst, isDirectory: true)
            let tmp = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: tmp) }
            var err = [CChar](repeating: 0, count: 512)
            let rc = nanolib_nand_extract(src, tmp.path, &err, err.count)
            if rc != 0 { return (rc, String(cString: err)) }
            do {
                if fm.fileExists(atPath: dst) {
                    guard overwrite else { return (-1, "exists") }
                    _ = try fm.replaceItemAt(target, withItemAt: tmp)
                } else {
                    try fm.moveItem(at: tmp, to: target)
                }
            } catch { return (-1, error.localizedDescription) }
            return (0, "")
        }.value
        if result.0 != 0 {
            if result.1 == "exists" {
                phase = .idle
            } else {
                phase = .failed(result.1.isEmpty
                    ? ft("Couldn't read the iPod files. Make sure the iPod has finished starting, then try again.")
                    : Self.prettyError(result.1))
            }
            refresh()
            return
        }
        phase = .idle
        refresh()
    }

    /// Launch-argument hooks for checking the disk path on the device:
    /// -nanoDiskExtract extracts, -nanoDiskApply rebuilds the NAND; each writes
    /// a line to NanoQEMU/disk-test.log so the result can be read back.
    func runLaunchArguments() async {
        let args = ProcessInfo.processInfo.arguments
        guard !Self.launchArgumentsDone,
              args.contains("-nanoDiskExtract") || args.contains("-nanoDiskApply") else { return }
        Self.launchArgumentsDone = true
        let logURL = Self.folder.appending(path: "disk-test.log")
        if args.contains("-nanoDiskExtract") {
            let t0 = Date()
            await extract(overwrite: true)
            Self.log(logURL, String(format: "extract %.1fs ", Date().timeIntervalSince(t0))
                     + "phase=\(phase) files=\(files) folders=\(folders) bytes=\(bytes) "
                     + "kernel=\(hasKernel) images=\(images) autoboot=\(autoboot ?? "-")")
        }
        if args.contains("-nanoDiskApply") {
            let t0 = Date()
            await apply()
            Self.log(logURL, String(format: "apply %.1fs ", Date().timeIntervalSince(t0))
                     + "phase=\(phase) pending=\(hasPending) next=\(Self.size(of: Self.next))")
        }
    }

    nonisolated private static func log(_ url: URL, _ line: String) {
        let text = line + "\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(text.utf8))
            try? h.close()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: - C calls, off the main actor

    nonisolated private static func estimate(base: String, root: String) -> (bytes: UInt64, error: String?) {
        var err = [CChar](repeating: 0, count: 512)
        var bytes: UInt64 = 0
        let rc = nanolib_nand_estimate(base, root, &bytes, &err, err.count)
        return rc == 0 ? (bytes, nil) : (0, String(cString: err))
    }

    nonisolated private static func replace(base: String, root: String, out: String,
                                            ctx: UnsafeMutableRawPointer) -> (bytes: UInt64, error: String?) {
        var err = [CChar](repeating: 0, count: 512)
        var bytes: UInt64 = 0
        let rc = nanolib_nand_estimate(base, root, &bytes, &err, err.count)
        if rc != 0 { return (0, String(cString: err)) }
        err = [CChar](repeating: 0, count: 512)
        let rc2 = nanolib_nand_build_replace(base, root, out, diskProgress, ctx, &err, err.count)
        return rc2 == 0 ? (bytes, nil) : (0, String(cString: err))
    }

    private static func prettyError(_ message: String) -> String {
        if message.contains("booted") {
            return ft("Couldn't find the original iPod disk. Copy nand.n7pg, name the copy nand.pristine.n7pg, put it in the NanoQEMU folder, then try again.")
        }
        return message
    }

    /// The bundled launcher iOS and watchOS projects start from.
    static var hasProjectSupport: Bool {
        guard let res = Bundle.main.resourceURL?.appending(path: "NanoApps", directoryHint: .isDirectory) else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: res.appending(path: "Library/resident.hbapp").path)
            && fm.fileExists(atPath: res.appending(path: "Apps/iOS.nanoapp", directoryHint: .isDirectory).path)
    }

    /// Copy the iOS app and resident onto the disk tree when a project needs them.
    static func ensureProjectSupport(iosApp: Bool) {
        guard let res = Bundle.main.resourceURL?.appending(path: "NanoApps", directoryHint: .isDirectory) else { return }
        let fm = FileManager.default
        let resident = disk.appending(path: "Library/resident.hbapp")
        if !fm.fileExists(atPath: resident.path) {
            try? fm.createDirectory(at: resident.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: res.appending(path: "Library/resident.hbapp"), to: resident)
        }
        if iosApp {
            let dest = disk.appending(path: "Apps/iOS.nanoapp", directoryHint: .isDirectory)
            if !fm.fileExists(atPath: dest.path) {
                try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: res.appending(path: "Apps/iOS.nanoapp", directoryHint: .isDirectory), to: dest)
            }
        }
    }

    // MARK: - Small helpers

    private static func scan(_ root: URL) -> (files: Int, folders: Int, bytes: UInt64) {
        var files = 0, folders = 0
        var bytes: UInt64 = 0
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else {
            return (0, 0, 0)
        }
        for case let url as URL in e {
            let v = try? url.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true {
                folders += 1
            } else {
                files += 1
                bytes += UInt64(v?.fileSize ?? 0)
            }
        }
        return (files, folders, bytes)
    }

    private static func size(of url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    private static func freeBytes() -> Int64? {
        try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    static func megabytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func megabytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

/// Holds the progress closure for nanolib's C callback while it runs.
@MainActor
final class ProgressRelay {
    var onChange: ((UInt64, UInt64) -> Void)?
    init(_ onChange: @escaping (UInt64, UInt64) -> Void) { self.onChange = onChange }
}

private nonisolated func diskProgress(_ ctx: UnsafeMutableRawPointer?, _ done: UInt64, _ total: UInt64) {
    guard let ctx else { return }
    let relay = Unmanaged<ProgressRelay>.fromOpaque(ctx).takeUnretainedValue()
    Task { @MainActor in relay.onChange?(done, total) }
}

/// Files page: the working folder for the current iPod, pushed in an existing stack.
struct NanoDiskView: View {
    @State private var model = NanoDiskModel()
    @State private var sixBusy = false
    @State private var sixError: String?
    @State private var folderReady = false
    @State private var opening = true
    private var six: Bool { NanoQEMUEngine.shared.isSix }
    private var volume: URL {
        six
            ? NanoQEMUEngine.folder(for: "osos").appending(path: "Disk", directoryHint: .isDirectory)
            : NanoDiskModel.disk
    }

    var body: some View {
        NanoFolderView(
            root: volume,
            folder: volume,
            seven: !six,
            isRoot: true,
            model: six ? nil : model,
            sixBusy: sixBusy,
            sixError: sixError,
            folderReady: folderReady,
            opening: opening,
            onApplySix: { await applySix() },
            onReread: { await reread() },
            onUseOriginal: { await useOriginal() }
        )
        .navigationTitle(ft("Files"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await openWorkingFolder()
            if !six { await model.runLaunchArguments() }
        }
    }

    private func openWorkingFolder() async {
        // Coming back from a subfolder runs this again.
        guard opening else { return }
        if six {
            // A copy nobody edited would undo a later music or photo sync.
            let empty = ((try? FileManager.default.contentsOfDirectory(atPath: volume.path)) ?? []).isEmpty
            if !FileManager.default.fileExists(atPath: volume.path) || empty || NanoFilesMark.stale(volume) {
                sixBusy = true
                let ok = await NanoQEMUEngine.shared.readSixDisk(to: volume)
                sixBusy = false
                if ok { NanoFilesMark.clean(six: true) }
                if !ok {
                    sixError = ft("Couldn't read the iPod files. Make sure the iPod has finished starting, then try again.")
                }
            }
        } else {
            model.refresh()
            if !model.hasDisk { await model.extract(overwrite: false) }
        }
        folderReady = FileManager.default.fileExists(atPath: volume.path)
        opening = false
    }

    private func reread() async {
        if six {
            sixBusy = true
            sixError = nil
            let ok = await NanoQEMUEngine.shared.readSixDisk(to: volume)
            sixBusy = false
            if ok { NanoFilesMark.clean(six: true) }
            if !ok {
                sixError = ft("Couldn't read the iPod files. Make sure the iPod has finished starting, then try again.")
            }
        } else {
            await model.extract(overwrite: true)
        }
        folderReady = FileManager.default.fileExists(atPath: volume.path)
    }

    private func applySix() async -> Bool {
        sixBusy = true
        sixError = nil
        let ok = await NanoQEMUEngine.shared.writeSixDisk(from: volume)
        sixBusy = false
        if ok { NanoFilesMark.clean(six: true) }
        if !ok {
            sixError = ft("Couldn't write the files to the iPod. Make sure the iPod is running, then try again.")
        }
        return ok
    }

    private func useOriginal() async {
        NanoQEMUEngine.shared.useOriginalSixDisk()
        for _ in 0..<50 where !NanoQEMUEngine.shared.sixUsesOriginalDisk {
            try? await Task.sleep(for: .milliseconds(100))
        }
        await reread()
    }
}

/// Whether the nano 6's working folder still matches the disk it came from.
enum NanoFilesMark {
    private static let key = "nano6.files.from"
    private static var disk: String { UserDefaults.standard.string(forKey: "N6Volume") ?? "" }
    static func clean(six: Bool) { if six { UserDefaults.standard.set(disk, forKey: key) } }
    static func edited() { UserDefaults.standard.set("*", forKey: key) }
    static func stale(_ folder: URL) -> Bool {
        guard let from = UserDefaults.standard.string(forKey: key) else {
            // Left by an earlier version: keep anything in it.
            return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).isEmpty
        }
        return from != "*" && from != disk
    }
}


// NanoApps packages hold one .nanoapp directory. Decode only that directory,
// in memory, before writing anything to the editable volume.
nonisolated enum NanoFiles {
    enum Issue: LocalizedError {
        case invalid, name, exists, outside, tooLarge, release, launcher
        var errorDescription: String? {
            switch self {
            case .invalid: String(localized: "Choose a complete .nanoapp folder or a NanoApps ZIP.", table: "SelfEdition")
            case .name: String(localized: "Enter a valid name without slashes, colons, or a trailing period.", table: "SelfEdition")
            case .exists: String(localized: "A file or folder with that name already exists. Rename or delete the old one, then try again.", table: "SelfEdition")
            case .outside: String(localized: "Only files inside this folder can be changed. Symbolic links aren't supported.", table: "SelfEdition")
            case .release: String(localized: "That project folder is missing required files, or the image doesn't match the chosen system.", table: "SelfEdition")
            case .tooLarge: String(localized: "ZIP files must be 64 MB or smaller. Each disk file must be under 4 GB.", table: "SelfEdition")
            case .launcher:
                #if PUBLIC_EDITION
                String(localized: "This project needs the iOS launcher. Import Apps/iOS.nanoapp and Library/resident.hbapp, then try again.", table: "SelfEdition")
                #else
                String(localized: "This app is missing the iOS launcher. Reinstall the app, then try again.", table: "SelfEdition")
                #endif
            }
        }
    }

    nonisolated static func name(_ text: String) throws -> String {
        guard !text.isEmpty, text.utf16.count <= 255, !text.hasSuffix("."), !text.hasSuffix(" "),
              text.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:*?\"<>|"))) == nil
        else { throw Issue.name }
        return text
    }

    nonisolated static func check(_ item: URL, in root: URL) throws {
        let base = root.standardizedFileURL.path
        var url = item.standardizedFileURL
        guard url.path == base || url.path.hasPrefix(base + "/") else { throw Issue.outside }
        while true {
            let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey])
            guard info.isSymbolicLink != true, info.isRegularFile == true || info.isDirectory == true else { throw Issue.outside }
            if info.isRegularFile == true, (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > Int(UInt32.max) { throw Issue.tooLarge }
            if url.path == base { return }
            url.deleteLastPathComponent()
        }
    }

    nonisolated static func validate(_ folder: URL) throws {
        let fm = FileManager.default
        for key in ["manifest.napp", "app.hbapp", "icon.bin"] {
            let file = folder.appendingPathComponent(key)
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  size.isRegularFile == true, (size.fileSize ?? 0) > 0, fm.isReadableFile(atPath: file.path)
            else { throw Issue.invalid }
        }
    }

    /// Finds the one .nanoapp folder wherever it sits in the archive. What
    /// Finder adds (__MACOSX, .DS_Store) and notes beside the folder are skipped.
    /// `extras`: also take the /Data folder a package in disk layout (Apps/X.nanoapp,
    /// Data/X) brings, into `staging/Data`.
    nonisolated static func unpack(_ data: Data, into staging: URL, extras: Bool = false) throws -> URL {
        let limit = 64 << 20
        guard data.count <= limit else { throw Issue.tooLarge }
        guard data.count >= 22 else { throw Issue.invalid }
        func number(_ offset: Int, _ length: Int = 2) throws -> Int {
            guard offset >= 0, offset + length <= data.count else { throw Issue.invalid }
            return (0..<length).reduce(0) { $0 | Int(data[offset + $1]) << (8 * $1) }
        }
        guard let end = stride(from: data.count - 22, through: max(0, data.count - 65557), by: -1)
            .first(where: { (try? number($0, 4)) == 0x06054b50 }),
              try number(end + 20) + end + 22 == data.count else { throw Issue.invalid }
        let count = try number(end + 10)
        var pos = try number(end + 16, 4)
        guard (1...(extras ? 20000 : 256)).contains(count), try number(end + 12, 4) + pos <= end else { throw Issue.invalid }

        struct Entry { let parts: [String]; let method, crc, packed, size, offset: Int }
        var entries: [Entry] = []
        for _ in 0..<count {
            guard try number(pos, 4) == 0x02014b50, try number(pos + 8) & 1 == 0,
                  try number(pos + 40) & 0xf000 != 0xa000 else { throw Issue.invalid }
            let method = try number(pos + 10), crc = try number(pos + 16, 4)
            let packed = try number(pos + 20, 4), size = try number(pos + 24, 4)
            let length = try number(pos + 28), header = try number(pos + 42, 4)
            let start = pos + 46
            pos = try start + length + number(pos + 30) + number(pos + 32)
            guard pos <= end,
                  let path = String(data: data[start..<start+length], encoding: .utf8)
                    ?? String(data: data[start..<start+length], encoding: .isoLatin1),
                  try number(header, 4) == 0x04034b50, try number(header + 8) == method,
                  try number(header + 26) == length, header + 30 + length <= data.count,
                  data[header+30..<header+30+length] == data[start..<start+length] else { throw Issue.invalid }
            let offset = try header + 30 + length + number(header + 28)
            guard offset + packed <= end else { throw Issue.invalid }
            let parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init)
                .filter { $0 != "." }
            guard !parts.contains("..") else { throw Issue.invalid }
            if path.hasSuffix("/") || path.hasSuffix("\\") || parts.isEmpty || parts[0] == "__MACOSX"
                || parts.contains(where: { $0.hasPrefix(".") }) || parts.last == "Thumbs.db" { continue }
            entries.append(Entry(parts: parts, method: method, crc: crc, packed: packed, size: size, offset: offset))
        }

        let homes = entries.filter { $0.parts.last == "manifest.napp" }.map { Array($0.parts.dropLast()) }
        guard homes.count == 1, let home = homes.first else { throw Issue.invalid }
        var folderName = home.last ?? ""
        if !folderName.lowercased().hasSuffix(".nanoapp") || folderName.utf8.count >= 64 || folderName.utf8.count <= 8
            || (try? name(folderName)) == nil {
            folderName = "App.nanoapp"
        }
        let bundle = staging.appendingPathComponent(folderName, isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)

        var total = 0
        let top = extras && home.count >= 2 && home[home.count - 2].lowercased() == "apps" ? Array(home.dropLast(2)) : nil
        let shared = staging.appendingPathComponent("Data", isDirectory: true)
        for e in entries {
            let inner: [String], root: URL
            if e.parts.count > home.count, Array(e.parts.prefix(home.count)) == home {
                inner = Array(e.parts.dropFirst(home.count))
                guard inner.count <= 3 else { continue }
                root = bundle
            } else if let top, e.parts.count > top.count + 2, Array(e.parts.prefix(top.count)) == top,
                      e.parts[top.count].lowercased() == "data" {
                inner = Array(e.parts.dropFirst(top.count + 1))
                guard inner.count <= 8 else { continue }
                root = shared
                try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
            } else { continue }
            let (method, crc, packed, size, offset) = (e.method, e.crc, e.packed, e.size, e.offset)
            let file = try directory(Array(inner.dropLast()), root: root).appendingPathComponent(try name(inner[inner.count - 1]))
            total += size
            guard total <= limit else { throw Issue.tooLarge }
            let input = data.subdata(in: offset..<offset+packed)
            var output: Data
            switch method {
            case 0: output = input
            case 8:
                output = Data(count: size + 1)
                var stream = z_stream()
                guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw Issue.invalid }
                defer { inflateEnd(&stream) }
                let result = input.withUnsafeBytes { src in
                    output.withUnsafeMutableBytes { dst in
                        stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: Bytef.self).baseAddress)
                        stream.avail_in = uInt(packed)
                        stream.next_out = dst.bindMemory(to: Bytef.self).baseAddress
                        stream.avail_out = uInt(size + 1)
                        return inflate(&stream, Z_FINISH)
                    }
                }
                guard result == Z_STREAM_END, stream.total_in == packed, stream.total_out == size else { throw Issue.invalid }
                output.removeLast()
            default: throw Issue.invalid
            }
            guard output.count == size, output.withUnsafeBytes({ crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(size)) }) == crc else { throw Issue.invalid }
            try output.write(to: file, options: .withoutOverwriting)
        }
        try validate(bundle)
        return bundle
    }
}

extension NanoFiles {
    
nonisolated static func directory(_ parts: [String], root: URL) throws -> URL {
        var url = root
        try check(url, in: root)
        for component in parts {
            url.appendPathComponent(try name(component), isDirectory: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            }
            try check(url, in: root)
        }
        return url
    }

    // One directory per release. Keep installer logic independent of the UI.
    nonisolated enum Project: String, CaseIterable, Sendable {
        case ios = "iOSOniPodNano", watch = "watchOS", tiles = "OSoniPodNano", apps = "NanoApps"
        var repository: String {
            switch self {
            case .ios: "nfzerox/iOSOniPodNano"
            case .watch: "surfine/watchOS-but-on-iPod-nano"
            case .tiles: "Shimku/OSoniPodNano"
            case .apps: "nfzerox/NanoApps"
            }
        }
        var instructions: String {
            switch self {
            case .ios: String(localized: "Choose a folder with xnu_ios.bin and iOS image files.", table: "SelfEdition")
            case .watch: String(localized: "Choose a folder with xnu_watchos.bin and one watchOS image from the same version.", table: "SelfEdition")
            case .tiles: String(localized: "Choose the unpacked iPod folder that contains Apps and iOS/linux.bin.", table: "SelfEdition")
            case .apps: String(localized: "Choose the unpacked folder that contains Apps.", table: "SelfEdition")
            }
        }
        var needsIOSApp: Bool { self == .ios || self == .watch }
        var bringsApps: Bool { self == .apps || self == .tiles }
    }

    nonisolated static func verifyTree(_ source: URL, excluding stage: URL) throws {
        try check(source, in: source)
        let prefix = source.resolvingSymlinksInPath().standardizedFileURL.path
        let working = stage.resolvingSymlinksInPath().standardizedFileURL.path
        guard prefix != "/", working != prefix, !working.hasPrefix(prefix + "/") else { throw Issue.outside }
        var failed: Error?
        guard let all = FileManager.default.enumerator(at: source, includingPropertiesForKeys: [.isSymbolicLinkKey], errorHandler: { _, error in
            failed = error; return false
        }) else { throw Issue.outside }
        for case let url as URL in all {
            _ = try name(url.lastPathComponent)
            try check(url, in: source)
        }
        if let failed { throw failed }
    }

    nonisolated static func install(_ project: Project, from source: URL, root: URL) throws {
        let fm = FileManager.default
        let stage = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try verifyTree(source, excluding: stage)
        try verifyTree(root, excluding: stage)
        func file(_ relative: String) throws -> URL {
            let url = source.appendingPathComponent(relative)
            let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard info.isRegularFile == true, (info.fileSize ?? 0) > 0 else { throw Issue.release }
            return url
        }
        func merge(_ src: URL, _ dest: URL) throws {
            if try src.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                for entry in try fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) {
                    try merge(entry, dest.appendingPathComponent(entry.lastPathComponent))
                }
            } else {
                var dir: ObjCBool = false
                if fm.fileExists(atPath: dest.path, isDirectory: &dir) {
                    guard !dir.boolValue else { throw Issue.release }
                    try fm.removeItem(at: dest)
                }
                try fm.copyItem(at: src, to: dest)
            }
        }
        defer { try? fm.removeItem(at: stage) }
        try fm.copyItem(at: root, to: stage)
        switch project {
        case .apps, .tiles:
            guard try source.appendingPathComponent("Apps").resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { throw Issue.release }
            if project == .tiles { _ = try file("iOS/linux.bin") }
            try merge(source, stage)
        case .ios, .watch:
            let watch = project == .watch
            let kernel = try file(watch ? "xnu_watchos.bin" : "xnu_ios.bin")
            let folder = try directory(["iOS"], root: stage)
            let aliases = ["watchOS 1.0.img": "iOS 8.img", "watchOS 2.1.img": "iOS 9.img"]
            let images = try fm.contentsOfDirectory(atPath: source.path).filter {
                guard $0.hasSuffix(".img") else { return false }
                let wearable = $0.hasPrefix("watchOS ") || aliases.values.contains($0)
                return watch ? wearable : !wearable && $0.hasPrefix("iOS ")
            }.sorted()
            guard let first = images.first, !watch || images.count == 1 else { throw Issue.release }
            for image in images {
                try merge(file(image), folder.appendingPathComponent(aliases[image] ?? image))
            }
            try merge(kernel, folder.appendingPathComponent("xnu_ios.bin"))
            if watch { try merge(kernel, folder.appendingPathComponent("xnu_watchos.bin")) }
            try ((aliases[first] ?? first) + "\n").write(to: folder.appendingPathComponent(".autoboot"), atomically: true, encoding: .utf8)
        }
        // APFS swaps both trees in one operation. A failed import leaves the current volume intact.
        guard renamex_np(stage.path, root.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    nonisolated static func receive(_ source: URL, folder: URL, root: URL, package: Bool, replace: Bool) throws -> URL {
        let fm = FileManager.default
        try check(folder, in: root)
        let stage = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        let unit: URL
        if package && source.pathExtension.lowercased() == "zip" {
            guard (try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 64 << 20 else { throw Issue.tooLarge }
            unit = try unpack(Data(contentsOf: source, options: .mappedIfSafe), into: stage)
        } else {
            try check(source, in: source)
            unit = stage.appendingPathComponent(try name(source.lastPathComponent))
            if package && unit.pathExtension.lowercased() != "nanoapp" { throw Issue.invalid }
            if try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try verifyTree(source, excluding: stage)
            }
            try fm.copyItem(at: source, to: unit)
            if package { try validate(unit) }
        }
        let dest = folder.appendingPathComponent(unit.lastPathComponent)
        if fm.fileExists(atPath: dest.path) {
            guard replace else { throw Issue.exists }
            try check(dest, in: root)
            let backup = root.deletingLastPathComponent().appendingPathComponent("Backup-" + UUID().uuidString)
            try fm.moveItem(at: dest, to: backup)
            do { try fm.moveItem(at: unit, to: dest) }
            catch { try fm.moveItem(at: backup, to: dest); throw error }
            try? fm.removeItem(at: backup)
        } else {
            try fm.moveItem(at: unit, to: dest)
        }
        return dest
    }
}

private struct NanoFolderView: View {
    let root: URL
    let folder: URL
    let seven: Bool
    var isRoot = false
    var model: NanoDiskModel?
    var sixBusy = false
    var sixError: String?
    var folderReady = true
    var opening = false
    var onApplySix: (() async -> Bool)?
    var onReread: (() async -> Void)?
    var onUseOriginal: (() async -> Void)?
    @State private var entries: [URL] = []
    @State private var picking = false
    @State private var package = false
    @State private var project: NanoFiles.Project?
    @State private var confirmingProject = false
    @State private var importing = false
    @State private var pending: URL?
    @State private var editing = false
    @State private var original: URL?
    @State private var filename = ""
    @State private var removing: URL?
    @State private var problem: String?
    @State private var shortcut: URL?
    @State private var confirmApply = false
    @State private var confirmReread = false
    @State private var confirmOriginal = false
    @Environment(\.scenePhase) private var phase

    private var working: Bool { importing || sixBusy || (model?.isWorking ?? false) }
    private var six: Bool { !seven }

    private func refresh() {
        guard FileManager.default.fileExists(atPath: root.path) else { entries = []; return }
        do {
            try NanoFiles.check(folder, in: root)
            entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                .filter { !$0.lastPathComponent.hasPrefix(".") && (try? NanoFiles.check($0, in: root)) != nil }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        } catch { entries = []; problem = error.localizedDescription }
    }

    private func edit(_ body: () throws -> Void) {
        do {
            try NanoFiles.check(folder, in: root)
            try body()
            if six { NanoFilesMark.edited() }
            model?.refresh()
            refresh()
        } catch { problem = error.localizedDescription }
    }

    private func receive(_ source: URL, replace: Bool) {
        let install = package
        let release = project
        let dir = folder
        let volume = root
        importing = true
        Task {
            defer { importing = false }
            do {
                if let release, release.needsIOSApp, !NanoDiskModel.hasProjectSupport {
                    throw NanoFiles.Issue.launcher
                }
                let saved = try await Task.detached {
                    let granted = source.startAccessingSecurityScopedResource()
                    defer { if granted { source.stopAccessingSecurityScopedResource() } }
                    if let release {
                        try NanoFiles.install(release, from: source, root: volume)
                        return source
                    }
                    let target = install ? try NanoFiles.directory(["Apps"], root: volume) : dir
                    return try NanoFiles.receive(source, folder: target, root: volume, package: install, replace: replace)
                }.value
                if let release {
                    NanoDiskModel.ensureProjectSupport(iosApp: release.needsIOSApp)
                    if release.needsIOSApp {
                        let app = NanoDiskModel.disk.appending(path: "Apps/iOS.nanoapp", directoryHint: .isDirectory)
                        let resident = NanoDiskModel.disk.appending(path: "Library/resident.hbapp")
                        guard FileManager.default.fileExists(atPath: app.path),
                              FileManager.default.fileExists(atPath: resident.path) else {
                            throw NanoFiles.Issue.launcher
                        }
                        NanoApps.shared.ensure(["iOS"])
                    } else { NanoApps.shared.adoptProjectApps() }
                }
                if six { NanoFilesMark.edited() }
                _ = saved
                model?.refresh()
                refresh()
            } catch NanoFiles.Issue.exists {
                pending = source
            } catch { problem = error.localizedDescription }
        }
    }

    private func child(_ dir: URL) -> NanoFolderView {
        NanoFolderView(root: root, folder: dir, seven: seven, model: model)
    }

    var body: some View {
        List {
            if let sixError { Text(sixError).foregroundStyle(.red) }
            if case let .failed(message) = model?.phase { Text(message).foregroundStyle(.red) }
            statusRow
            if isRoot && !opening && !folderReady && !working {
                Button(ft("Try Again")) { Task { await onReread?(); refresh() } }
            }
            Section {
                if entries.isEmpty && folderReady && !working {
                    Text(ft("No Files"))
                        .foregroundStyle(.secondary)
                }
                ForEach(entries, id: \.self) { url in
                    if url.hasDirectoryPath {
                        NavigationLink {
                            child(url)
                        } label: {
                            Label(url.lastPathComponent, systemImage: "folder")
                        }
                        .contextMenu { actions(url) }
                        .swipeActions(allowsFullSwipe: false) { Button(ft("Delete")) { removing = url }.tint(.red) }
                    } else {
                        Menu { actions(url) } label: {
                            Label(url.lastPathComponent, systemImage: "doc").foregroundStyle(Color.primary)
                        }
                        .swipeActions(allowsFullSwipe: false) { Button(ft("Delete")) { removing = url }.tint(.red) }
                    }
                }
            } footer: {
                if isRoot && folderReady {
                    Text(ft("Changes reach iPod when you tap Apply."))
                }
            }
            if isRoot, seven, let model, model.hasKernel, !model.images.isEmpty {
                Section {
                    Toggle(ft("Start iOS at Power On"), isOn: Binding(
                        get: { model.autoboot != nil },
                        set: { on in model.setAutoboot(on ? (model.autoboot ?? model.images[0]) : nil) }
                    ))
                    .disabled(working)
                    if model.images.count > 1 || (model.autoboot ?? model.images[0]) != model.images[0] {
                        Picker(ft("iOS Image"), selection: Binding(
                            get: { model.autoboot ?? model.images[0] },
                            set: { if model.autoboot != nil { model.setAutoboot($0) } }
                        )) {
                            ForEach(model.images, id: \.self) { name in
                                Text(name).tag(name)
                            }
                        }
                        .disabled(working)
                    }
                }
            }
            if isRoot && folderReady {
                Section {
                    Button(ft("Reload from iPod")) { confirmReread = true }
                        .disabled(working)
                    if six && !NanoQEMUEngine.shared.sixUsesOriginalDisk {
                        Button(ft("Use Original Disk")) { confirmOriginal = true }
                            .disabled(working)
                    }
                }
            }
        }
        .disabled(working)
        .navigationTitle(isRoot ? ft("Files") : folder.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .onAppear { refresh() }
        .onChange(of: phase) { _, p in if p == .active { refresh() } }
        .onChange(of: folderReady) { _, _ in refresh() }
        .onChange(of: model?.files) { _, _ in refresh() }
        .navigationDestination(item: $shortcut) { child($0) }
        .confirmationDialog(ft("Import Project"), isPresented: $confirmingProject, titleVisibility: .visible, presenting: project) { entry in
            Button(ft("Choose Folder")) { picking = true }
            Link(ft("View Project Page"), destination: URL(string: "https://github.com/" + entry.repository)!)
            Button(ft("Cancel"), role: .cancel) {}
        } message: { entry in
            Text(entry.instructions)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: project != nil ? [.folder] : package ? [.zip, .folder, .package] : [.data, .folder, .package]) { result in
            do { receive(try result.get(), replace: false) } catch { problem = error.localizedDescription }
        }
        .alert(ft("Couldn't finish"), isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button(ft("OK")) {}
        } message: { Text(problem ?? "") }
        .alert(original == nil ? ft("New Folder") : ft("Rename"), isPresented: $editing) {
            TextField(ft("Name"), text: $filename)
            Button(ft("Cancel"), role: .cancel) {}
            Button(ft("Save")) {
                edit {
                    let url = folder.appendingPathComponent(try NanoFiles.name(filename))
                    if let original {
                        try NanoFiles.check(original, in: root)
                        try FileManager.default.moveItem(at: original, to: url)
                    } else {
                        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                    }
                }
            }
        }
        .confirmationDialog(ft("Replace the item with the same name?"), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { url in
            Button(ft("Replace"), role: .destructive) { receive(url, replace: true) }
            Button(ft("Cancel"), role: .cancel) {}
        }
        .confirmationDialog(ft("Delete this item?"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { url in
            Button(ft("Delete"), role: .destructive) {
                edit { try NanoFiles.check(url, in: root); try FileManager.default.removeItem(at: url) }
            }
            Button(ft("Cancel"), role: .cancel) {}
        }
        .confirmationDialog(ft("Apply these files to the iPod?"), isPresented: $confirmApply, titleVisibility: .visible) {
            Button(ft("Apply")) {
                Task {
                    if seven {
                        await model?.apply()
                        if case .ready = model?.phase { BodyFirmware.shared.sheet = nil }
                    } else if await onApplySix?() == true {
                        BodyFirmware.shared.sheet = nil
                    }
                    refresh()
                }
            }
            Button(ft("Cancel"), role: .cancel) {}
        } message: {
            if seven && NanoApps.shared.managed && FileManager.default.fileExists(atPath: root.appending(path: "Apps").path) {
                Text(ft("iPod restarts with these files. Apps come from the Apps list, so the Apps folder here is ignored."))
            } else {
                Text(ft("The iPod will restart with the files on this page."))
            }
        }
        .confirmationDialog(ft("Read the files from the iPod again?"), isPresented: $confirmReread, titleVisibility: .visible) {
            Button(ft("Reload"), role: .destructive) {
                Task { await onReread?(); refresh() }
            }
            Button(ft("Cancel"), role: .cancel) {}
        } message: {
            Text(ft("Changes you haven't applied are lost."))
        }
        .confirmationDialog(ft("Use the original disk?"), isPresented: $confirmOriginal, titleVisibility: .visible) {
            Button(ft("Use Original Disk"), role: .destructive) {
                Task { await onUseOriginal?(); refresh() }
            }
            Button(ft("Cancel"), role: .cancel) {}
        } message: {
            Text(ft("iPod restarts with its original disk. Synced music and photos won't be on it."))
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button(ft("Import File or Folder"), systemImage: "square.and.arrow.down") {
                    project = nil; package = false; picking = true
                }
                Button(ft("New Folder"), systemImage: "folder.badge.plus") {
                    original = nil; filename = ""; editing = true
                }
                if seven && isRoot {
                    Section {
                        if !NanoApps.shared.managed {
                            Button(ft("Import App"), systemImage: "shippingbox") {
                                project = nil; package = true; picking = true
                            }
                        }
                        Menu(ft("Import Project"), systemImage: "shippingbox.and.arrow.backward") {
                            ForEach(NanoFiles.Project.allCases, id: \.self) { entry in
                                Button(projectTitle(entry)) {
                                    package = false
                                    project = entry
                                    confirmingProject = true
                                }
                            }
                        }
                        Menu(ft("Go to Folder"), systemImage: "arrow.turn.down.right") {
                            Button(ft("Android Apps")) {
                                edit { shortcut = try NanoFiles.directory(["Android", "apps"], root: root) }
                            }
                            Button(ft("Themer Wallpapers")) {
                                edit { shortcut = try NanoFiles.directory(["Data", "Themer", "Wallpapers"], root: root) }
                            }
                            Button(ft("Themer Icons")) {
                                edit { shortcut = try NanoFiles.directory(["Data", "Themer", "Icons"], root: root) }
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "plus")
            }
            .disabled(working || (isRoot && !folderReady))
            .accessibilityLabel(ft("Add"))
        }
        if isRoot {
            ToolbarItem(placement: .confirmationAction) {
                Button(ft("Apply")) { confirmApply = true }
                    .disabled(working || !folderReady)
            }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if importing {
            HStack { ProgressView(); Text(ft("Importing…")) }
        } else if sixBusy {
            HStack { ProgressView(); Text(opening ? ft("Reading files from the iPod…") : ft("Working…")) }
        } else if let model {
            switch model.phase {
            case .idle, .ready:
                EmptyView()
            case .extracting:
                HStack { ProgressView(); Text(ft("Reading files from the iPod…")) }
            case .estimating:
                HStack { ProgressView(); Text(ft("Checking size and free space…")) }
            case let .applying(done, total):
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: Double(done), total: Double(max(1, total)))
                    Text(String(format: ft("Writing the iPod disk: %@ of %@"),
                                NanoDiskModel.megabytes(done), NanoDiskModel.megabytes(total)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            case .failed:
                EmptyView()
            }
        }
    }

    @ViewBuilder private func actions(_ url: URL) -> some View {
        if !url.hasDirectoryPath { ShareLink(item: url) { Label(ft("Share"), systemImage: "square.and.arrow.up") } }
        Button(ft("Rename"), systemImage: "pencil") { original = url; filename = url.lastPathComponent; editing = true }
        Button(ft("Delete"), systemImage: "trash", role: .destructive) { removing = url }
    }

    private func projectTitle(_ project: NanoFiles.Project) -> String {
        switch project {
        case .ios: ft("iOSOniPodNano")
        case .watch: ft("watchOS")
        case .tiles: ft("OSoniPodNano")
        case .apps: ft("NanoApps")
        }
    }
}
#endif
