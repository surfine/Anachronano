import Testing
@testable import NanoOnWatchCore

@Suite("Clock face in a taller canvas")
struct ClockFaceFrameTests {
    let white = PlateEdge(meanLuma: 241, lumaSD: 0)
    let darkPlain = PlateEdge(meanLuma: 5, lumaSD: 1.7)
    let floral = PlateEdge(meanLuma: 194, lumaSD: 14.1)

    @Test("Row summary: a flat row is plain, a striped one is not")
    func summary() {
        let flat = PlateEdge(rgbaRow: Array(repeating: [241, 241, 241, 255], count: 240).flatMap { $0 })
        #expect(abs(flat.meanLuma - 241) < 0.01 && flat.isPlain && flat.isLight)
        let stripes = PlateEdge(rgbaRow: (0..<240).flatMap { $0 % 2 == 0 ? [0, 0, 0, 255] : [200, 200, 200, 255] as [UInt8] })
        #expect(!stripes.isPlain)
    }

    @Test("At 240 there is nothing to fill")
    func at240() {
        let f = ClockFaceFrame(canvasHeight: 240, top: white, bottom: white, systemTimeBottom: 38)
        #expect(f.faceTop == 0 && f.topBand == 0 && f.bottomBand == 0)
    }

    @Test("Plain edges stretch, patterned edges go black, face centred")
    func hybrid() {
        let plain = ClockFaceFrame(canvasHeight: 286, top: darkPlain, bottom: darkPlain, systemTimeBottom: nil)
        #expect(plain.topFill == .stretchEdge && plain.bottomFill == .stretchEdge)
        #expect(plain.faceTop == 23)
        let patterned = ClockFaceFrame(canvasHeight: 286, top: floral, bottom: floral, systemTimeBottom: nil)
        #expect(patterned.topFill == .black && patterned.bottomFill == .black)
        let noPlate = ClockFaceFrame(canvasHeight: 286, top: nil, bottom: nil, systemTimeBottom: nil)
        #expect(noPlate.topFill == .black && noPlate.bottomFill == .black)
    }

    @Test("Light top under the system time: black band that holds the time")
    func lightTopUnderTime() {
        let f = ClockFaceFrame(canvasHeight: 286, top: white, bottom: white, systemTimeBottom: 38.7)
        #expect(f.topFill == .black && f.bottomFill == .stretchEdge)
        #expect(f.topBand >= 40.7 && f.bottomBand >= 0)
        #expect(abs(f.topBand + f.bottomBand - 46) < 0.01)
        // Time hidden (Debug): the white plate just stretches, centred.
        let debug = ClockFaceFrame(canvasHeight: 286, top: white, bottom: white, systemTimeBottom: nil)
        #expect(debug.topFill == .stretchEdge && debug.faceTop == 23)
        // Dark top under the time: nothing to fix.
        let dark = ClockFaceFrame(canvasHeight: 286, top: darkPlain, bottom: darkPlain, systemTimeBottom: 38.7)
        #expect(dark.topFill == .stretchEdge && dark.faceTop == 23)
    }
}
