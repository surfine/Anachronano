import Foundation
import Testing
@testable import NanoOnWatchCore

private struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private struct TestTrack: Equatable {
    var id: String
    var info: ClassicalInfo?
}

struct ClassicalWorksTests {
    // MARK: Title parser

    @Test("Parses classical work and movement titles")
    func parsesClassicalTitles() throws {
        let cases: [(title: String, work: String, number: Int?, name: String)] = [
            (
                "Symphony No. 5 in C minor, Op. 67: I. Allegro con brio",
                "Symphony No. 5 in C minor, Op. 67",
                1,
                "Allegro con brio"
            ),
            (
                "Cello Suite No. 1 in G Major, BWV 1007: I. Prélude",
                "Cello Suite No. 1 in G Major, BWV 1007",
                1,
                "Prélude"
            ),
            (
                "Piano Sonata No. 14 in C-Sharp Minor, Op. 27 No. 2 \"Moonlight\": III. Presto agitato",
                "Piano Sonata No. 14 in C-Sharp Minor, Op. 27 No. 2 \"Moonlight\"",
                3,
                "Presto agitato"
            ),
            (
                "Symphony No. 9 in D Minor, Op. 125: IV. Presto - Allegro assai",
                "Symphony No. 9 in D Minor, Op. 125",
                4,
                "Presto - Allegro assai"
            ),
            (
                "Goldberg Variations, BWV 988: Aria",
                "Goldberg Variations, BWV 988",
                nil,
                "Aria"
            ),
            (
                "The Four Seasons, Violin Concerto in F Minor, RV 297 \"Winter\": II. Largo",
                "The Four Seasons, Violin Concerto in F Minor, RV 297 \"Winter\"",
                2,
                "Largo"
            ),
            (
                "Eine kleine Nachtmusik, K. 525: II. Romanze. Andante",
                "Eine kleine Nachtmusik, K. 525",
                2,
                "Romanze. Andante"
            ),
        ]

        for item in cases {
            let info = try #require(ClassicalTitleParser.parse(item.title), "Failed to parse: \(item.title)")
            #expect(info.composer == nil)
            #expect(info.work == item.work)
            #expect(info.movementNumber == item.number)
            #expect(info.movementName == item.name)
            #expect(info.movementCount == nil)
        }
    }

    @Test("Rejects pop and non-classical titles")
    func rejectsNonClassicalTitles() {
        let titles = [
            "Bohemian Rhapsody",
            "Kill Bill: Vol. 1",
            "Act I: The Reason",
            "Interlude: II",
            "Chapter 1: Intro",
            "Love Story (Taylor's Version)",
            "Hello: I. Intro",
            "晴天",
            "Part II: The Return",
            "Remix: Original Mix",
        ]
        for title in titles {
            #expect(ClassicalTitleParser.parse(title) == nil, "Unexpected parse: \(title)")
        }
    }

    // MARK: Catalogue numbers

    @Test("Normalizes catalogue numbers in queries")
    func normalizesCatalogNumbers() {
        let cases: [(input: String, expected: String)] = [
            ("bwv1007", "BWV 1007"),
            ("BWV 1007", "BWV 1007"),
            ("BWV1007", "BWV 1007"),
            ("k525", "K. 525"),
            ("K 525", "K. 525"),
            ("K.525", "K. 525"),
            ("KV 525", "K. 525"),
            ("kv525", "K. 525"),
            ("K. 525", "K. 525"),
            ("op27 no2", "Op. 27 No. 2"),
            ("Op.27 No.2", "Op. 27 No. 2"),
            ("op. 27 no. 2", "Op. 27 No. 2"),
            ("op 67", "Op. 67"),
            ("rv 297", "RV 297"),
            ("hwv56", "HWV 56"),
            ("D960", "D. 960"),
            ("d 960", "D. 960"),
            ("bach bwv1007 prelude", "bach BWV 1007 prelude"),
            ("  bach   bwv1007   prelude  ", "bach BWV 1007 prelude"),
            ("kids", "kids"),
            ("opera", "opera"),
            ("don", "don"),
            ("k-pop", "k-pop"),
        ]

        for item in cases {
            #expect(ClassicalCatalogNumber.normalize(item.input) == item.expected)
        }
    }

