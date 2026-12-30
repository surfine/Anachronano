import NanoOnWatchCore
import SwiftUI

/// Voice memos recorded on the watch. Like the nano with iTunes, each one comes
/// to the iPhone at the next sync and is removed from the watch once the iPhone
/// has saved it.
struct VoiceMemosView: View {
    let model: PhoneSyncModel

    private var store: ReceivedMemoStore { model.memos }

    var body: some View {
        List {
            DemoBanner(model: model)
            if let waiting = model.inventory?.memosAwaitingTransfer, waiting > 0 {
                Section {
                    Label("Apple Watch 上還有 \(waiting) 則等待傳回。", systemImage: "arrow.down.circle")
                    Button("立即同步") { Task { await model.syncNow() } }.disabled(model.isSyncing)
                }
            }
            Section {
                ForEach(store.memos) { memo in
                    MemoRow(memo: memo, store: store)
                        .swipeActions {
                            Button("刪除", role: .destructive) { store.delete(memo) }
                        }
                }
            } footer: {
                if !store.memos.isEmpty {
                    Text("檔案存放在「檔案」App 的「我的 iPhone」>「iPod nano」>「Voice Memos」。刪除只會刪掉 iPhone 上的這一份。")
                }
            }
        }
        .overlay {
            if store.memos.isEmpty {
                ContentUnavailableView("沒有語音備忘錄", systemImage: "waveform",
                                       description: Text("在 Apple Watch 的 iPod nano 錄音後，下次同步會傳到這裡，確認收到後才從手錶上刪除。"))
            }
        }
        .navigationTitle("語音備忘錄")
        .task {
            while !Task.isCancelled {
                store.tick()
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }
}

private struct MemoRow: View {
    let memo: ReceivedMemoStore.Memo
    let store: ReceivedMemoStore

    var body: some View {
        let playing = store.playingID == memo.id
        HStack(spacing: 12) {
            Button {
                store.togglePlay(memo)
            } label: {
                Image(systemName: playing ? "stop.circle.fill" : "play.circle.fill")
                    .font(.title)
                    .symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .accessibilityLabel(playing ? "停止" : "播放")
            VStack(alignment: .leading, spacing: 2) {
                Text(memo.record.tag.titleZhTW)
                Text("\(memo.record.date.formatted(date: .abbreviated, time: .shortened))・\(VoiceMemoNaming.duration(memo.record.duration))")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            ShareLink(item: store.url(of: memo)) {
                Image(systemName: "square.and.arrow.up")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("分享")
        }
    }
}
