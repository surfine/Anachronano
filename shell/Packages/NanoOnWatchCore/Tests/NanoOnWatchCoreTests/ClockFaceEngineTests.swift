import Foundation
import Testing
@testable import NanoOnWatchCore

/// The moment every firmware composite was rendered at.
private func referenceAngles(hour: Int = 10, minute: Int = 9, second: Int = 26, day: Int = 24) -> ClockAngles {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let date = calendar.date(from: DateComponents(
        year: 2011, month: 4, day: day, hour: hour, minute: minute, second: second
    ))!
    return ClockAngles(date: date, calendar: calendar)
}

@Suite("Clock face engine")
struct ClockFaceEngineTests {
    @Test("Every face has a preview and a plate, and the catalog covers all 38")
    func catalogCoversEveryFace() {
        #expect(ClockFaceID.allCases.count == 38)
        for face in ClockFaceID.allCases {
            let model = face.model
            #expect(model.id == face)
            #expect(!model.previewAsset.isEmpty)
            #expect(model.plate != nil || face == .fitnessLED)
            #expect(model.isFrozenComposite == !ClockFaceCatalog.verifiedIDs.contains(face))
        }
    }

    @Test("Main hands sit at the composite's angles at the reference moment")
    func handsMatchCompositeAngles() {
        let angles = referenceAngles()
        let model = ClockFaceID.daySubdialSilver.model
        let handAngles = model.handAngles(angles)
        #expect(handAngles.count == 3)
        #expect(abs(handAngles[0] - 305.0) < 2.0)
        #expect(abs(handAngles[1] - 54.0) < 2.0)
        #expect(abs(handAngles[2] - 156.0) < 2.0)
    }

    @Test("Floral hands follow their fitted angles, not the crossed drivers in the spec")
    func floralDrivers() {
        let angles = referenceAngles()
        let handAngles = ClockFaceID.floralBlue.model.handAngles(angles)
        #expect(handAngles.count == 3)
        #expect(abs(handAngles[0] - 54.0) < 2.0)
        #expect(abs(handAngles[1] - 305.0) < 2.0)
        #expect(abs(handAngles[2] - 156.0) < 2.0)
    }

    @Test("Weekday ring steps 360/7 clockwise from its Sunday angle")
    func weekdayRingSteps() {
        let model = ClockFaceID.daySubdialSilver.model
        let sunday = model.layerAngles(referenceAngles(day: 24))[0]
        #expect(abs(sunday - 301.0) < 0.001)
        let monday = model.layerAngles(referenceAngles(day: 25))[0]
        #expect(abs(monday - (301.0 + 360.0 / 7.0)) < 0.001)
    }

    @Test("Typographic face draws the composite's glyphs at the composite's positions")
    func boldDigitalGlyphs() {
        let glyphs = ClockFaceID.boldDigital.model.glyphs(referenceAngles(), is24Hour: false, steps: 0)
        // hour "10", colon, minute "09", second "26", meridiem "AM"
        #expect(glyphs.count == 2 + 1 + 2 + 2 + 2)
        #expect(glyphs[0].asset == "n6_0919" && glyphs[0].x == -60 && glyphs[0].y == 15)
        #expect(glyphs[1].asset == "n6_0918" && glyphs[1].x == 38)
        #expect(glyphs[2].asset == "n6_0928")
        #expect(glyphs[3].asset == "n6_0932" && glyphs[4].asset == "n6_0941")
        #expect(glyphs[5].asset == "n6_0944" && glyphs[6].asset == "n6_0948")
        #expect(glyphs[7].asset == "n6_0929" && glyphs[8].asset == "n6_0931")
    }

    @Test("24-hour mode drops the meridiem pair and shows the 24-hour value")
    func boldDigitalTwentyFourHour() {
        let glyphs = ClockFaceID.boldDigital.model.glyphs(referenceAngles(), is24Hour: true, steps: 0)
        #expect(glyphs.count == 7)
        #expect(glyphs[0].asset == "n6_0919")
        let evening = ClockFaceID.boldDigital.model.glyphs(
            referenceAngles(hour: 22), is24Hour: true, steps: 0
        )
        #expect(evening[0].asset == "n6_0920" && evening[1].asset == "n6_0920")
    }