    @Test("Offers canonical first and alternative spellings")
    func buildsCatalogVariants() {
        #expect(ClassicalCatalogNumber.variants("k525") == ["K. 525", "KV 525"])
        #expect(ClassicalCatalogNumber.variants("K. 525") == ["K. 525", "KV 525"])
        #expect(ClassicalCatalogNumber.variants("KV 525") == ["K. 525", "KV 525"])
        #expect(ClassicalCatalogNumber.variants("D960") == ["D. 960", "D 960"])
        #expect(ClassicalCatalogNumber.variants("d 960") == ["D. 960", "D 960"])
        #expect(ClassicalCatalogNumber.variants("bach bwv1007 prelude") == ["bach BWV 1007 prelude"])
        #expect(ClassicalCatalogNumber.variants("bach k525") == ["bach K. 525", "bach KV 525"])

        for query in ["k525", "D960", "op27 no2", "KV 525", "bach bwv1007 prelude"] {
            let result = ClassicalCatalogNumber.variants(query)
            #expect(result.first == ClassicalCatalogNumber.normalize(query))
            #expect(Set(result).count == result.count)
        }
    }

    // MARK: Grouping

    @Test("Groups consecutive movements and keeps single tracks alone")
    func groupsSections() throws {
        let symphony = ClassicalInfo(composer: "Beethoven", work: "Symphony No. 5", movementCount: 4)
        let items = [
            TestTrack(id: "song-a", info: nil),
            TestTrack(id: "m1", info: symphony),
            TestTrack(id: "m2", info: symphony),
            TestTrack(id: "m3", info: symphony),
            TestTrack(id: "m4", info: symphony),
            TestTrack(id: "song-b", info: nil),
        ]

        let sections = ClassicalGrouping.sections(items) { $0.info }
        #expect(sections.count == 3)
        #expect(sections.map(\.id) == [0, 1, 5])

        let first = sections[0]
        #expect(first.info == nil)
        #expect(first.items.map(\.id) == ["song-a"])

        let middle = sections[1]
        #expect(middle.info == symphony)
        #expect(middle.items.map(\.id) == ["m1", "m2", "m3", "m4"])

        let last = sections[2]
        #expect(last.info == nil)
        #expect(last.items.map(\.id) == ["song-b"])
    }

    @Test("Does not group a single movement or different composers")
    func doesNotGroupSingletons() {
        let beethoven = ClassicalInfo(composer: "Beethoven", work: "Symphony No. 5")
        let mahler = ClassicalInfo(composer: "Mahler", work: "Symphony No. 5")
        let items = [
            TestTrack(id: "a", info: beethoven),
            TestTrack(id: "b", info: mahler),
        ]

        let sections = ClassicalGrouping.sections(items) { $0.info }
        #expect(sections.count == 2)
        #expect(sections.allSatisfy { $0.info == nil })
        #expect(sections.map(\.items.count) == [1, 1])
    }

    // MARK: Shuffle

