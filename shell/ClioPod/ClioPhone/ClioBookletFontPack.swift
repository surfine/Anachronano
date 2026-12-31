import BackgroundAssets
import Foundation
import Network
import Observation
import System

/// The full Booklet fonts as an Apple-hosted asset pack ("booklet-fonts-full",
/// on demand). The app ships common-character subsets; when a Booklet page
/// shows a character the subsets lack, or the song playing has one, this
/// downloads the pack once and switches to the full fonts, in the widgets too. Missing characters still render in
/// the system font meanwhile, so nothing waits on the download.
@MainActor @Observable
final class ClioBookletFontPack {
    static let shared = ClioBookletFontPack()
    nonisolated static let packID = "booklet-fonts-full"

    enum State: Equatable { case subset, downloading, full, failed }

    private(set) var state: State = ClioFontRegistration.fullBookletFontsActive ? .full : .subset
    @ObservationIgnored private var prepared = ""
    @ObservationIgnored private var isShared = false
    /// Changes when the fonts switch, so views that read it redraw.
    private(set) var revision = 0

    /// `AssetPackManager.shared` traps in a build that declares no asset packs.
    private nonisolated static let hasPacks = Bundle.main.object(forInfoDictionaryKey: "BAHasManagedAssetPacks") as? Bool == true

    /// The full fonts, if this build carries them or an earlier download left
    /// them on the device; empty otherwise.
    private nonisolated static var localFiles: [URL] {
        let bundled = ClioFontRegistration.fullBookletFontFiles.map { Bundle.main.bundleURL.appending(path: $0) }
        if bundled.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) { return bundled }
        guard hasPacks else { return [] }
        if #available(iOS 26.4, *) {
            guard AssetPackManager.shared.assetPackIsAvailableLocally(withID: packID) else { return [] }
        } else {
            return []
        }
        let urls = ClioFontRegistration.fullBookletFontFiles.compactMap {
            try? AssetPackManager.shared.url(for: FilePath($0))
        }
        return urls.count == ClioFontRegistration.fullBookletFontFiles.count ? urls : []
    }

    /// Registers the full fonts if they are on the device.
    nonisolated static func activateIfLocal() {
        guard !ClioFontRegistration.fullBookletFontsActive else { return }
        let urls = localFiles
        if !urls.isEmpty { ClioFontRegistration.registerFullBookletFonts(at: urls) }
    }

    /// The song playing: its names and words go to the widgets. Nobody asked for
    /// this download, so it waits for Wi-Fi.
    func prepare(for text: String) {
        guard text != prepared else { return }
        prepared = text
        guard !ClioFontRegistration.missingCharacters(in: text).isEmpty else { return }
        Task {
            Self.activateIfLocal()
            if !ClioFontRegistration.fullBookletFontsActive, Self.hasPacks, await Self.pathIsCostly() { return }
            await ensureCoverage(for: text)
        }
    }

    private nonisolated static func pathIsCostly() async -> Bool {
        for await path in NWPathMonitor() {
            return path.status != .satisfied || path.isExpensive || path.isConstrained
        }
        return true
    }

    /// Leaves the full fonts where the widgets can read them.
    private nonisolated static func share(_ urls: [URL]) {
        guard let folder = ClioFontRegistration.sharedBookletFonts else { return }
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        for url in urls {
            let copy = folder.appending(path: url.lastPathComponent)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            if files.fileExists(atPath: copy.path) {
                if size == (try? copy.resourceValues(forKeys: [.fileSizeKey]))?.fileSize { continue }
                try? files.removeItem(at: copy)
            }
            try? files.copyItem(at: url, to: copy)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var out = copy
            try? out.setResourceValues(values)
        }
    }

    /// Downloads the full fonts when `text` needs them. Safe to call often.
    func ensureCoverage(for text: String) async {
        Self.activateIfLocal()
        if ClioFontRegistration.fullBookletFontsActive {
            markFull()
            return
        }
        // One try per launch: a failed download falls back to the system font
        // for the missing characters until the next launch.
        guard Self.hasPacks, state == .subset, !ClioFontRegistration.missingCharacters(in: text).isEmpty else { return }
        state = .downloading
        do {
            if #available(iOS 27.0, *) {
                guard let pack = try await AssetPackManager.shared.manifest.assetPack(withID: Self.packID) else {
                    state = .failed
                    return
                }
                try await AssetPackManager.shared.ensureLocalAvailability(of: pack)
                Self.activateIfLocal()
                if ClioFontRegistration.fullBookletFontsActive { markFull() } else { state = .failed }
            } else {
                state = .failed
            }
        } catch {
            state = .failed
        }
    }

    private func markFull() {
        if state != .full {
            state = .full
            revision += 1
        }
        guard !isShared else { return }
        isShared = true
        let urls = Self.localFiles
        Task.detached(priority: .utility) {
            Self.share(urls)
            await ClioWidgetKinds.reloadNowPlaying()
        }
    }
}
