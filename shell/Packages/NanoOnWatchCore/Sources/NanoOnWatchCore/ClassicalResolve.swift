import Foundation

extension ClassicalInfo {
    /// Work and movement from MusicKit's fields when it gives a work name, else
    /// from the title ("Symphony No. 5 in C minor, Op. 67: I. Allegro con brio").
    /// Nil for anything that is not a movement of a classical work.
    public static func resolve(title: String, composer: String?, workName: String?,
                               movementName: String?, movementNumber: Int?,
                               movementCount: Int?) -> ClassicalInfo? {
        let composer = composer.flatMap { $0.isEmpty ? nil : $0 }
        if let work = workName, !work.isEmpty {
            let parsed = ClassicalTitleParser.parse(title)
            let name = movementName.flatMap { $0.isEmpty ? nil : $0 } ?? parsed?.movementName
            return ClassicalInfo(composer: composer ?? parsed?.composer, work: work,
                                 movementNumber: movementNumber ?? parsed?.movementNumber,
                                 movementCount: movementCount, movementName: name)
        }
        guard var parsed = ClassicalTitleParser.parse(title) else { return nil }
        parsed.composer = composer ?? parsed.composer
        return parsed
    }
}

extension MusicEntry {
    /// The work this song is a movement of, when it is one.
    public var classicalInfo: ClassicalInfo? {
        guard kind == .song else { return nil }
        return ClassicalInfo.resolve(title: title, composer: composer, workName: workName,
                                     movementName: movementName, movementNumber: movementNumber,
                                     movementCount: movementCount)
    }
}

extension NowPlayingInfo {
    /// The work the playing song is a movement of, when it is one.
    public var classicalInfo: ClassicalInfo? {
        ClassicalInfo.resolve(title: title, composer: composer, workName: workName,
                              movementName: movementName, movementNumber: movementNumber,
                              movementCount: movementCount)
    }
}

/// Whether a track is classical music, which ClioPod sets in a serif face
/// (New York for Latin, GenWanMin2 TC for Chinese). Any one of: MusicKit
/// gives a work name; the title reads as a movement of a classical work and a
/// composer is known; a genre is Classical or one of its forms. "Classical
/// Crossover" alone is not: it is sung and sold as pop.
public enum ClassicalDetection {
    public static func isClassical(title: String, composer: String?, workName: String?,
                                   genres: [String]) -> Bool {
        if let workName, !workName.trimmingCharacters(in: .whitespaces).isEmpty { return true }
        let hasComposer = !(composer ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        if hasComposer, ClassicalTitleParser.parse(title) != nil { return true }
        return genres.contains { classicalGenres.contains(fold($0)) }
    }

    /// Apple Music's Classical genre and its sub-genres, in the storefront
    /// languages ClioPod ships; compared case- and accent-insensitively.
    static let classicalGenres: Set<String> = Set([
        "Classical", "Opera", "Orchestral", "Chamber Music", "Choral", "Art Song", "Baroque Era",
        "Classical Era", "Romantic Era", "Medieval Era", "Renaissance", "Modern Era", "Minimalism",
        "Avant-Garde", "Wedding Music", "Sacred", "Solo Instrumental", "Brass & Woodwinds",
        "Contemporary Era", "Impressionist", "High Classical",
        "古典", "古典音樂", "古典音乐", "歌劇", "歌剧", "管弦樂", "管弦乐", "室內樂", "室内乐",
        "クラシック", "Klassik", "Classique", "Clásica", "Classica",
    ].map(fold))

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespaces)
    }
}

extension NowPlayingInfo {
    /// Classical music: Now Playing, the mini player and the widgets use the serif face.
    public var isClassical: Bool {
        ClassicalDetection.isClassical(title: title, composer: composer, workName: workName,
                                       genres: genreNames ?? [])
    }
}