    @Test("Shuffles works as units while preserving movement order")
    func shufflesByWork() throws {
        let workA = ClassicalInfo(composer: "Composer A", work: "Work A")
        let workB = ClassicalInfo(composer: "Composer B", work: "Work B")
        let workC = ClassicalInfo(composer: "Composer C", work: "Work C")

        let items = [
            TestTrack(id: "a1", info: workA),
            TestTrack(id: "a2", info: workA),
            TestTrack(id: "a3", info: workA),
            TestTrack(id: "a4", info: workA),
            TestTrack(id: "b1", info: workB),
            TestTrack(id: "b2", info: workB),
            TestTrack(id: "b3", info: workB),
            TestTrack(id: "c1", info: workC),
            TestTrack(id: "c2", info: workC),
            TestTrack(id: "s1", info: nil),
            TestTrack(id: "s2", info: nil),
            TestTrack(id: "s3", info: nil),
        ]

        let units: [[String]] = [
            ["a1", "a2", "a3", "a4"],
            ["b1", "b2", "b3"],
            ["c1", "c2"],
            ["s1"],
            ["s2"],
            ["s3"],
        ]
        let originalUnitOrder = units.map(\.first)
        let sortedIDs = items.map(\.id).sorted()
        var sawDifferentUnitOrder = false

        for seed in 0..<50 {
            var rng = SplitMix64(seed: UInt64(seed))
            let output = ClassicalShuffle.queue(items, info: { $0.info }, using: &rng)
            let outputIDs = output.map(\.id)

            #expect(outputIDs.sorted() == sortedIDs, "Seed \(seed) did not produce a permutation")

            // Every work's movements appear contiguously and in their original order.
            for unit in units where unit.count > 1 {
                let positions = outputIDs.indices.filter { outputIDs[$0].hasPrefix(String(unit[0].prefix(1))) }
                #expect(positions.count == unit.count, "Seed \(seed) changed movement count")
                if let first = positions.first, let last = positions.last {
                    #expect(last - first + 1 == unit.count, "Seed \(seed) split work")
                    #expect(positions.map { outputIDs[$0] } == unit, "Seed \(seed) reordered movements")
                }
            }

            // Recover the unit order of the output.
            var unitOrder: [String?] = []
            var lastUnit: String?
            for track in output {
                let unit = units.first { $0.contains(track.id) }?.first
                if unit != lastUnit {
                    unitOrder.append(unit)
                    lastUnit = unit
                }
            }
            #expect(unitOrder.count == units.count, "Seed \(seed) did not keep units whole")
            if unitOrder != originalUnitOrder {
                sawDifferentUnitOrder = true
            }
        }

        #expect(sawDifferentUnitOrder, "No seed changed the unit order")
    }

    @Test("Leaves possessives and ordinary words alone")
    func leavesOrdinaryWords() {
        #expect(ClassicalCatalogNumber.normalize("Beethoven's 5th") == "Beethoven's 5th")
        #expect(ClassicalCatalogNumber.normalize("top 40 hits") == "top 40 hits")
        #expect(ClassicalCatalogNumber.normalize("vol 2") == "vol 2")
    }

    @Test("Keeps the playing work first when shuffling by work")
    func continuesCurrentWork() {
        let items: [(String?, Int)] = [(nil, 0), ("A", 1), ("A", 2), ("A", 3), (nil, 0), ("B", 1), ("B", 2)]
        let info: ((String?, Int)) -> ClassicalInfo? = { item in
            item.0.map { ClassicalInfo(work: $0, movementNumber: item.1) }
        }
        for seed in 0..<30 {
            var rng = SplitMix64(seed: UInt64(seed))
            let out = ClassicalShuffle.queue(items, continuingFrom: 2, info: info, using: &rng)
            #expect(out.count == items.count - 1)
            #expect(out[0].0 == "A" && out[0].1 == 2)
            #expect(out[1].0 == "A" && out[1].1 == 3)
            let b = out.indices.filter { out[$0].0 == "B" }
            #expect(b.count == 2 && b[1] == b[0] + 1 && out[b[0]].1 == 1)
            // Movement I came before the playing one; it is left out, not replayed.
            #expect(!out.contains { $0.0 == "A" && $0.1 == 1 })
        }
    }

    @Test("Clusters a title-sorted library by work and movement")
    func clustersWorks() {
        // Title order puts IX before V and splits the work around a song.
        let items: [(String?, Int, String)] = [("W", 1, "a"), ("W", 9, "b"), (nil, 0, "c"), ("W", 5, "d")]
        let out = ClassicalGrouping.clustered(items) { item in
            item.0.map { ClassicalInfo(work: $0, movementNumber: item.1) }
        }
        #expect(out.map(\.2) == ["a", "d", "b", "c"])
    }

