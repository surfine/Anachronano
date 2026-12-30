import NanoOnWatchCore
import SwiftUI

/// The iPod tab: what iTunes' device page was for the nano. The watch's state and
/// capacity, the sync button, and the music, photo and voice-memo settings
/// (each one level down).
struct IPodTab: View {
    /// A simulated watch reports the Mac's disk (`WatchStorageDisplay`).
    #if targetEnvironment(simulator)
    static let simulated = true
    #else
    static let simulated = false
    #endif

    @Bindable var model: PhoneSyncModel

    var body: some View {
        NavigationStack {
            List {
                DemoBanner(model: model)
                Section {
                    LabeledContent("iPod nano", value: statusLine)
                }

                Section {
                    if let inv = model.inventory, WatchStorageDisplay.shown(inv.capacity, reportedBySimulator: Self.simulated) != nil {
                        CapacityBar(capacity: inv.capacity)
                    } else if model.inventory != nil {
                        Text("模擬器上的手錶回報的是 Mac 的磁碟，不顯示。")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("還沒有收到 Apple Watch 的回報。打開手錶上的 iPod nano 後會自動更新。")
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("容量")
                } footer: {
                    if let inv = model.inventory, WatchStorageDisplay.shown(inv.capacity, reportedBySimulator: Self.simulated) != nil {
                        Text("共 \(CapacityBar.format(inv.capacity.totalBytes))，可用 \(CapacityBar.format(inv.capacity.freeBytes))。Apple Watch 於 \(inv.generatedAt.formatted(date: .abbreviated, time: .shortened)) 回報。")
                    }
                }

                Section {
                    LabeledContent("上次同步", value: model.lastSyncDate?.formatted(date: .abbreviated, time: .shortened) ?? "從未")
                    LabeledContent("狀態", value: statusText)
                    if model.outstandingFiles > 0 {
                        LabeledContent("傳送中的檔案", value: "\(model.outstandingFiles)")
                    }
                    if !model.exportFailures.isEmpty {
                        Label("\(model.exportFailures.count) 個項目無法匯出，下次同步會再試。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Button {
                        Task { await model.syncNow() }
                    } label: {
                        HStack {
                            Text("立即同步")
                            Spacer()
                            if model.isSyncing { ProgressView() }
                        }
                    }
                    .disabled(model.isSyncing || model.watchNeedsNewerPhone)
                } header: {
                    Text("同步")
                } footer: {
                    Text(syncFooter)
                }

                Section("內容") {
                    NavigationLink {
                        MusicSyncView(model: model)
                    } label: {
                        LabeledContent("音樂", value: model.inventory.map { "\($0.tracks.count) 首・\($0.playlists.count) 個播放列表" } ?? "")
                    }
                    NavigationLink {
                        VoiceMemosView(model: model)
                    } label: {
                        LabeledContent("語音備忘錄", value: memoValue)
                    }
                }

                Section {
                    Toggle("同步照片", isOn: $model.photoSettings.enabled)
                    if model.photoSettings.enabled {
                        NavigationLink {
                            PhotosSyncView(model: model)
                        } label: {
                            LabeledContent("相簿與照片", value: model.inventory.map { "手錶上 \($0.photos.count) 張" } ?? "")
                        }
                    }
                } header: {
                    Text("照片")
                } footer: {
                    Text("照片會縮小成最長邊 640 像素再傳到 Apple Watch。人物相簿不開放給 App，所以 iPod nano 的「面孔」會是空的。")
                }
            }
            .navigationTitle("iPod")
            .refreshable { model.becameActive() }
        }
    }

    private var memoValue: String {
        let here = model.memos.memos.count
        if let waiting = model.inventory?.memosAwaitingTransfer, waiting > 0 { return "\(here) 則・手錶上 \(waiting) 則待傳" }
        return "\(here) 則"
    }

    private var statusLine: String {
        if !model.link.activated { return "正在連線…" }
        if !model.link.isPaired { return "沒有配對的 Apple Watch" }
        if !model.link.isCounterpartInstalled { return "Apple Watch 尚未安裝" }
        return model.link.isReachable ? "已連線" : "已配對，手錶上的 App 沒有開著"
    }

    private var statusText: String {
        if model.watchNeedsNewerPhone { return "Apple Watch 上的 iPod nano 比較新，請先更新這個 App。" }
        if case .queued = model.phase, model.preview?.isEmpty == true, model.outstandingFiles == 0 {
            return "Apple Watch 已是最新狀態"
        }
        return model.phase.text
    }

    private var syncFooter: String {
        var s = "變更會先送到 Apple Watch；音樂和照片檔案在背景傳送，手錶靠近 iPhone 時繼續。"
        #if targetEnvironment(simulator)
        s += "\n模擬器不支援 WatchConnectivity 的檔案傳輸：在模擬器上檔案不會真的送出（待真機驗證）。"
        #endif
        return s
    }
}
