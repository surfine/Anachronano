import Testing
@testable import NanoOnWatchCore

@Suite("Volume limit notice")
struct VolumeLimitNoticeTests {
    /// Whether each crown step in turn shows the notice.
    private func fires(_ steps: [Double], limit: Double, from start: Double = 0) -> [Bool] {
        var notice = VolumeLimitNotice()
        notice.sync(volume: start, limit: limit)
        return steps.map { notice.update(volume: $0, limit: limit) }
    }

    @Test("Reaching the limit from below fires once per approach")
    func oncePerApproach() {
        #expect(fires([0.5, 0.7, 0.7, 0.7, 0.6375, 0.7], limit: 0.7) == [false, true, false, false, false, true])
    }

    @Test("Turns that do not reach the limit never fire")
    func belowLimit() {
        #expect(fires([0.625, 0.65], limit: 0.7) == [false, false])
    }

    @Test("A volume already at the limit is not an arrival")
    func startsAtLimit() {
        #expect(fires([1, 0.5, 1], limit: 1, from: 1) == [false, false, true])
    }

    @Test("A lowered limit reached by clamping fires once")
    func loweredLimit() {
        var notice = VolumeLimitNotice()
        let first = notice.update(volume: 0.9, limit: 1)
        let clamped = notice.update(volume: 0.5, limit: 0.5)
        let after = notice.update(volume: 0.5, limit: 0.5)
        #expect([first, clamped, after] == [false, true, false])
    }
}
