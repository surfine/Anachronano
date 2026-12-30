import Testing
@testable import NanoOnWatchCore

@Suite("A–Z index and editorial notes")
struct ListIndexAndNotesTests {
    @Test func sectionsRunDownTheAlphabet() {
        let titles = ["夜車", "1999", "The Beatles", "Zebra", "Élan", "海邊的信", "Blue", "A"]
        let sections = AlphabetIndex.sections(titles, title: \.self)
        #expect(sections.map(\.letter) == ["A", "B", "E", "H", "Y", "Z", "#"])
        #expect(sections[1].items == ["The Beatles", "Blue"])
        #expect(sections.flatMap(\.items).count == titles.count)
    }

    @Test func emptyAndSymbolTitlesGoLast() {
        #expect(AlphabetIndex.letter(for: "  ") == "#")
        #expect(AlphabetIndex.letter(for: "(Sittin' On) The Dock") == "#")
    }

    @Test func notesOnlyForTheRightArtist() {
        #expect(EditorialNotesMatch.sameArtist("鄧紫棋", "G.E.M. 邓紫棋"))
        #expect(EditorialNotesMatch.sameArtist("Beyoncé", "BEYONCE"))
        #expect(!EditorialNotesMatch.sameArtist("Air", "Airbourne"))
        #expect(!EditorialNotesMatch.sameArtist("June Avery", "Avril Lavigne"))
        #expect(!EditorialNotesMatch.sameArtist("", "Air"))
    }

    @Test func notesOnlyForTheRightAlbum() {
        #expect(EditorialNotesMatch.sameAlbum(title: "Abbey Road (Remastered)", artist: "The Beatles",
                                              candidateTitle: "Abbey Road", candidateArtist: "The Beatles"))
        #expect(!EditorialNotesMatch.sameAlbum(title: "Greatest Hits", artist: "Queen",
                                               candidateTitle: "Greatest Hits", candidateArtist: "ABBA"))
        #expect(!EditorialNotesMatch.sameAlbum(title: "Night Train", artist: "白日夢工廠",
                                               candidateTitle: "Night", candidateArtist: "白日夢工廠"))
    }

    @Test func languageFollowsTheTextAndTheApp() {
        let english = EditorialNotesMatch.language(of: "The band's last recorded album is <i>Abbey Road</i>, and it sounds like a farewell.")
        #expect(english == "en")
        #expect(!EditorialNotesMatch.isReadable("en", for: "zh-Hans-CN"))
        #expect(EditorialNotesMatch.isReadable("zh-Hant", for: "zh-Hans-CN"))
        #expect(EditorialNotesMatch.defaultLanguage(preferred: "zh-HK") == "zh-Hant-TW")
        #expect(EditorialNotesMatch.defaultLanguage(preferred: "zh-Hans-TW") == "zh-Hans-CN")
        #expect(EditorialNotesMatch.defaultLanguage(preferred: "fr-FR") == "en-US")
    }
}
