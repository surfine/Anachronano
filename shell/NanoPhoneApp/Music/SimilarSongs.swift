import NanoOnWatchCore

/// Every song the Music app can play: the current account's library and the imported files.
@MainActor
enum PlayerMusicLibrary {
    /// Every playable song in the nano order: the background index (account songs
    /// merged with imported files), ticket H.
    static func songs(_ accounts: MusicAccountModel) async -> [MusicEntry] {
        await accounts.library.songs()
    }

    /// Songs that go with `seed`: library similarity, plus the account's catalog
    /// suggestions when it is signed in. Ticket H: computed on a background thread
    /// with folded keys cached per library signature; the outcome is cached by seed,
    /// Refresh variation and signature, so it is recomputed only when the seed (or
    /// the library) changes. The similarity rules are unchanged (Core PlayerGenius).
    static func genius(seed: MusicEntry, accounts: MusicAccountModel,
                       variation: UInt64 = 0) async -> (seed: MusicEntry, outcome: PlayerGenius.Outcome) {
        let library = accounts.library
        let index = await library.readyIndex()
        let songs = index.songs
        let resolved = await Task.detached(priority: .userInitiated) {
            PlayerGenius.resolve(seed, in: songs)
        }.value
        let backend = accounts.current
        let ready = backend.access == .ready
        let catalog = ready ? await backend.geniusCatalog(for: resolved) : []
        let outcome = await library.cachedGenius(seed: resolved, variation: variation, index: index,
                                                 catalog: catalog, catalogAvailable: ready && !catalog.isEmpty)
        return (resolved, outcome)
    }
}
