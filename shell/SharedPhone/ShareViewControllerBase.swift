import Foundation
import NanoOnWatchCore
import os
import UIKit
import UniformTypeIdentifiers

/// Shared share-sheet collector (Photos, Podcasts, Safari, Files...). A share extension
/// cannot open its app, so it only copies what was shared into the App Group
/// (`Incoming/<batch>/`) and queues links; the app imports the queue the next time it
/// is in front (`PlayerIncoming.drainShareQueue`) and opens the matching nano screen.
/// No UI of its own: the sheet closes as soon as the copy is done.
class ShareViewControllerBase: UIViewController {
    private nonisolated static let appGroupID = AppIdentity.appGroupID
    private nonisolated static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "share-extension")
    private var started = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        Task { @MainActor in
            await collect()
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func collect() async {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) else {
            Self.log.error("no App Group container")
            return
        }
        let folder = container.appending(path: IncomingQueue.folderName, directoryHint: .isDirectory)
        var queued: [IncomingQueue.Entry] = []
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        for provider in items.flatMap({ $0.attachments ?? [] }) {
            queued += await entries(for: provider, folder: folder)
        }
        guard !queued.isEmpty else { return }
        Self.append(queued, folder: folder)
    }

    private func entries(for provider: NSItemProvider, folder: URL) async -> [IncomingQueue.Entry] {
        let types = provider.registeredContentTypes
        // A Live Photo offers an image and a movie: the image wins (the nano shows stills).
        let fileType = types.first { $0.conforms(to: .image) }
            ?? types.first { $0.conforms(to: .movie) || $0.conforms(to: .audio) }
            ?? types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) && !$0.conforms(to: .plainText) }
        if let fileType, let path = await copyFile(provider, type: fileType, folder: folder) {
            return [.file(path)]
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL {
            if url.isFileURL {
                return copy(url, folder: folder).map { [.file($0)] } ?? []
            }
            if let link = PodcastLink.parse(url) { return [.link(link.url)] }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
           let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
            return PodcastLink.links(in: text).map { .link($0.url) }
        }
        return []
    }

    private func copyFile(_ provider: NSItemProvider, type: UTType, folder: URL) async -> String? {
        await withCheckedContinuation { c in
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, error in
                guard let url else {
                    Self.log.error("file load failed: \(error?.localizedDescription ?? "-", privacy: .public)")
                    c.resume(returning: nil)
                    return
                }
                // The temporary file is deleted when this handler returns: copy now.
                c.resume(returning: self.copy(url, folder: folder, suggestedName: provider.suggestedName, type: type))
            }
        }
    }

    /// Copies into `Incoming/<uuid>/<name>`; returns the path relative to `Incoming`.
    private nonisolated func copy(_ url: URL, folder: URL, suggestedName: String? = nil, type: UTType? = nil) -> String? {
        var name = url.lastPathComponent
        if let suggestedName, !suggestedName.isEmpty {
            let ext = url.pathExtension.isEmpty ? (type?.preferredFilenameExtension ?? "") : url.pathExtension
            name = (suggestedName as NSString).pathExtension.isEmpty && !ext.isEmpty ? suggestedName + "." + ext : suggestedName
        }
        name = name.replacingOccurrences(of: "/", with: "-")
        let batch = UUID().uuidString
        let dir = folder.appending(path: batch, directoryHint: .isDirectory)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: dir.appending(path: name))
            return batch + "/" + name
        } catch {
            Self.log.error("copy failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func append(_ entries: [IncomingQueue.Entry], folder: URL) {
        let file = folder.appending(path: IncomingQueue.fileName)
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &error) { url in
            var q = IncomingQueue.decoded(try? Data(contentsOf: url))
            for e in entries { q.append(e) }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try q.encoded().write(to: url, options: .atomic)
            } catch {
                log.error("queue write failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        if let error { log.error("queue coordination failed: \(error.localizedDescription, privacy: .public)") }
    }
}
