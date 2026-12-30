import Foundation

/// Why a sync stopped. The words are chosen by the screen, in the system language.
public enum SyncFailure: Equatable, Sendable {
    /// A voice memo from the watch could not be saved; the system's error text.
    case memoNotSaved(String)
    /// The watch app speaks a newer sync protocol than this iPhone app.
    case watchAppNewer
}

/// The words the iPhone shows for the sync state, in Traditional Chinese or English
/// (the iPhone's first language decides; anything that is not Traditional Chinese
/// gets English).
public enum PhoneSyncText {
    public static func status(_ phase: PhoneSyncEngine.Phase, zh: Bool) -> String {
        switch phase {
        case .idle:
            return zh ? "尚未同步" : "Not Synced"
        case .waitingForWatch:
            return zh ? "正在等待 Apple Watch 回報內容…" : "Waiting for Apple Watch…"
        case let .preparing(done, total):
            return zh ? "正在準備檔案（\(done)/\(total)）…" : "Preparing Files (\(done) of \(total))…"
        case let .queued(files):
            if files == 0 { return zh ? "變更已送到 Apple Watch" : "Changes Sent to Apple Watch" }
            return zh ? "已排入 \(files) 個檔案，會在背景傳到 Apple Watch"
                : (files == 1 ? "1 file queued for Apple Watch" : "\(files) files queued for Apple Watch")
        case let .failed(failure):
            switch failure {
            case let .memoNotSaved(reason):
                return zh ? "語音備忘錄存檔失敗：\(reason)" : "Voice memo not saved: \(reason)"
            case .watchAppNewer:
                return zh ? "Apple Watch 上的 App 比較新，請先更新 iPhone 上的 App。"
                    : "The Apple Watch app is newer. Update the iPhone app first."
            }
        }
    }
}

/// The watch's storage as the iPhone shows it: what the watch reported, or nothing.
///
/// The watch app reads the volume it lives on. In the watchOS Simulator that volume
/// is the Mac's own disk (the 994.61 GB total and 12.72 GB free seen in phase B were
/// the Mac's APFS data volume), so a report from a simulated watch is not shown: the
/// rows say "—". Sync planning still uses the report; only the display refuses it.
public enum WatchStorageDisplay {
    /// Total and free bytes to show, or nil for "—".
    public static func shown(_ capacity: WatchCapacity?, reportedBySimulator: Bool) -> (total: Int64, free: Int64)? {
        guard let c = capacity, !reportedBySimulator,
              c.totalBytes > 0, c.freeBytes >= 0, c.freeBytes <= c.totalBytes else { return nil }
        return (c.totalBytes, c.freeBytes)
    }
}
