import NanoOnWatchCore
import SwiftUI

/// iTunes' Music page (pushed from the iPod tab): "Sync Music" (entire library, or chosen playlists,
/// artists, albums and genres) or "Manually manage music" — one or the other.
struct MusicSyncView: View {
    @Bindable var model: PhoneSyncModel
    @State private var confirmAutomatic = false

    private var music: PhoneMusicSource { model.music }

    var body: some View {
        List {
            DemoBanner(model: model)
            Section {
                Picker("同步方式", selection: modeBinding) {
                    Text("自動同步").tag(MusicSyncMode.automatic)
                    Text("手動管理").tag(MusicSyncMode.manual)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } footer: {
                Text(model.musicSettings.mode == .automatic
                     ? "Apple Watch 會和所選內容保持一致：加入新的歌曲，移除不再選取的歌曲。"
                     : "由你逐首加入或移除。自動同步不會更動手錶上的音樂。")
            }

            switch music.access {
            case .notDetermined:
                Section {
                    Button("允許取用音樂資料庫") { Task { await music.requestAccess() } }
                } footer: {
                    Text("iPod nano 需要讀取 iPhone 的音樂資料庫，才能選擇要放到 Apple Watch 的歌曲。")
                }
            case .denied:
                Section {
                    Text("沒有取用音樂資料庫的權限。請到「設定」>「iPod nano」開啟「媒體與 Apple Music」。")
                        .foregroundStyle(.secondary)
                }
            case .authorized:
                if music.library.tracks.isEmpty {
                    Section {
                        ContentUnavailableView("iPhone 上沒有歌曲", systemImage: "music.note",
                                               description: Text("音樂資料庫是空的。用 Mac 或 PC 同步到 iPhone 的歌曲，或自己匯入、沒有 DRM 的歌曲，才能拷貝到 Apple Watch。"))
                    }
                } else if model.musicSettings.mode == .automatic {
                    AutomaticSections(model: model)
                } else {
                    ManualSections(model: model)
                }
            }

            if music.access == .authorized, !music.library.tracks.isEmpty {
                PlanSection(model: model)
                let blocked = music.library.tracks.filter { $0.availability != .transferable }
                if !blocked.isEmpty {
                    Section {
                        NavigationLink {
                            TrackList(title: "無法拷貝的項目", tracks: blocked, model: model)
                        } label: {
                            LabeledContent("無法拷貝的項目", value: "\(blocked.count)")
                        }
                    } footer: {
                        Text("Apple Music 的歌曲有 DRM 保護，App 讀不到檔案；只在 iCloud、還沒下載的歌曲也一樣。這些項目不會傳到 Apple Watch。")
                    }
                }
            }
        }
        .navigationTitle("音樂同步")
        .alert("改成自動同步？", isPresented: $confirmAutomatic) {
            Button("取代並同步", role: .destructive) { model.setMode(.automatic) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("Apple Watch 上手動加入的音樂會被所選內容取代。")
        }
    }

    private var modeBinding: Binding<MusicSyncMode> {
        Binding {
            model.musicSettings.mode
        } set: { mode in
            if mode == .automatic, model.musicSettings.mode == .manual, !(model.inventory?.tracks.isEmpty ?? true) {
                confirmAutomatic = true
            } else {
                model.setMode(mode)
            }
        }
    }
}

private struct AutomaticSections: View {
    @Bindable var model: PhoneSyncModel

    var body: some View {
        let lib = model.music.library
        let sel = model.musicSettings.selection
        Section("同步") {
            Picker("同步", selection: $model.musicSettings.selection.entireLibrary) {
                Text("整個音樂資料庫").tag(true)
                Text("所選的播放列表、演出者、專輯和類型").tag(false)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        if !sel.entireLibrary {
            Section {
                NavigationLink {
                    ChoiceList(title: "播放列表", options: lib.playlists.map { ($0.id, $0.name, "\($0.trackIDs.count) 首") },
                               chosen: $model.musicSettings.selection.playlists)
                } label: { LabeledContent("播放列表", value: count(sel.playlists.count)) }
                NavigationLink {
                    ChoiceList(title: "演出者", options: lib.artists.map { ($0, $0, nil) },
                               chosen: $model.musicSettings.selection.artists)
                } label: { LabeledContent("演出者", value: count(sel.artists.count)) }
                NavigationLink {
                    ChoiceList(title: "專輯", options: lib.albums.map { ($0.key, $0.title, $0.artist) },
                               chosen: $model.musicSettings.selection.albums)
                } label: { LabeledContent("專輯", value: count(sel.albums.count)) }
                NavigationLink {
                    ChoiceList(title: "類型", options: lib.genres.map { ($0, $0, nil) },
                               chosen: $model.musicSettings.selection.genres)
                } label: { LabeledContent("類型", value: count(sel.genres.count)) }
            } footer: {
                if sel.isEmpty { Text("還沒有選擇任何項目：同步後 Apple Watch 上不會有音樂。") }
            }
        }
    }

    private func count(_ n: Int) -> String { n == 0 ? "無" : "已選 \(n) 個" }
}

private struct ManualSections: View {
    @Bindable var model: PhoneSyncModel

    var body: some View {
        let lib = model.music.library
        let chosen = lib.tracks.filter { model.musicSettings.manualTrackIDs.contains($0.id) }
        Section {
            NavigationLink {
                AddTracksView(model: model)
            } label: {
                Label("加入歌曲…", systemImage: "plus.circle")
            }
        }
        Section {
            if chosen.isEmpty {
                Text("還沒有放任何歌曲到 Apple Watch。").foregroundStyle(.secondary)
            }
            ForEach(chosen) { t in
                TrackRow(track: t, model: model)
                    .swipeActions {
                        Button("移除", role: .destructive) { model.musicSettings.manualTrackIDs.remove(t.id) }
                    }
            }
        } header: {
            Text("放到 Apple Watch 上的歌曲（\(chosen.count)）")
        } footer: {
            Text("向左滑動來從 Apple Watch 移除。")
        }
    }
}

private struct AddTracksView: View {
    @Bindable var model: PhoneSyncModel
    @State private var search = ""

    var body: some View {
        let tracks = model.music.library.tracks.filter {
            search.isEmpty || $0.metadata.title.localizedCaseInsensitiveContains(search)
                || $0.metadata.artist.localizedCaseInsensitiveContains(search)
                || $0.metadata.album.localizedCaseInsensitiveContains(search)
        }
        List(tracks) { t in
            Button {
                if model.musicSettings.manualTrackIDs.contains(t.id) {
                    model.musicSettings.manualTrackIDs.remove(t.id)
                } else {
                    model.musicSettings.manualTrackIDs.insert(t.id)
                }
            } label: {
                HStack {
                    TrackRow(track: t, model: model)
                    Image(systemName: model.musicSettings.manualTrackIDs.contains(t.id) ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(.tint)
                        .imageScale(.large)
                }
            }
            .tint(.primary)
            .disabled(t.availability != .transferable && !model.isOnWatch(t.id))
        }
        .searchable(text: $search, prompt: "歌曲、演出者或專輯")
        .navigationTitle("加入歌曲")
    }
}

/// A checklist (iTunes' playlist / artist / album / genre columns).
private struct ChoiceList: View {
    let title: String
    let options: [(id: String, title: String, subtitle: String?)]
    @Binding var chosen: Set<String>

    var body: some View {
        List(options, id: \.id) { o in
            Button {
                if chosen.contains(o.id) { chosen.remove(o.id) } else { chosen.insert(o.id) }
            } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text(o.title.isEmpty ? "未知" : o.title)
                        if let s = o.subtitle, !s.isEmpty {
                            Text(s).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if chosen.contains(o.id) {
                        Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                    }
                }
                .contentShape(.rect)
            }
            .tint(.primary)
        }
        .navigationTitle(title)
        .overlay {
            if options.isEmpty { ContentUnavailableView("沒有\(title)", systemImage: "music.note.list") }
        }
    }
}

/// What the next sync will do.
private struct PlanSection: View {
    let model: PhoneSyncModel

    var body: some View {
        Section {
            if let plan = model.preview {
                if plan.isEmpty && model.outstandingFiles > 0 {
                    Label("沒有新的變更；還有 \(model.outstandingFiles) 個檔案在等待傳到 Apple Watch。", systemImage: "arrow.up.circle")
                        .foregroundStyle(.secondary)
                } else if plan.isEmpty {
                    Label("Apple Watch 上的音樂已是最新狀態", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                } else {
                    if !plan.addTracks.isEmpty {
                        LabeledContent("加入", value: "\(plan.addTracks.count) 首（約 \(CapacityBar.format(addBytes(plan)))）")
                    }
                    if !plan.removeTrackIDs.isEmpty { LabeledContent("移除", value: "\(plan.removeTrackIDs.count) 首") }
                    if !plan.updateTracks.isEmpty { LabeledContent("更新資訊", value: "\(plan.updateTracks.count) 首") }
                    if !plan.upsertPlaylists.isEmpty || !plan.removePlaylistIDs.isEmpty {
                        LabeledContent("播放列表變更", value: "\(plan.upsertPlaylists.count + plan.removePlaylistIDs.count) 個")
                    }
                }
                if !plan.skippedForSpace.isEmpty {
                    Label("Apple Watch 空間不足，略過 \(plan.skippedForSpace.count) 首。", systemImage: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(.orange)
                }
                if let cap = model.inventory?.capacity {
                    CapacityBar(capacity: cap)
                }
                Button("立即同步") { Task { await model.syncNow() } }
                    .disabled(model.isSyncing)
            } else {
                Text("等 Apple Watch 回報目前的內容後，才能算出要傳哪些歌曲。").foregroundStyle(.secondary)
            }
        } header: {
            Text("下次同步")
        }
    }

    private func addBytes(_ plan: SyncPlan) -> Int64 {
        plan.addTracks.reduce(0) { $0 + (model.music.library.track(id: $1.id)?.estimatedBytes ?? 0) }
    }
}

struct TrackList: View {
    let title: String
    let tracks: [PhoneTrack]
    let model: PhoneSyncModel

    var body: some View {
        List(tracks) { TrackRow(track: $0, model: model) }
            .navigationTitle(title)
    }
}

struct TrackRow: View {
    let track: PhoneTrack
    let model: PhoneSyncModel

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(track.metadata.title.isEmpty ? "未知歌曲" : track.metadata.title)
                    .foregroundStyle(track.availability == .transferable ? .primary : .secondary)
                Text([track.metadata.artist, track.metadata.album].filter { !$0.isEmpty }.joined(separator: " — "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            status
        }
    }

    @ViewBuilder private var status: some View {
        if model.isOnWatch(track.id) {
            Image(systemName: "applewatch").foregroundStyle(.green).accessibilityLabel("在 Apple Watch 上")
        } else {
            switch track.availability {
            case .transferable: EmptyView()
            case .protected:
                Label("Apple Music", systemImage: "lock.fill").labelStyle(.iconOnly).foregroundStyle(.secondary)
                    .accessibilityLabel("Apple Music，受保護，無法拷貝")
            case .notDownloaded:
                Image(systemName: "icloud").foregroundStyle(.secondary).accessibilityLabel("未下載，無法拷貝")
            }
        }
    }
}
