import NanoOnWatchCore
import SwiftUI
import UniformTypeIdentifiers

/// Add station, opened from the button in Radio: paste a stream link and give it
/// a name, or import a playlist file. A link to a playlist file adds all of it.
struct ClioAddStationView: View {
    let runtime: ClioRuntime

    @State private var working = false
    @State private var importing = false
    /// Why nothing was added, in the listener's words.
    @State private var problem: String?
    @FocusState private var focus: Field?
    /// Apple TV: the remote's focus among the shared rows.
    @Environment(\.clioTVRowFocus) private var tvRowFocus
    @Environment(\.clioTVFocusedID) private var tvFocusedID

    private enum Field { case link, name }

    private var link: String { runtime.drafts.stationLink }
    private var name: String { runtime.drafts.stationName }

    var body: some View {
        @Bindable var drafts = runtime.drafts
        VStack(alignment: .leading, spacing: 12) {
            field(String(localized: "Stream link"), text: $drafts.stationLink)
                #if os(iOS)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .submitLabel(.next)
                .focused($focus, equals: .link)
                .onSubmit { focus = .name }
                .accessibilityIdentifier("clio-station-link")
            field(String(localized: "Name (optional)"), text: $drafts.stationName)
                .submitLabel(.done)
                .focused($focus, equals: .name)
                .onSubmit { add() }
                .accessibilityIdentifier("clio-station-name")
            if let problem {
                Text(problem)
                    .font(ClioType.note13())
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
            HStack {
                // Apple TV has no files to pick from: a stream link is the way in.
                #if !os(tvOS)
                Button(String(localized: "Import playlist"), systemImage: "doc") { importing = true }
                    .buttonStyle(ClioPressFade())
                    .clioRowTarget()
                #endif
                Spacer(minLength: 12)
                if working {
                    ProgressView()
                } else {
                    ClioFilledButton(title: String(localized: "add"), focusID: "station:add") { add() }
                        .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("clio-station-add")
                }
            }
            .font(ClioType.secondary15())
            Text(String(localized: "Add only streams you have the right to listen to."))
                .font(ClioType.note13())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
        .padding(16)
        .frame(width: 320)
        .onAppear { focus = name.isEmpty ? .link : .name }
        .onChange(of: link) { _, _ in problem = nil }
        #if !os(tvOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: Self.playlistTypes) { result in
            guard case let .success(url) = result else { return }
            finish(ClioStationImport.file(url))
        }
        #endif
    }

    private static let playlistTypes = [UTType.m3uPlaylist] + ["m3u", "m3u8", "pls"].compactMap { UTType(filenameExtension: $0) }

    private func field(_ title: String, text: Binding<String>) -> some View {
        TextField(title, text: text)
            .font(ClioType.body17())
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(.quaternary, in: .capsule)
    }

    private func add() {
        guard !working else { return }
        working = true
        problem = nil
        Task {
            let outcome = await ClioStationImport.link(link, name: name)
            working = false
            finish(outcome)
        }
    }

    /// The one station just added: the newest in the list.
    private func name(of stations: [RadioStation]) -> String {
        runtime.radio.state.localStations.last?.name ?? stations.first?.name ?? ""
    }

    private func finish(_ outcome: ClioStationImport.Outcome) {
        switch outcome {
        case let .problem(text):
            problem = text
        case let .stations(stations, insecure):
            let added = runtime.addStations(stations)
            let full = runtime.radio.state.localStations.count >= StationSource.limit
            if added > 0, full, added < stations.count {
                problem = String(format: String(localized: "Added %lld stations. Radio holds up to %lld."),
                                 added, StationSource.limit)
            } else if added > 0 {
                runtime.drafts.addsStation = false
                runtime.drafts.stationLink = ""
                runtime.drafts.stationName = ""
                runtime.radioSays(added == 1 ? String(format: String(localized: "Added “%@”."), name(of: stations))
                                             : String(format: String(localized: "Added %lld stations."), added))
            } else if stations.isEmpty {
                problem = insecure > 0 ? ClioStationImport.insecure
                                       : String(localized: "No stations found in this playlist.")
            } else if stations.allSatisfy({ runtime.radio.state.station(id: $0.id) != nil }) {
                problem = String(localized: "This station is already in Radio.")
            } else {
                problem = String(format: String(localized: "Radio holds up to %lld stations. Remove one first."),
                                 StationSource.limit)
            }
        }
    }
}

/// Turns a pasted link or a playlist file into stations.
enum ClioStationImport {
    enum Outcome {
        case stations([RadioStation], insecure: Int)
        case problem(String)
    }

    static var insecure: String { String(localized: "Only https links can play. Look for the station's https link.") }

    static func link(_ text: String, name: String) async -> Outcome {
        switch StationSource.link(text) {
        case .failure(.notALink): return .problem(String(localized: "This isn't a link. Paste the whole stream link."))
        case .failure(.notSecure): return .problem(insecure)
        case let .success(url):
            guard StationSource.isPlaylist(url) else {
                return .stations([StationSource.station(url: url, name: name)], insecure: 0)
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            guard let (bytes, response) = try? await URLSession.shared.bytes(for: request),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false,
                  let data = try? await read(bytes) else {
                return .problem(String(localized: "Couldn't open this link. Check it and try again."))
            }
            // Relative links count from where the file really is.
            switch StationSource.parse(String(decoding: data, as: UTF8.self), base: response.url ?? url) {
            case .stream: return .stations([StationSource.station(url: url, name: name, isHLS: true)], insecure: 0)
            case var .playlist(list):
                // One station and a typed name: the listener's name wins.
                if list.stations.count == 1, !name.trimmingCharacters(in: .whitespaces).isEmpty,
                   let only = list.stations.first, let link = URL(string: only.streamURL) {
                    list.stations = [StationSource.station(url: link, name: name, logo: only.logoURL)]
                }
                return .stations(list.stations, insecure: list.insecure)
            }
        }
    }

    static func file(_ url: URL) -> Outcome {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= StationSource.maxPlaylistBytes, let data = try? Data(contentsOf: url),
              case let .playlist(list) = StationSource.parse(String(decoding: data, as: UTF8.self)) else {
            return .problem(String(localized: "No stations found in this playlist."))
        }
        return .stations(list.stations, insecure: list.insecure)
    }

    /// Stops early: a link that ends in .m3u can still be an endless stream.
    private static func read(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > StationSource.maxPlaylistBytes { throw URLError(.dataLengthExceedsMaximum) }
        }
        return data
    }
}

extension ClioRuntime {
    /// What became of a tag or a new station: a line over Radio's bottom bar
    /// for four seconds.
    func radioSays(_ line: String) {
        let drafts = drafts
        drafts.radioLine = line
        AccessibilityNotification.Announcement(line).post()
        Task {
            try? await Task.sleep(for: .seconds(4))
            if drafts.radioLine == line { drafts.radioLine = nil }
        }
    }

    @discardableResult
    func addStations(_ stations: [RadioStation]) -> Int {
        let added = radio.add(stations)
        if added > 0 { sendPinnedStationsToWatch() }
        return added
    }

    func removeStation(_ station: RadioStation) {
        radio.remove(station)
        ClioQuickplay.shared.forget(station)
        sendPinnedStationsToWatch()
    }
}