extension MusicEntry {
    /// Classical music, as for `NowPlayingInfo.isClassical`.
    public var isClassical: Bool {
        ClassicalDetection.isClassical(title: title, composer: composer, workName: workName,
                                       genres: genre.map { [$0] } ?? [])
    }
}

extension ClassicalInfo {
    /// "II. Allegretto": the movement as an album's track list writes it.
    public var shortMovement: String? {
        let name = movementName.flatMap { $0.isEmpty ? nil : $0 }
        switch (movementNumber, name) {
        case let (n?, name?): return "\(Self.roman(n)). \(name)"
        case let (n?, nil): return Self.roman(n)
        case let (nil, name?): return name
        case (nil, nil): return nil
        }
    }

    static func roman(_ n: Int) -> String {
        guard n > 0, n < 40 else { return String(n) }
        let table: [(Int, String)] = [(10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")]
        var rest = n
        var out = ""
        for (value, glyph) in table {
            while rest >= value { out += glyph; rest -= value }
        }
        return out
    }
}

extension NowPlayingInfo {
    /// For small surfaces that show two lines (widgets, the watch): the work as
    /// the title, the movement then the composer as the second line, the
    /// performers as the album line. Unchanged for anything that is not a
    /// movement of a classical work.
    public var compactClassical: NowPlayingInfo {
        guard let c = classicalInfo else { return self }
        var out = self
        out.title = c.work
        out.artist = [c.shortMovement, c.composer].compactMap { $0 }.joined(separator: " · ")
        out.album = artist
        // The title no longer reads as a movement: keep the work, so the
        // rewritten track is still known as classical.
        if (out.workName ?? "").isEmpty { out.workName = c.work }
        return out
    }
}

extension ClassicalShuffle {
    /// Shuffle by work from the song playing now: the rest of its work plays
    /// first, in order, then every other work and song in a random order. The
    /// work's movements before the playing one are left out: they were just
    /// heard, and on their own they would come back out of context.
    public static func queue<E, R: RandomNumberGenerator>(_ items: [E], continuingFrom start: Int,
                                                          info: (E) -> ClassicalInfo?,
                                                          using rng: inout R) -> [E] {
        guard items.indices.contains(start) else { return queue(items, info: info, using: &rng) }
        let sections = ClassicalGrouping.sections(items, info: info)
        guard let current = sections.first(where: { start >= $0.id && start < $0.id + $0.items.count })
        else { return queue(items, info: info, using: &rng) }
        let head = Array(current.items[(start - current.id)...])
        var rest = items
        rest.removeSubrange(current.id..<(current.id + current.items.count))
        return head + queue(rest, info: info, using: &rng)
    }

    /// True when the list holds at least one work of two or more movements.
    public static func hasWorks<E>(_ items: [E], info: (E) -> ClassicalInfo?) -> Bool {
        ClassicalGrouping.sections(items, info: info).contains { $0.info != nil }
    }
}

extension ClassicalGrouping {
    /// Brings each work's movements together, in movement order, where the
    /// work first appears (a library sorted by title can split them, and
    /// "IX" sorts before "V"). Everything else keeps its place.
    public static func clustered<E>(_ items: [E], info: (E) -> ClassicalInfo?) -> [E] {
        var firstIndex: [ClassicalWorkKey: Int] = [:]
        let keyed: [(item: E, rank: Int, movement: Int, index: Int)] = items.enumerated().map { i, item in
            guard let c = info(item) else { return (item, i, 0, i) }
            let key = ClassicalWorkKey(composer: c.composer, work: c.work)
            let first = firstIndex[key] ?? i
            if firstIndex[key] == nil { firstIndex[key] = i }
            return (item, first, c.movementNumber ?? Int.max, i)
        }
        return keyed.sorted { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.movement != b.movement { return a.movement < b.movement }
            return a.index < b.index
        }.map(\.item)
    }
}

/// One work by one composer, as a dictionary key.
struct ClassicalWorkKey: Hashable {
    var composer: String?
    var work: String
}
