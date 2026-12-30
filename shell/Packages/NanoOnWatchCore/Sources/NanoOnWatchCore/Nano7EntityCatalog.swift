import Foundation

// Entity queries for Siri and Shortcuts: only the filtering, ordering and
// de-duplication live in Core so they can be tested; the app fetches the entries
// from its current music source or Radio's saved favourites.

public enum PlayerEntityCatalog {
    /// Entries of one kind (playlists, albums or artists), with a name removed when
    /// blank, duplicate IDs kept once, the optional `matching` filter applied to title
    /// or artist (case, accents and width ignored), and sorted the way the nano's
    /// lists are: article-insensitive title order, numeric runs compared as numbers,
    /// ID breaking ties.
    public static func entries(_ entries: [MusicEntry], kind: MusicEntryKind, matching query: String = "") -> [MusicEntry] {
        let q = PlayerName.key(query)
        var seen = Set<String>()
        let filtered = entries.filter { e in
            guard e.kind == kind else { return false }
            let title = e.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return false }
            if !q.isEmpty, !PlayerName.key(title).contains(q), !PlayerName.key(e.artist).contains(q) {
                return false
            }
            return seen.insert(e.id).inserted
        }
        return filtered.sorted { a, b in
            titlePrecedes(a, b)
        }
    }

    /// One artist's songs (by artist name, case/accents ignored), in the Songs
    /// list's title order. Includes imported files and both Apple Music accounts.
    public static func songs(ofArtist artist: String, in songs: [MusicEntry]) -> [MusicEntry] {
        let key = PlayerName.key(artist)
        guard !key.isEmpty else { return [] }
        var seen = Set<String>()
        let matching = songs.filter { s in
            s.kind == .song && PlayerName.key(s.artist) == key && seen.insert(s.id).inserted
        }
        return matching.sorted { a, b in titlePrecedes(a, b) }
    }

    /// Radio favourites for the station entity: non-empty names, unique station IDs,
    /// optionally filtered by name, sorted by station name. The saved order is not
    /// exposed: Siri and Shortcuts pick from an alphabetical list.
    public static func radioStations(_ presets: [RadioStation], matching query: String = "") -> [RadioStation] {
        let q = PlayerName.key(query)
        var seen = Set<String>()
        let filtered = presets.filter { s in
            let name = s.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !s.id.isEmpty else { return false }
            if !q.isEmpty, !PlayerName.key(name).contains(q) { return false }
            return seen.insert(s.id).inserted
        }
        return filtered.sorted { a, b in
            let an = a.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let bn = b.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if an != bn { return LibrarySort.precedes(an, bn) }
            return a.id < b.id
        }
    }

    private static func titlePrecedes(_ a: MusicEntry, _ b: MusicEntry) -> Bool {
        if a.title != b.title { return LibrarySort.precedes(a.title, b.title) }
        return a.id < b.id
    }
}

#if !CLIO_STORE
public typealias Nano7EntityCatalog = PlayerEntityCatalog
#endif
