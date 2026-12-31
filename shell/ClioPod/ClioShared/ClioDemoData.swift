import Foundation
import NanoOnWatchCore

/// Debug-only stand-in lyrics for the demo songs, used when the launch arguments
/// ask for the demo data. Original text, not any real song's lyrics.
enum ClioDemoData {
    /// `-clioTranscriptDemo YES`: Chinese transcript lines of every length.
    static let transcript: [PodcastCue] = [
        "多家航司集中增加国际航班", "根据第一财经的报道", "今年11月进入民航的传统淡季之后",
        "国航东航还有南航等等航司都在持续增加国际航线", "近期不少城市的商场里都开出了主打一人食的板前寿喜烧专门店",
        "这类门店面积不大", "通常只有三十来个座位", "顾客沿着吧台落座", "每个人会有单独的一口独立的小锅",
        "随着大众汽车的经营危机加深", "部分机构投资者正在加大对保时捷和皮耶希两大家族的压力", "要求他们明确接班计划",
    ].enumerated().map { PodcastCue(start: Double($0.offset) * 4, end: Double($0.offset + 1) * 4, text: $0.element) }

    /// Demo lyrics with times, so the demo shows the timed lyrics view: a
    /// 6-second intro, then one line every 4 seconds and a break between stanzas.
    static func timed(_ text: String) -> TimedLyrics {
        var t: TimeInterval = 6
        var lines: [TimedLyrics.Line] = []
        for row in text.components(separatedBy: "\n") {
            let s = row.trimmingCharacters(in: .whitespaces)
            lines.append(TimedLyrics.Line(time: t, text: s))
            t += s.isEmpty ? 6 : 4
        }
        return TimedLyrics(lines: lines)
    }

    static func lyrics(for title: String) -> String? {
        if let lyric = UserDefaults.standard.string(forKey: "clioDemoLyric") {
            return lyric.replacingOccurrences(of: "|", with: "\n")
        }
        switch title {
        case "Open Door":
            return """
            Morning light on the kitchen floor
            one more cup and an open door
            I keep the windows wide to the street
            listening for the slow repeat

            Dreams are only the maps we draw
            lines in pencil, then we go
            leave the room and let it stay
            come back different, anyway
            """
        case "長長的下午":
            return """
            巷口的風把雲推開
            腳踏車停在樹影外
            你說今天會是好天氣
            我把傘留在家裡的門邊

            晴天是一個長長的下午
            風乾了衣服也吹散了告別
            我們慢慢走過同一條街
            把沒說完的話交給季節
            """
        default:
            return nil
        }
    }
}
