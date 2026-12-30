import NanoOnWatchCore
import SwiftUI

/// The Music tab: an Apple Music client for the chosen account. A thin layer over
/// `MusicAccountModel` and `MusicAccountBackend`; it decides nothing itself
/// (edit buttons come from `MusicEditActions`).
struct MusicTabView: View {
    let model: MusicAccountModel
    @State private var search = ""

    var body: some View {
        let backend = model.current
        NavigationStack {
            List {
                if model.isDemo {
                    Label("示範資料（Debug）：模擬器的 Apple Music 資料庫是空的，也不能播放。", systemImage: "testtube.2")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                AccountSection(model: model)
                switch backend.access {
                case .ready:
                    if search.trimmingCharacters(in: .whitespaces).isEmpty {
                        Section("資料庫") {
                            ForEach([MusicEntryKind.playlist, .artist, .album, .song], id: \.self) { kind in
                                NavigationLink(value: MusicRoute.library(kind)) {
                                    Label(kind.listTitle, systemImage: kind.symbol)
                                }
                            }
                        }
                    } else {
                        SearchResultsSections(backend: backend, library: model.library, term: search)
                    }
                case .authorizing:
                    Section { ProgressView("正在等待授權…") }
                case .needsAuthorization:
                    Section {
                        Button(backend.kind == .device ? "允許取用 Apple Music" : "登入 Apple Music") {
                            Task { await backend.authorize() }
                        }
                    } footer: {
                        Text(backend.kind == .device
                             ? "使用這台 iPhone 在「設定」裡登入的 Apple 帳號。"
                             : "用任何訂閱 Apple Music 的 Apple 帳號登入，只在這個 App 裡使用。")
                    }
                case .denied:
                    Section {
                        Text("沒有取用 Apple Music 的權限。請到「設定」>「iPod nano」開啟「媒體與 Apple Music」。")
                            .foregroundStyle(.secondary)
                    }
                case .notConfigured:
                    Section { Text("App 內登入尚未設定。").foregroundStyle(.secondary) }
                case let .failed(message):
                    Section {
                        Text(message).foregroundStyle(.secondary)
                        Button("再試一次") { Task { await backend.authorize() } }
                    }
                }
            }
            .navigationTitle("音樂")
            .navigationDestination(for: MusicRoute.self) { route in
                switch route {
                case let .library(kind): EntryListView(backend: backend, kind: kind)
                case let .entry(entry): EntryDetailView(backend: backend, entry: entry)
                }
            }
            .searchable(text: $search, prompt: "Apple Music")
        }
        .sheet(isPresented: signInBinding) {
            if let popup = model.web?.player.signInPopup {
                NavigationStack {
                    SignInPopupView(webView: popup)
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle("登入 Apple Music")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("取消") { model.web?.player.signInPopup = nil }
                            }
                        }
                }
            }
        }
        .task(id: backend.revision) { model.schedulePublish() }
        .task { model.library.activate() }
        #if DEBUG
        // `-nanoPhoneAuthorize YES` presses the authorize button at launch (Simulator runs).
        .task {
            if UserDefaults.standard.bool(forKey: "nanoPhoneAuthorize"), backend.access == .needsAuthorization {
                await backend.authorize()
            }
        }
        #endif
        .onChange(of: backend.access) { _, access in
            if access == .ready { model.schedulePublish(force: true) }
        }
    }

    private var signInBinding: Binding<Bool> {
        Binding { model.web?.player.signInPopup != nil } set: { if !$0 { model.web?.player.signInPopup = nil } }
    }
}

enum MusicRoute: Hashable {
    case library(MusicEntryKind)
    case entry(MusicEntry)
}

extension MusicEntryKind {
    var listTitle: String {
        switch self {
        case .playlist: "播放列表"
        case .artist: "藝人"
        case .album: "專輯"
        case .song: "歌曲"
        }
    }

    var symbol: String {
        switch self {
        case .playlist: "music.note.list"
        case .artist: "music.microphone"
        case .album: "square.stack"
        case .song: "music.note"
        }
    }
}

/// Which account, and where the in-app sign-in stands.
private struct AccountSection: View {
    let model: MusicAccountModel

    var body: some View {
        Section {
            Picker("帳號", selection: Binding { model.effectiveKind } set: { model.choose($0) }) {
                Text("本機帳號").tag(MusicAccountKind.device)
                Text(model.availability(of: .web) == .notConfigured ? "App 內登入（尚未設定）" : "App 內登入")
                    .tag(MusicAccountKind.web)
                    .selectionDisabled(model.availability(of: .web) == .notConfigured)
            }
            if let web = model.web, model.effectiveKind == .web, web.isSignedIn {
                Button("登出 App 內帳號", role: .destructive) { web.signOut() }
            }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if model.availability(of: .web) == .notConfigured {
                    Text("這個版本沒有設定權杖伺服器，App 內登入無法使用。")
                }
                if let web = model.web, model.effectiveKind == .web, web.previewOnly {
                    Text("這個帳號只能播放 30 秒預覽。瀏覽和編輯不受影響。")
                }
                if let c = model.lastCatalog {
                    Text("已把 \(c.songs) 首歌的清單傳到 Apple Watch（\(c.date.formatted(date: .omitted, time: .shortened))）。")
                } else if let e = model.catalogError {
                    Text("無法傳清單到 Apple Watch：\(e)")
                }
            }
        }
    }
}