    @Test("Resolves MusicKit fields first, then the title")
    func resolvesInfo() {
        let fromFields = ClassicalInfo.resolve(title: "Allegretto", composer: "Beethoven", workName: "Symphony No. 7",
                                               movementName: "Allegretto", movementNumber: 2, movementCount: 4)
        #expect(fromFields == ClassicalInfo(composer: "Beethoven", work: "Symphony No. 7", movementNumber: 2,
                                            movementCount: 4, movementName: "Allegretto"))
        let fromTitle = ClassicalInfo.resolve(title: "Cello Suite No. 1 in G Major, BWV 1007: I. Prélude",
                                              composer: "Bach", workName: nil, movementName: nil,
                                              movementNumber: nil, movementCount: nil)
        #expect(fromTitle?.composer == "Bach" && fromTitle?.movementNumber == 1)
        #expect(ClassicalInfo.resolve(title: "Kill Bill: Vol. 1", composer: nil, workName: nil,
                                      movementName: nil, movementNumber: nil, movementCount: nil) == nil)
        #expect(ClassicalInfo(work: "W", movementNumber: 4, movementName: "Presto").shortMovement == "IV. Presto")
    }

    @Test("Two recordings of one work in a row stay two groups")
    func splitsRecordings() {
        let titles = ["I. A", "II. B", "I. A", "II. B", "III. C"].map { "Symphony No. 7, Op. 92: \($0)" }
        let sections = ClassicalGrouping.sections(titles, info: { ClassicalTitleParser.parse($0) })
        #expect(sections.map(\.items.count) == [2, 3])
        #expect(sections.allSatisfy { $0.info != nil })
    }

    @Test("Reads a composer written before the work")
    func parsesComposerPrefix() throws {
        let cases: [(title: String, composer: String, work: String, number: Int?)] = [
            ("Beethoven: Symphony No. 5 in C Minor, Op. 67: I. Allegro con brio",
             "Beethoven", "Symphony No. 5 in C Minor, Op. 67", 1),
            ("J.S. Bach: Cello Suite No. 1 in G Major, BWV 1007: I. Prélude",
             "J.S. Bach", "Cello Suite No. 1 in G Major, BWV 1007", 1),
            ("Ludwig van Beethoven: Piano Sonata No. 8, Op. 13 \"Pathétique\": II. Adagio cantabile",
             "Ludwig van Beethoven", "Piano Sonata No. 8, Op. 13 \"Pathétique\"", 2),
        ]
        for item in cases {
            let info = try #require(ClassicalTitleParser.parse(item.title), "Failed to parse: \(item.title)")
            #expect(info.composer == item.composer)
            #expect(info.work == item.work)
            #expect(info.movementNumber == item.number)
        }
        // A work with a colon inside keeps it: the part before is not a name.
        let mass = try #require(ClassicalTitleParser.parse("Mass in B Minor, BWV 232: Kyrie: I. Kyrie eleison"))
        #expect(mass.composer == nil)
        #expect(mass.work == "Mass in B Minor, BWV 232: Kyrie")
        // MusicKit's composer wins over the title's.
        let resolved = ClassicalInfo.resolve(title: "Beethoven: Symphony No. 5 in C Minor, Op. 67: I. Allegro con brio",
                                             composer: "Ludwig van Beethoven", workName: nil, movementName: nil,
                                             movementNumber: nil, movementCount: nil)
        #expect(resolved?.composer == "Ludwig van Beethoven")
        #expect(resolved?.work == "Symphony No. 5 in C Minor, Op. 67")
        // With no composer from MusicKit, the title's is used.
        let fromTitle = ClassicalInfo.resolve(title: "Beethoven: Symphony No. 5 in C Minor, Op. 67: I. Allegro con brio",
                                              composer: nil, workName: nil, movementName: nil,
                                              movementNumber: nil, movementCount: nil)
        #expect(fromTitle?.composer == "Beethoven")
    }

    @Test func catalogNumbersMatchHoweverTheyAreTyped() {
        let suite = "Cello Suite No. 1 in G Major, BWV 1007: I. Prélude"
        #expect(ClassicalCatalogNumber.matches(suite, query: "bwv1007"))
        #expect(ClassicalCatalogNumber.matches(suite, query: "BWV 1007"))
        #expect(ClassicalCatalogNumber.matches(suite, query: "prelude"))
        #expect(!ClassicalCatalogNumber.matches(suite, query: "BWV 1008"))
        #expect(ClassicalCatalogNumber.matches("Eine kleine Nachtmusik, KV 525", query: "k525"))
        #expect(ClassicalCatalogNumber.matches("Serenade No. 13, K. 525", query: "KV 525"))
        #expect(ClassicalCatalogNumber.matches("Symphony No. 5 in C Minor, Op. 67", query: "op67"))
        #expect(!ClassicalCatalogNumber.matches("Symphony No. 5 in C Minor, Op. 67", query: "op6"))
        #expect(!ClassicalCatalogNumber.matches("anything", query: "  "))
    }
}
