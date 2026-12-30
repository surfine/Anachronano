import SwiftUI

// MARK: - Native sheet: search, subscribe, unsubscribe, OPML (iPhone-only, outside the nano screen)

/// Finding and keeping podcasts has no nano screen (the nano got them from iTunes),
/// so it is a native sheet: a plain standard List with search, the subscriptions
/// (with Unsubscribe) and the iTunes search results. Opened from the Settings row and
/// from the empty Podcasts screen.
struct Nano7PodcastSearchSheet: View {
    let model: PlayerPodcastModel
    @Environment(\.dismiss) private var dismiss
    @State private var term = ""
    @State private var importing = false

    var body: some View {
        NavigationStack {
            List {
                if let e = model.searchError {
                    Section {
                        Text(e).foregroundStyle(.red).font(.footnote)
                    }
                }
                if let m = model.lastMessage {
                    Section {
                        Text(m).font(.footnote)
                    }
                }
                Section("已訂閱") {
                    let subscriptions = model.library.sorted
                    if subscriptions.isEmpty {
                        Text("尚未訂閱 Podcast").foregroundStyle(.secondary)
                    } else {
                        ForEach(subscriptions) { s in
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(s.title.isEmpty ? s.feedURL.absoluteString : s.title)
                                    if !s.author.isEmpty {
                                        Text(s.author).font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button("退訂", role: .destructive) { model.unsubscribe(s.id) }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("退訂 \(s.title)")
                            }
                        }
                    }
                }
                if !model.searchResults.isEmpty {
                    Section("搜尋結果") {
                        ForEach(model.searchResults) { r in
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.title)
                                    Text(r.author).font(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if model.isSubscribed(r) {
                                    Text("已訂閱").font(.footnote).foregroundStyle(.secondary)
                                } else {
                                    Button("訂閱") { Task { await model.subscribe(r) } }
                                        .buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $term, prompt: "搜尋 Podcast")
            .onSubmit(of: .search) { Task { await model.search(term) } }
            .navigationTitle("加入 Podcast")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("匯入 OPML") { importing = true } }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.xml, .init(filenameExtension: "opml") ?? .xml]) { r in
                if case let .success(url) = r { Task { await model.importOPML(url) } }
            }
        }
    }
}
