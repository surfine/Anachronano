import AppIntents
import Foundation

// 睡眠專注模式（使用者要求的擴充（非韌體；無韌體依據））。
// 在 iPhone「專注模式 › 睡眠 › 加入篩選器」設定 iPod 後，開啟睡眠專注模式時把原機
// 計時器的結束方式設為「Sleep iPod」(0x0dad0c32) 並在設定分鐘數後暫停音樂；
// 專注模式關閉時系統帶入參數預設值 0，取消篩選器啟動的 Sleep iPod 計時器。
// 篩選器只有一個參數：分鐘數，選項範圍照原機計時器轉輪 0 小時 0 分～23 小時 59 分
// （0～1439 分鐘；0 表示不設定）。nano 畫面不變，計時器仍是原機計時器頁。
struct Nano7SleepFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "睡眠時暫停 iPod 音樂"
    static let description = IntentDescription("睡眠專注模式開啟時，在原機計時器設定的分鐘數後用「Sleep iPod」暫停音樂。")

    @Parameter(title: "分鐘", default: 0, inclusiveRange: (lowerBound: 0, upperBound: 1439))
    var minutes: Int

    init() {}

    init(minutes: Int) {
        self.minutes = minutes
    }

    var displayRepresentation: DisplayRepresentation {
        if minutes > 0 {
            return DisplayRepresentation(title: "\(minutes) 分鐘後暫停音樂", subtitle: "Sleep iPod")
        }
        return DisplayRepresentation(title: "不設定計時器")
    }

    func perform() async throws -> some IntentResult {
        await PlayerRuntime.shared.applySleepFocus(minutes: minutes)
        return .result()
    }
}
