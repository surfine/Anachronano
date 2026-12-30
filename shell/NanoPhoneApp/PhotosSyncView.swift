import NanoOnWatchCore
import PhotosUI
import SwiftUI

/// iTunes' Photos page: sync photos from chosen albums (and, here, photos picked
/// one by one). The watch has no Photos framework, so the iPhone sends a
/// downscaled copy of each photo into the nano's own Photos screens.
struct PhotosSyncView: View {
    @Bindable var model: PhoneSyncModel
    @State private var picked: [PhotosPickerItem] = []

    private var photos: PhonePhotoSource { model.photos }

    var body: some View {
        List {
            DemoBanner(model: model)
            switch photos.access {
            case .notDetermined:
                Section {
                    Button("允許取用照片") { Task { await photos.requestAccess() } }
                } footer: {
                    Text("iPod nano 只會讀取你選的相簿和照片。")
                }
            case .denied:
                Section {
                    Text("沒有取用照片的權限。請到「設定」>「iPod nano」>「照片」開啟。").foregroundStyle(.secondary)
                }
            case .authorized, .limited:
                if model.photoSettings.enabled { albumAndPickerSections }
            }

            if model.photoSettings.enabled, let plan = model.preview {
                Section("下次同步") {
                    if plan.addPhotos.isEmpty && plan.removePhotoIDs.isEmpty && plan.upsertPhotoAlbums.isEmpty
                        && plan.removePhotoAlbumIDs.isEmpty {
                        if model.outstandingFiles > 0 {
                            Label("沒有新的變更；還有 \(model.outstandingFiles) 個檔案在等待傳到 Apple Watch。", systemImage: "arrow.up.circle")
                                .foregroundStyle(.secondary)
                        } else {
                            Label("Apple Watch 上的照片已是最新狀態", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                        }
                    }
                    if !plan.addPhotos.isEmpty { LabeledContent("加入", value: "\(plan.addPhotos.count) 張") }
                    if !plan.removePhotoIDs.isEmpty { LabeledContent("移除", value: "\(plan.removePhotoIDs.count) 張") }
                    if !plan.skippedPhotosForSpace.isEmpty {
                        Label("空間不足，略過 \(plan.skippedPhotosForSpace.count) 張。", systemImage: "externaldrive.badge.exclamationmark")
                            .foregroundStyle(.orange)
                    }
                    LabeledContent("目前在 Apple Watch 上", value: "\(model.inventory?.photos.count ?? 0) 張")
                    Button("立即同步") { Task { await model.syncNow() } }.disabled(model.isSyncing)
                }
            }
        }
        .navigationTitle("照片")
        .onChange(of: picked) { _, items in
            let ids = items.compactMap(\.itemIdentifier)
            guard !ids.isEmpty else { return }
            var list = model.photoSettings.pickedPhotoIDs
            for id in ids where !list.contains(id) { list.append(id) }
            model.photoSettings.pickedPhotoIDs = list
            picked = []
        }
    }

    @ViewBuilder private var albumAndPickerSections: some View {
        Section {
            if photos.albumCatalog.albums.isEmpty {
                Text("iPhone 上沒有相簿。可以在下面個別挑選照片。").foregroundStyle(.secondary)
            }
            ForEach(photos.albumCatalog.albums) { album in
                Button {
                    if model.photoSettings.albumIDs.contains(album.id) {
                        model.photoSettings.albumIDs.remove(album.id)
                    } else {
                        model.photoSettings.albumIDs.insert(album.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        AlbumThumb(photoID: album.photoIDs.last, source: photos)
                        VStack(alignment: .leading) {
                            Text(album.name)
                            Text("\(album.photoIDs.count) 張照片").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.photoSettings.albumIDs.contains(album.id) {
                            Image(systemName: "checkmark").foregroundStyle(.tint).fontWeight(.semibold)
                        }
                    }
                    .contentShape(.rect)
                }
                .tint(.primary)
            }
        } header: {
            Text("相簿")
        } footer: {
            if photos.access == .limited {
                Text("你只允許 iPod nano 取用部分照片；相簿只會列出那些照片。")
            }
        }

        Section {
            PhotosPicker(selection: $picked, matching: .images, photoLibrary: .shared()) {
                Label("挑選照片…", systemImage: "photo.badge.plus")
            }
            if !model.photoSettings.pickedPhotoIDs.isEmpty {
                LabeledContent("已挑選", value: "\(model.photoSettings.pickedPhotoIDs.count) 張")
                Button("清除挑選的照片", role: .destructive) { model.photoSettings.pickedPhotoIDs = [] }
            }
        } header: {
            Text("個別照片")
        } footer: {
            Text("個別挑選的照片出現在 iPod nano 的「所有照片」和「事件」。")
        }
    }
}

private struct AlbumThumb: View {
    let photoID: String?
    let source: PhonePhotoSource
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(.secondarySystemFill).overlay(Image(systemName: "photo").foregroundStyle(.secondary))
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(.rect(cornerRadius: 6))
        .task(id: photoID) {
            if let photoID { image = await source.thumbnail(id: photoID, side: 44) }
        }
    }
}