    @Test("Fitness face prints M-dd and right-aligns the step count")
    func fitnessFields() {
        let glyphs = ClockFaceID.fitnessLED.model.glyphs(referenceAngles(), is24Hour: false, steps: 24680)
        // weekday, "4-24", hour, colon, minute, steps
        #expect(glyphs[0].asset == "n6_0733")
        #expect(glyphs[1].asset == "n6_0715" && glyphs[1].x == 124)
        #expect(glyphs[2].asset == "n6_0721" && glyphs[2].x == 155)
        #expect(glyphs[3].asset == "n6_0713" && glyphs[4].asset == "n6_0715")
        #expect(glyphs.last?.tintHex == 0x9DBFC5)

        let short = ClockFaceID.fitnessLED.model.glyphs(referenceAngles(), is24Hour: false, steps: 123)
        let stepGlyphs = short.suffix(3).sorted { $0.x < $1.x }
        #expect(stepGlyphs.map(\.x) == [190, 204, 218])
        #expect(stepGlyphs.map(\.asset) == ["n6_0810", "n6_0811", "n6_0812"])
    }

    @Test("Dot Matrix lights the hour ring up to the current hour and blacks the rest")
    func hourRing() {
        let glyphs = ClockFaceID.flipLED.model.glyphs(referenceAngles(), is24Hour: false, steps: 0)
        let ring = glyphs.prefix(12)
        #expect(ring.prefix(10).allSatisfy { $0.tintHex == nil })
        #expect(ring.suffix(2).allSatisfy { $0.tintHex == 0x000000 })
        #expect(glyphs.suffix(2).map(\.asset) == ["n6_0893", "n6_0902"])
    }

    @Test("A single-digit day is centred between its two slots")
    func centredSingleDigit() {
        let field = ClockField(
            kind: .dayOfMonth, align: .center,
            slots: [
                ClockSlot(x: 41, y: 109, digits: ["a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9"]),
                ClockSlot(x: 57, y: 109, digits: ["b0", "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8", "b9"]),
            ]
        )
        let two = field.glyphs(referenceAngles(day: 24), is24Hour: false, steps: 0)
        #expect(two.map(\.x) == [41, 57])
        let one = field.glyphs(referenceAngles(day: 4), is24Hour: false, steps: 0)
        #expect(one.count == 1)
        #expect(one[0].asset == "a4")
        #expect(one[0].x == 49) // 41 + half the 16px pitch
    }

    @Test("A composite time readout draws hour, colon and minute from one field")
    func compositeTimeField() {
        let digits = ["h0", "h1", "h2", "h3", "h4", "h5", "h6", "h7", "h8", "h9"]
        let field = ClockField(
            kind: .time, align: .left,
            slots: [
                ClockSlot(x: 0, y: 0, digits: digits),
                ClockSlot(x: 20, y: 0, digits: digits),
                ClockSlot(x: 40, y: 9, literal: "colon"),
                ClockSlot(x: 47, y: 0, digits: digits),
                ClockSlot(x: 67, y: 0, digits: digits),
            ],
            format: "HH:mm"
        )
        let glyphs = field.glyphs(referenceAngles(), is24Hour: false, steps: 0)
        #expect(glyphs.map(\.asset) == ["h1", "h0", "colon", "h0", "h9"])
        #expect(glyphs.map(\.x) == [0, 20, 40, 47, 67])

        let evening = field.glyphs(referenceAngles(hour: 22, minute: 4), is24Hour: true, steps: 0)
        #expect(evening.map(\.asset) == ["h2", "h2", "colon", "h0", "h4"])

        let morning = field.glyphs(referenceAngles(hour: 9, minute: 5), is24Hour: false, steps: 0)
        #expect(morning.map(\.asset) == ["h0", "h9", "colon", "h0", "h5"])
    }

