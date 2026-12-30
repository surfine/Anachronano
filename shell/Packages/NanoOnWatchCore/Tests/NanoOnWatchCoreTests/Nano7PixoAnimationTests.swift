import Foundation
import Testing
@testable import NanoOnWatchCore

// The bytes below are copied from firmware/osos.dec (nano 7 1.1.2): T10N resources at
// the file offsets given, and the pop table at 0x0872d64c (file 0x72da4c). The tests
// check that Core reads them as the OS does and that each table row in
// `Nano7Transitions` is what the bytes say.
@Suite("Pixo OS animation (firmware)")
struct Nano7PixoAnimationTests {
    private static func bytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            out.append(UInt8(hex[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    /// (T10N bytes, sub-animation curve byte, expected row).
    static let rows: [(String, UInt8, PixoTiming)] = [
        // file 0x897908, ANIM 3 TCAR curve 2
        ("00000000030000005918ad0d0e0100000000000000000000010000", 2, Nano7Transitions.navigationPush),
        // file 0x897bfc, ANIM 30 four TCAR curve 3
        ("000000001e0000007418ad0d0e0100000000000000000000010000", 3, Nano7Transitions.appOpen),
        // file 0x897c18, ANIM 31 subs inherit (0)
        ("000000001f0000007518ad0df50000000000000000000000020000", 0, Nano7Transitions.appClose),
        // file 0x897b8c / 0x897ba8, ANIM 26/27 TOAR inherit
        ("000000001a0000007018ad0d780000000000000000000000020000", 0, Nano7Transitions.nowPlayingControlsShow),
        ("000000001b0000007118ad0d2c0100000000000000000000020000", 0, Nano7Transitions.nowPlayingControlsHide),
        // file 0x8980b0 / 0x8980cc, ANIM 75/76 TOAR inherit
        ("000000004b0000009f18ad0daf000000af00000000000000030000", 0, Nano7Transitions.radioControlsShow),
        ("000000004c000000a018ad0d780000000000000000000000040000", 0, Nano7Transitions.radioControlsHide),
        // file 0x897978, ANIM 7 TCAR curve 2
        ("00000000070000005d18ad0d0e0100000000000000000000010000", 2, Nano7Transitions.swipeBackFinish),
    ]

    @Test("T10N bytes convert to the table's rows (ms, curve, resource)")
    func conversion() {
        for (hex, sub, row) in Self.rows {
            #expect(PixoTiming(t10n: Self.bytes(hex), subCurve: sub) == row)
        }
        #expect(Nano7Transitions.trackListSlide.timing == Nano7Transitions.navigationPush)
        #expect(Nano7Transitions.appOpen.duration == 0.27)
        #expect(Nano7Transitions.radioControlsShow.delay == 0.175)
        #expect(PixoTiming(t10n: [0, 1]) == nil)
    }

    @Test("Curves: linear, 1-(1-t)^2, t^2, hold; quadratics equal their cubic Béziers")
    func curves() {
        for t in stride(from: 0.0, through: 1.0, by: 0.05) {
            #expect(PixoCurve.linear.value(t) == t)
            #expect(abs(PixoCurve.quadEaseOut.value(t) - (1 - (1 - t) * (1 - t))) < 1e-12)
            #expect(abs(PixoCurve.quadEaseIn.value(t) - t * t) < 1e-12)
            for c in [PixoCurve.linear, .quadEaseOut, .quadEaseIn] {
                let cp = c.cubicControlPoints!
                #expect(abs(PixoCurve.cubicY(cp, at: t) - c.value(t)) < 1e-12)
            }
        }
        #expect(PixoCurve.hold.value(0.99) == 0 && PixoCurve.hold.value(1) == 1)
        // The 270 ms ease-out at 135 ms is 3/4 of the way.
        #expect(abs(Nano7Transitions.appOpen.progress(atSeconds: 0.135) - 0.75) < 1e-12)
        #expect(Nano7Transitions.radioControlsShow.progress(atSeconds: 0.175) == 0)
    }

    @Test("Pop table matches the firmware floats and interpolates between them")
    func popTable() {
        let raw = Self.bytes("000000006e19b73eb5b4b43d6e19b73ef1f0f03d9c01bd3e9796163eabe9cf3eb5b4343e6f5af03ed3d2523e78ea0d3ff1f0703e8a4c263f8887873e421b3e3f9796963e622f533fa6a5a53ee5aa643fb5b4b43ebd81723fc4c3c33ed3017d3fd3d2d23e1949823fe2e1e13e81c9843ff1f0f03e7f30863f0000003f8da1863f8887073ff8dc843f0f0f0f3f0735833f9796163f57a8813f1e1e1e3ffa39803fa6a5253fb1e27d3f2d2d2d3f1db47b3fb5b4343fe4137a3f3c3c3c3f735e793fc4c3433f1d99793f4b4b4b3f65357a3fd3d2523f39177b3f5a5a5a3fe9227c3fe2e1613f533d7d3f6969693f2b497e3ff1f0703f4a2a7f3f7878783fc2c57f3f0000803f0000803f")
        func f(_ i: Int) -> Double {
            Double(Float(bitPattern: UInt32(raw[i]) | UInt32(raw[i + 1]) << 8 | UInt32(raw[i + 2]) << 16 | UInt32(raw[i + 3]) << 24))
        }
        #expect(raw.count == 33 * 8)
        for (k, p) in PixoPopTable.points.enumerated() {
            #expect(abs(f(k * 8) - p.t) < 5e-5)
            #expect(abs(f(k * 8 + 4) - p.v) < 5e-5)
        }
        #expect(PixoPopTable.value(0) == 0.3576)
        #expect(PixoPopTable.value(0.5) == 1.0518)
        #expect(PixoPopTable.value(1) == 1)
        #expect(abs(PixoPopTable.value(0.25) - (0.6496 + 0.0147 / 0.0294 * (0.7426 - 0.6496))) < 1e-9)
    }

    @Test("App zoom: the scale about the anchor traces the icon-to-screen rects")
    func zoom() {
        let l = Nano7HomeLayout(canvasHeight: 432)
        for slot in 0..<l.iconsPerPage {
            let z = l.launchZoom(slot: slot), o = l.iconOrigin(slot), s = Nano7HomeLayout.iconSize
            // At the start the screen maps onto the icon rect.
            #expect(abs(z.anchorX * 240 * (1 - z.scaleX) - o.x) < 1e-9)
            #expect(abs(z.anchorY * 432 * (1 - z.scaleY) - o.y) < 1e-9)
            #expect(abs(240 * z.scaleX - s) < 1e-9 && abs(432 * z.scaleY - s) < 1e-9)
        }
    }

    // TSBItemView jiggle. Pool at 0x081b7af8 (file 0x1b7ef8): −2.02, (other), (fn ptr),
    // +2.02, 0.2, 0.05, 1000. Instructions: file 0x1b7e92 `movs r2, #0x7d`, file 0x1b8004
    // `movs r4, #0x3e`.
    @Test("Jiggle: ±2.02° every 125 ms, offsets every 62 ms, start offset in 50 ms steps")
    func jiggle() {
        let pool = Self.bytes("ae4701c0000000226fb84108ae470140cccc4c3ecdcc4c3d00007a44")
        func w(_ i: Int) -> UInt32 {
            UInt32(pool[i]) | UInt32(pool[i + 1]) << 8 | UInt32(pool[i + 2]) << 16 | UInt32(pool[i + 3]) << 24
        }
        #expect(PixoJiggle.rotationKeyframes == [Double(Float(bitPattern: w(0))), Double(Float(bitPattern: w(12)))])
        #expect(abs(PixoJiggle.angleDegrees - 2.02) < 1e-6)
        #expect(w(16) == 0x3e4c_cccc && w(20) == 0x3d4c_cccd && w(24) == 0x447a_0000)
        // Thumb `movs rN, #imm8` is imm8 then 0x20|N.
        #expect(Self.bytes("7d22") == [UInt8(PixoJiggle.rotationStepMS), 0x22])
        #expect(Self.bytes("3e24") == [UInt8(PixoJiggle.offsetStepMS), 0x24])
        #expect(PixoJiggle.offsetKeyframeCount == 4)

        // Start offsets: multiples of 50 ms from 50 to 10 000.
        #expect(PixoJiggle.startOffsetMS(random: 0) == 50)
        #expect(PixoJiggle.startOffsetMS(random: 4) == 50)
        #expect(PixoJiggle.startOffsetMS(random: 5) == 100)
        #expect(PixoJiggle.startOffsetMS(random: 999) == 10_000)
        for r in stride(from: 0, to: 2000, by: 7) {
            let ms = PixoJiggle.startOffsetMS(random: r)
            #expect(ms % 50 == 0 && (50...10_000).contains(ms))
        }
        // Offsets: −1 for the lower half of random() % 1000, else 0.
        #expect(PixoJiggle.offsetComponent(random: 0) == -1)
        #expect(PixoJiggle.offsetComponent(random: 499) == -1)
        #expect(PixoJiggle.offsetComponent(random: 500) == 0)
        #expect(PixoJiggle.offsetComponent(random: 1999) == 0)

        // The rotation loops −2.02 → +2.02 → −2.02 over 250 ms, linear.
        let a = PixoJiggle.angleDegrees
        #expect(abs(PixoJiggle.rotation(startMS: 100, atMS: 100) + a) < 1e-12)
        #expect(abs(PixoJiggle.rotation(startMS: 100, atMS: 162.5)) < 1e-12)
        #expect(abs(PixoJiggle.rotation(startMS: 100, atMS: 225) - a) < 1e-12)
        #expect(abs(PixoJiggle.rotation(startMS: 100, atMS: 350) + a) < 1e-12)
        #expect(abs(PixoJiggle.rotation(startMS: 100, atMS: 0) - PixoJiggle.rotation(startMS: 100, atMS: 250)) < 1e-12)
        // Four offset keyframes: back to the first after 4 × 62 ms.
        let k: [Double] = [-1, 0, 0, -1]
        #expect(PixoJiggle.value(k, stepMS: 62, startMS: 50, atMS: 50 + 31) == -0.5)
        #expect(PixoJiggle.value(k, stepMS: 62, startMS: 50, atMS: 50 + 248) == -1)
    }

    // TAppleMarqueeView_Base: file 0x27636e (`ldrh`; `add r0, r0, r0, lsl #1`; `lsls r0, #1`;
    // `b`; `movs r0, #0x18`), file 0x275752 `adds.w sb, r0, #0x11`, file 0x2756fc
    // `vmov.f32 s0, #1.0; vdiv.f32 s16, s0, s17`.
    @Test("Marquee: 6-space (or 24 px) gap, 17 ms start, 1 px per frame")
    func marquee() {
        let gap = Self.bytes("bdf8000000eb4000400000e01820")
        #expect(gap[4...7] == [0x00, 0xeb, 0x40, 0x00])   // r0 + r0·2 = 3·r0
        #expect(gap[8...9] == [0x40, 0x00])               // lsls r0, r0, #1 → 6·r0
        #expect(gap[12] == UInt8(PixoMarquee.fallbackGapPX) && gap[13] == 0x20)
        #expect(PixoMarquee.gapSpaces == 3 * 2)
        let start = Self.bytes("00f11109")
        #expect(start[2] == UInt8(PixoMarquee.startDelayMS))
        // vmov.f32 s0, #1.0 (imm 0x70): rate 1 / distance per frame → 1 px per frame.
        #expect(Self.bytes("b7ee000a80ee288a")[0...3] == [0xb7, 0xee, 0x00, 0x0a])
        #expect(PixoMarquee.pxPerFrame == 1)
        #expect(PixoMarquee.travel(textWidth: 100, gap: 24) == 124)
    }

    @Test("Scroll friction: 0.998 per ms")
    func scroll() {
        #expect(abs(PixoScroll.velocity(1, afterMS: 1000) - pow(0.998, 1000)) < 1e-12)
        // A flick of 1 px/ms travels at most 0.998 / 0.002 = 499 px.
        #expect(abs(PixoScroll.distance(1, afterMS: 1e6) - 499) < 1e-6)
    }
}

@Suite("ON/OFF switch (TSilverToggleSliderView)")
struct Nano7ToggleSliderTests {
    @Test("on: the knob's right border is the window's last column but one, under the cap")
    func onKnobAtRight() {
        let right = Nano7ToggleSlider.knobInTrack.upperBound + Nano7ToggleSlider.trackOffset(on: true)
        #expect(right == Nano7ToggleSlider.windowWidth - 2)
    }

    @Test("off: the knob's left border is the window's first column")
    func offKnobAtLeft() {
        #expect(Nano7ToggleSlider.knobInTrack.lowerBound + Nano7ToggleSlider.trackOffset(on: false) == 0)
    }

    @Test("off: the track still covers the window up to the right cap (no gap shows)")
    func offTrackCoversWindow() {
        // Track 91 wide; the right cap of n7_0117/0118 is the last 4 columns.
        #expect(91 + Nano7ToggleSlider.trackOffset(on: false) >= Nano7ToggleSlider.windowWidth - 4)
    }

    @Test("slide: 41 px at 500 px/s, linear")
    func slide() {
        #expect(Nano7ToggleSlider.slideDistance == 41)
        #expect(Nano7ToggleSlider.slide.durationMS == 82)
        #expect(Nano7ToggleSlider.slide.curve == .linear)
    }

    @Test("track bitmap per language")
    func bitmaps() {
        #expect(Nano7ToggleSlider.trackBitmap(language: "en") == 111)
        #expect(Nano7ToggleSlider.trackBitmap(language: "zh_TW") == 113)
        #expect(Nano7ToggleSlider.trackBitmap(language: "ja") == 115)
    }
}
