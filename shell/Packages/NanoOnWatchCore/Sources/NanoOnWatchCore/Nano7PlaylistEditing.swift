import Foundation

/// Playlist creation and editing on the nano 7 (user guide MA1624 p.21–22): flick down in
/// Music › Playlists for Add / Edit, pick a category and tap items, Done makes
/// "New Playlist 1"; Edit shows delete circles beside items, Delete, Done.
/// The UI lives in the app (`Nano7MusicPlaylistEdit.swift`); this is the logic it uses.
public enum PlayerPlaylistNaming {
    /// SilverDB 0x0dad0ca9: "New Playlist %lu" / "新播放列表 %lu".
    public static let formatKey: UInt32 = 0x0dad_0ca9
    public static let englishFormat = "New Playlist %lu"

    public static func name(_ number: Int, format: String = englishFormat) -> String {
        format.replacingOccurrences(of: "%lu", with: String(number))
    }

    /// The number for the next new playlist: the smallest N ≥ 1 whose name is not
    /// taken by any of `existing` (guide: "New Playlist 1 (or New Playlist 2, and so
    /// on)"; reusing a freed number is inferred). Names in either language count.
    public static func nextNumber(existing: [String], formats: [String] = [englishFormat]) -> Int {
        let taken = Set(existing.map { $0.trimmingCharacters(in: .whitespaces) })
        var n = 1
        while formats.contains(where: { taken.contains(name(n, format: $0)) }) { n += 1 }
        return n
    }
}

/// What Add is building: a new playlist, or more items for an existing one
/// (the Add button in a playlist's edit bar, guide p.22 figure).
public struct PlayerPlaylistDraft: Equatable, Sendable {
    public enum Target: Equatable, Sendable {
        case newPlaylist
        case existing(id: String)
    }

    public let target: Target
    public private(set) var items: [MusicEntry] = []

    public init(target: Target) { self.target = target }

    /// Adds songs in order. A song already in the draft is not added twice (inferred:
    /// the guide only says "tap the items you want to add").
    public mutating func add(_ songs: [MusicEntry]) {
        var seen = Set(items.map(\.id))
        for s in songs where s.kind == .song && !seen.contains(s.id) {
            items.append(s)
            seen.insert(s.id)
        }
    }

    public func contains(_ id: String) -> Bool { items.contains { $0.id == id } }
}

/// Edit mode of one list: which row's delete circle was tapped (its Delete button
/// showing, firmware a11y 0x0dad0af3 "Double-tap to mark deletion" / 0x0dad0af4
/// "… to cancel deletion"). Tapping the same circle again cancels it.
public struct PlayerPlaylistEditState: Equatable, Sendable {
    public private(set) var isEditing = false
    public private(set) var armed: String?

    public init() {}

    public mutating func begin() { isEditing = true; armed = nil }
    public mutating func end() { isEditing = false; armed = nil }

    public mutating func toggleArm(_ id: String) {
        guard isEditing else { return }
        armed = armed == id ? nil : id
    }

    /// Delete was tapped: true if `id` was the armed row.
    public mutating func confirmDelete(_ id: String) -> Bool {
        guard isEditing, armed == id else { return false }
        armed = nil
        return true
    }
}

/// Edits the Apple Music API cannot make, kept only in this app ("removed from the
/// iPod nano"): MusicKit has no call to delete a playlist, and `MusicLibrary.edit`
/// only changes playlists this app created. Those stay unchanged in Apple Music.
public struct PlayerPlaylistOverlay: Codable, Equatable, Sendable {
    /// Playlists made by this app (`MusicLibrary.createPlaylist`): their items can be
    /// removed and reordered in Apple Music itself.
    public var createdByApp: Set<String> = []
    /// Playlists deleted on the nano, hidden in this app.
    public var hiddenPlaylists: Set<String> = []
    /// Per playlist: song IDs removed on the nano (every copy of that song).
    public var removedItems: [String: [String]] = [:]
    /// Per playlist: the song order set on the nano (grips, guide p.22 figure).
    public var order: [String: [String]] = [:]

    public init() {}

    public func visiblePlaylists(_ list: [MusicEntry]) -> [MusicEntry] {
        hiddenPlaylists.isEmpty ? list : list.filter { !hiddenPlaylists.contains($0.id) }
    }

    /// A playlist's songs as the nano shows them: removed songs left out, local order applied
    /// (songs not in the saved order keep their place after the ordered ones).
    public func apply(to songs: [MusicEntry], playlist id: String) -> [MusicEntry] {
        var out = songs
        if let removed = removedItems[id], !removed.isEmpty {
            let set = Set(removed)
            out.removeAll { set.contains($0.id) }
        }
        if let ids = order[id], !ids.isEmpty {
            var rank: [String: Int] = [:]
            for (i, s) in ids.enumerated() where rank[s] == nil { rank[s] = i }
            let indexed = out.enumerated().map { ($0.offset, $0.element) }
            out = indexed.sorted { a, b in
                switch (rank[a.1.id], rank[b.1.id]) {
                case let (x?, y?): x == y ? a.0 < b.0 : x < y
                case (_?, nil): true
                case (nil, _?): false
                case (nil, nil): a.0 < b.0
                }
            }.map(\.1)
        }
        return out
    }

    public mutating func hide(playlist id: String) {
        hiddenPlaylists.insert(id)
        removedItems[id] = nil
        order[id] = nil
    }

    public mutating func remove(song songID: String, from playlist: String) {
        var list = removedItems[playlist] ?? []
        if !list.contains(songID) { list.append(songID) }
        removedItems[playlist] = list
        order[playlist]?.removeAll { $0 == songID }
    }

    public mutating func setOrder(_ songIDs: [String], for playlist: String) {
        order[playlist] = songIDs
    }

    /// The playlist was edited in Apple Music itself: local changes for it no longer apply.
    public mutating func clearLocalEdits(for playlist: String) {
        removedItems[playlist] = nil
        order[playlist] = nil
    }

    /// Moves one row (a grip drag) and returns the new order.
    public static func move<T>(_ list: [T], from: Int, to: Int) -> [T] {
        guard list.indices.contains(from) else { return list }
        var out = list
        let item = out.remove(at: from)
        out.insert(item, at: min(max(0, to), out.count))
        return out
    }

    /// Target row of a grip drag: start row plus whole rows moved, clamped.
    public static func dragTarget(from: Int, translation: Double, rowHeight: Double, count: Int) -> Int {
        guard count > 0, rowHeight > 0 else { return from }
        let delta = Int((translation / rowHeight).rounded())
        return min(max(0, from + delta), count - 1)
    }
}

#if !CLIO_STORE
public typealias Nano7PlaylistNaming = PlayerPlaylistNaming
public typealias Nano7PlaylistDraft = PlayerPlaylistDraft
public typealias Nano7PlaylistEditState = PlayerPlaylistEditState
public typealias Nano7PlaylistOverlay = PlayerPlaylistOverlay
#endif