    @Test("Time templates pad each token to the length of its own run")
    func timeTemplateWidths() {
        #expect(ClockField.formatted("H:mm:ss", angles: referenceAngles(hour: 9, minute: 5, second: 3),
                                    is24Hour: false) == "9:05:03")
        #expect(ClockField.formatted("HH:mm", angles: referenceAngles(hour: 22), is24Hour: true) == "22:09")
        #expect(ClockField.formatted("dd", angles: referenceAngles(day: 4), is24Hour: false) == "04")
        #expect(ClockField.formatted("HH:mm", angles: referenceAngles(hour: 22), is24Hour: false) == "10:09")
    }

    @Test("The meridiem bitmap follows the half-day and disappears in 24-hour mode")
    func meridiemNames() {
        let field = ClockField(kind: .meridiem, slots: [ClockSlot(x: 151, y: 178)], names: ["am", "pm"])
        #expect(field.glyphs(referenceAngles(hour: 10), is24Hour: false, steps: 0).map(\.asset) == ["am"])
        #expect(field.glyphs(referenceAngles(hour: 22), is24Hour: false, steps: 0).map(\.asset) == ["pm"])
        #expect(field.glyphs(referenceAngles(hour: 10), is24Hour: true, steps: 0).isEmpty)
    }

    @Test("Chrono prints APR, the day, HH:mm, the seconds and AM from the composite's assets")
    func chronoFields() {
        #expect(ClockFaceCatalog.verifiedIDs.contains(.chronoSilver))
        let glyphs = ClockFaceID.chronoSilver.model.glyphs(referenceAngles(), is24Hour: false, steps: 0)
        #expect(glyphs.count == 11)
        #expect(glyphs[0].asset == "n6_0586") // APR
        #expect(glyphs[1].asset == "n6_0575" && abs(glyphs[1].x - 105) < 1) // day "2"
        #expect(glyphs[2].asset == "n6_0577" && abs(glyphs[2].x - 120) < 1) // day "4"
        #expect(glyphs[3].asset == "n6_0550" && glyphs[4].asset == "n6_0549") // "10"
        #expect(glyphs[5].asset == "n6_0559") // colon
        #expect(glyphs[6].asset == "n6_0549" && glyphs[7].asset == "n6_0558") // "09"
        #expect(glyphs[8].asset == "n6_0563" && glyphs[9].asset == "n6_0567") // "26"
        #expect(glyphs[10].asset == "n6_0571") // AM
    }

    @Test("Hour and minute fields zero-pad to their slot count")
    func zeroPadding() {
        let model = ClockFaceID.nixie.model
        let glyphs = model.glyphs(referenceAngles(hour: 9, minute: 5, second: 3), is24Hour: false, steps: 0)
        #expect(glyphs[0].asset == "n6_0617") // hour "09" -> 0
        #expect(glyphs[1].asset == "n6_0626") // 9
        #expect(glyphs[3].asset == "n6_0617") // minute "05" -> 0
        #expect(glyphs[5].asset == "n6_0629") // second "03" -> 0
    }

    @Test("Classic prints the firmware's Sun 24 as font text over the date window")
    func classicDateWindow() {
        let model = ClockFaceID.classicWhite.model
        #expect(ClockFaceCatalog.verifiedIDs.contains(.classicWhite))
        #expect(ClockFaceCatalog.verifiedIDs.contains(.classicBlack))
        #expect(model.hands.count == 3)
        #expect(model.layers.count == 1)
        #expect(model.layers[0].asset == "n6_0504")
        #expect(model.layers[0].centerX == 123 && model.layers[0].centerY == 173)
        let texts = model.texts(referenceAngles(), is24Hour: false, steps: 0)
        #expect(texts.count == 2)
        #expect(texts[0].string == "Sun" && texts[0].x == 96 && texts[0].y == 166)
        #expect(texts[1].string == "24" && texts[1].x == 135 && texts[1].y == 166)
        #expect(texts[0].tintHex == 0x9C9C9C)
        #expect(texts[0].fontName == "Helvetica-Bold" && texts[0].fontSize == 13)
        // The red second hand sweeps; the hour and minute hands step in whole minutes.
        let angles = referenceAngles()
        let handAngles = model.handAngles(angles)
        #expect(abs(handAngles[0] - 304.5) < 0.001)
        #expect(abs(handAngles[1] - 54.0) < 0.001)
        #expect(abs(handAngles[2] - 156.0) < 0.001)
    }
}
