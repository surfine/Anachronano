#if PUBLIC_EDITION
import NanoOnWatchCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Number and time texts shared by the ClioPod pages.
enum ClioFormat {
    /// 1:05 or 1:01:05.
    static func clock(_ t: TimeInterval) -> String {
        let total = max(0, t)
        let s = Int(total)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    /// 0:00.00 for the stopwatch and laps.
    static func stopwatch(_ t: TimeInterval) -> String {
        let total = max(0, t)
        let m = Int(total) / 60, s = Int(total) % 60, cs = Int((total * 100).rounded(.down)) % 100
        return String(format: "%d:%02d.%02d", m, s, cs)
    }

    static func km(_ v: Double) -> String { String(format: "%.2f km", v) }
}

/// A title on the left, a value on the right.
struct ClioStatRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

// MARK: - Music

struct ClioMusicScreen: View {
    private let runtime = ClioRuntime.shared
    @State private var songs: [MusicEntry] = []
    @State private var loading = false
    @State private var failure: String?

    var body: some View {
        let backend = runtime.accounts.current
        let imported = runtime.imported.library.entries
        List {
            if runtime.playback.nowPlaying != nil {
                ClioNowPlayingBar().listRowBackground(Color.clear)
            }
            if !imported.isEmpty {
                Section {
                    ForEach(Array(imported.enumerated()), id: \.element.id) { index, entry in
                        ClioSongButton(entry: entry) { runtime.playback.play(imported, startAt: index) }
                    }
                } header: {
                    Text(clioText("On This iPhone"))
                }
            }
            Section {
                switch backend.access {
                case .ready:
                    if loading && songs.isEmpty {
                        ProgressView()
                    } else if failure != nil {
                        Text(clioText("Couldn't load the library. Try again.")).font(.footnote).foregroundStyle(.secondary)
                        Button(clioText("Try Again")) { Task { await load(backend) } }
                    } else if songs.isEmpty {
                        Text(clioText("No Songs")).foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(songs.enumerated()), id: \.element.id) { index, entry in
                            ClioSongButton(entry: entry) { runtime.playback.play(songs, startAt: index) }
                        }
                    }
                case .needsAuthorization:
                    Button(clioText("Allow Access to Music Library")) { Task { await backend.authorize() } }
                case .authorizing:
                    ProgressView()
                case .denied:
                    Text(clioText("Allow access to Media & Apple Music in Settings.")).foregroundStyle(.secondary)
                case .notConfigured:
                    Text(clioText("In-App Account isn't set up in this copy.")).foregroundStyle(.secondary)
                case let .failed(message):
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                    Button(clioText("Try Again")) { Task { await backend.authorize() } }
                }
            } header: {
                Text(clioText("Apple Music"))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(clioText("Music"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(backend.revision)-\(backend.access == .ready)") { await load(backend) }
        .refreshable { await load(backend) }
    }

    private func load(_ backend: any MusicAccountBackend) async {
        guard backend.access == .ready else { return }
        loading = true
        defer { loading = false }
        do {
            songs = try await backend.library(.song)
            failure = nil
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }
}

private struct ClioSongButton: View {
    let entry: MusicEntry
    let play: () -> Void

    var body: some View {
        Button(action: play) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title.isEmpty ? clioText("Unknown") : entry.title).foregroundStyle(.primary)
                let sub = [entry.artist, entry.album].filter { !$0.isEmpty }.joined(separator: " — ")
                if !sub.isEmpty {
                    Text(sub).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Photos

struct ClioPhotosScreen: View {
    private let photos = PlayerPhotoLibrary.shared
    @State private var viewing: PhotoAssetRef?
    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 4)]

    var body: some View {
        Group {
            if photos.access.canRead {
                ScrollView {
                    if photos.allPhotos.isEmpty {
                        ContentUnavailableView {
                            Label(clioText("No Photos"), systemImage: "photo.on.rectangle")
                        }
                        .padding(.top, 80)
                    } else {
                        LazyVGrid(columns: columns, spacing: 4) {
                            ForEach(photos.allPhotos) { ref in
                                Button { viewing = ref } label: { ClioPhotoCell(ref: ref) }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text(clioText("Photo")))
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                }
            } else {
                ContentUnavailableView {
                    Label(clioText("Photos"), systemImage: "photo.on.rectangle")
                } description: {
                    Text(clioText("Allow access in Settings, then try again."))
                } actions: {
                    Button(clioText("Allow Access in Settings")) { openSettings() }
                    if photos.access == .limited {
                        Button(clioText("Choose Different Photos")) { photos.presentLimitedPicker() }
                    }
                }
            }
        }
        .navigationTitle(clioText("Photos"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if photos.access == .limited {
                ToolbarItem(placement: .primaryAction) {
                    Button(clioText("Choose Different Photos")) { photos.presentLimitedPicker() }
                }
            }
        }
        .task { await photos.open() }
        .fullScreenCover(item: $viewing) { ref in ClioPhotoViewer(ref: ref) }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}

private struct ClioPhotoCell: View {
    let ref: PhotoAssetRef
    private let photos = PlayerPhotoLibrary.shared
    @State private var image: ClioImage?

    var body: some View {
        Color.white.opacity(0.06)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .clipShape(.rect(cornerRadius: 10, style: .continuous))
            .task(id: ref.id) { image = await photos.thumbnail(ref.id, pixelsPerUnit: 6) }
    }
}

private struct ClioPhotoViewer: View {
    let ref: PhotoAssetRef
    @Environment(\.dismiss) private var dismiss
    private let photos = PlayerPhotoLibrary.shared
    @State private var image: ClioImage?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView().tint(.white)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: .circle)
            }
            .padding(16)
            .accessibilityLabel(Text(clioText("Close")))
        }
        .task {
            image = await photos.fullScreen(ref, pixelsPerUnit: 4, landscape: ref.pixelWidth > ref.pixelHeight)
        }
    }
}

// MARK: - Videos

struct ClioVideosScreen: View {
    private let runtime = ClioRuntime.shared
    @State private var importing = false
    @State private var playing: ImportedVideo?

    var body: some View {
        let videos = runtime.videos.videos
        List {
            if videos.isEmpty {
                ContentUnavailableView {
                    Label(clioText("No Videos"), systemImage: "film")
                }
                .listRowBackground(Color.clear)
            } else {
                ForEach(Array(videos.enumerated()), id: \.element.id) { index, video in
                    Button {
                        runtime.playback.playVideos(videos, at: index)
                        playing = video
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(video.title).foregroundStyle(.primary)
                            Text(VoiceMemoNaming.duration(video.duration))
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            Section {
                Button(clioText("Add Videos…")) { importing = true }
            }
        }
        .navigationTitle(clioText("Videos"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $playing) { video in ClioVideoPlayerScreen(video: video) }
        .fileImporter(isPresented: $importing,
                      allowedContentTypes: [.movie, .quickTimeMovie, .mpeg4Movie],
                      allowsMultipleSelection: true) { result in
            guard case let .success(urls) = result else { return }
            Task { await runtime.videos.importFiles(urls) }
        }
    }
}

struct ClioVideoPlayerScreen: View {
    let video: ImportedVideo
    private let runtime = ClioRuntime.shared

    var body: some View {
        let playing = runtime.playback.nowPlaying?.isPlaying == true
        VStack(spacing: 18) {
            PlayerVideoSurface(player: runtime.playback.video.player, fill: true)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background(.black)
                .clipShape(.rect(cornerRadius: 6, style: .continuous))
            HStack(spacing: 32) {
                Button { runtime.playback.skipBackward() } label: {
                    Image(systemName: "backward.fill").font(.title2).frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text(clioText("Previous")))
                Button { runtime.playback.togglePlayPause() } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").font(.largeTitle).frame(width: 52, height: 52)
                }
                .accessibilityLabel(Text(playing ? clioText("Pause") : clioText("Play")))
                Button { runtime.playback.skipForward() } label: {
                    Image(systemName: "forward.fill").font(.title2).frame(width: 44, height: 44)
                }
                .accessibilityLabel(Text(clioText("Next")))
            }
            .buttonStyle(.borderless)
            .tint(.white)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .navigationTitle(video.title)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { runtime.playback.video.pause() }
    }
}

// MARK: - Podcasts

struct ClioPodcastsScreen: View {
    private let runtime = ClioRuntime.shared
    @State private var term = ""
    @State private var searching = false

    var body: some View {
        let model = runtime.podcasts
        let subs = model.library.sorted
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        List {
            if !subs.isEmpty {
                Section {
                    ForEach(subs) { sub in
                        NavigationLink(value: ClioPodRoute.subscription(sub.id)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sub.title)
                                if !sub.author.isEmpty {
                                    Text(sub.author).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text(clioText("Subscriptions"))
                }
            }
            if let message = model.lastMessage, !message.isEmpty {
                Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
            }
            if !trimmed.isEmpty {
                Section {
                    if let err = model.searchError {
                        Text(err).foregroundStyle(.secondary)
                    } else if model.searchResults.isEmpty {
                        if searching { ProgressView() } else { Text(clioText("No Podcasts Found")).foregroundStyle(.secondary) }
                    } else {
                        ForEach(model.searchResults) { result in
                            HStack(alignment: .top) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(result.title)
                                    if !result.author.isEmpty {
                                        Text(result.author).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 8)
                                if model.isSubscribed(result) {
                                    Button(clioText("Unsubscribe")) { model.unsubscribe(result.feedURL.absoluteString) }
                                } else {
                                    Button(clioText("Subscribe")) {
                                        Task { await model.subscribe(result) }
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text(clioText("Search Results"))
                }
            }
            if subs.isEmpty && trimmed.isEmpty {
                ContentUnavailableView {
                    Label(clioText("No Subscriptions"), systemImage: "mic")
                } description: {
                    Text(clioText("Search for a podcast and subscribe to it."))
                }
                .listRowBackground(Color.clear)
            }
        }
        .navigationTitle(clioText("Podcasts"))
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $term, prompt: Text(clioText("Search Podcasts")))
        .onSubmit(of: .search) { search() }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { Task { await model.refreshAll(manual: true) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.refreshing)
                .accessibilityLabel(Text(clioText("Refresh")))
            }
        }
    }

    private func search() {
        let q = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searching = true
        Task {
            await runtime.podcasts.search(q)
            searching = false
        }
    }
}

struct ClioPodcastEpisodesScreen: View {
    let subscriptionID: String
    private let runtime = ClioRuntime.shared

    var body: some View {
        let sub = runtime.podcasts.library.subscription(subscriptionID)
        let episodes = sub?.episodes ?? []
        let player = runtime.playback.podcast
        List {
            ForEach(episodes) { episode in
                let current = player.episode?.id == episode.id && player.subscriptionID == subscriptionID
                let playing = current && player.nowPlaying?.isPlaying == true
                Button {
                    if current {
                        runtime.playback.togglePodcastPlayback()
                    } else {
                        runtime.playback.playPodcast(episode, in: subscriptionID)
                    }
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: playing ? "pause.circle.fill" : "play.circle")
                            .font(.title3)
                            .foregroundStyle(.white)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(episode.title).foregroundStyle(.primary)
                            let when = episode.published?.formatted(date: .abbreviated, time: .omitted) ?? ""
                            let length = episode.duration.map { VoiceMemoNaming.duration($0) } ?? ""
                            let subline = [when, length].filter { !$0.isEmpty }.joined(separator: " · ")
                            if !subline.isEmpty {
                                Text(subline).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .navigationTitle(sub?.title ?? clioText("Podcasts"))
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if episodes.isEmpty {
                ContentUnavailableView {
                    Label(clioText("No Episodes"), systemImage: "mic.slash")
                }
            }
        }
        .refreshable { await runtime.podcasts.refresh(id: subscriptionID, manual: true) }
    }
}

// MARK: - Fitness

struct ClioFitnessScreen: View {
    private let runtime = ClioRuntime.shared

    var body: some View {
        let fitness = runtime.fitness
        List {
            Section {
                ClioStatRow(title: clioText("Steps Today"), value: "\(fitness.stepsToday)")
                ClioStatRow(title: clioText("Distance Today"), value: ClioFormat.km(fitness.distanceTodayKm))
            }
            Section {
                if fitness.isWorkingOut {
                    ClioStatRow(title: clioText("Elapsed"), value: ClioFormat.clock(fitness.elapsed))
                    ClioStatRow(title: clioText("Distance"), value: ClioFormat.km(fitness.liveKm))
                    ClioStatRow(title: clioText("Calories"), value: "\(Int(fitness.liveKcal.rounded())) kcal")
                    if let bpm = fitness.liveHeartRate {
                        ClioStatRow(title: clioText("Heart Rate"), value: "\(bpm) bpm")
                    }
                    Button(fitness.isPaused ? clioText("Resume") : clioText("Pause")) { fitness.togglePause() }
                        .disabled(!fitness.canPause)
                    Button(role: .destructive) {
                        Task { await fitness.end() }
                    } label: {
                        Text(clioText("End"))
                    }
                } else {
                    Button(clioText("Start Walk")) { Task { await fitness.start(.walk) } }
                    Button(clioText("Start Run")) { Task { await fitness.start(.run) } }
                }
                if fitness.access != .ready {
                    Button(clioText("Allow Health Access")) { Task { await fitness.open() } }
                }
                if let message = fitness.message {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(clioText("Fitness"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await fitness.refresh() }
    }
}

// MARK: - Radio

struct ClioRadioScreen: View {
    private let runtime = ClioRuntime.shared

    var body: some View {
        let radio = runtime.radio
        let stations = radio.state.localStations.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        List {
            Section {
                if let station = radio.currentStation {
                    ClioStatRow(title: station.name,
                                value: String(format: "%.1f MHz", radio.state.frequency(of: station) ?? radio.state.frequencyMHz))
                } else {
                    Text(clioText("No Stations")).foregroundStyle(.secondary)
                }
                if let song = radio.song, radio.isOn {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(song.title).font(.subheadline.weight(.medium))
                        Text(song.artist).font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 12) {
                    if radio.isOn {
                        Button(radio.isPaused ? clioText("Resume") : clioText("Pause")) { radio.togglePause() }
                            .buttonStyle(.borderedProminent)
                        Button(clioText("Stop")) { radio.turnOff() }
                            .buttonStyle(.bordered)
                    } else {
                        Button(clioText("Play")) { radio.turnOn() }
                            .buttonStyle(.borderedProminent)
                    }
                }
                if radio.noSignal {
                    Text(clioText("No Signal")).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                if radio.isRefreshing && stations.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(clioText("Loading Stations…")).foregroundStyle(.secondary)
                    }
                } else if stations.isEmpty {
                    Text(clioText("No Stations")).foregroundStyle(.secondary)
                } else {
                    ForEach(stations) { station in
                        Button { radio.tune(to: station) } label: {
                            HStack {
                                Text(station.name).foregroundStyle(.primary)
                                Spacer()
                                if let f = radio.state.frequency(of: station) {
                                    Text(String(format: "%.1f", f))
                                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                }
                                if radio.currentStation?.id == station.id && radio.isOn {
                                    Image(systemName: "speaker.wave.2.fill").font(.caption)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
                Button(clioText("Refresh")) { Task { await radio.refresh() } }
                    .disabled(radio.isRefreshing)
            } header: {
                Text(clioText("Local Stations"))
            }
        }
        .navigationTitle(clioText("Radio"))
        .navigationBarTitleDisplayMode(.inline)
        .task { radio.refreshIfStale() }
    }
}

// MARK: - Clock

struct ClioClockScreen: View {
    private let clock = ClioClockModel.shared
    @State private var minutes = 5

    var body: some View {
        List {
            Section {
                TimelineView(.periodic(from: .now, by: 0.05)) { _ in
                    Text(ClioFormat.stopwatch(clock.elapsed()))
                        .font(.system(size: 40, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                HStack(spacing: 12) {
                    Button(clock.stopwatchRunning ? clioText("Stop") : clioText("Start")) { clock.toggle() }
                        .buttonStyle(.borderedProminent)
                    Button(clioText("Lap")) { clock.lap() }
                        .buttonStyle(.bordered)
                        .disabled(!clock.stopwatchRunning)
                    Button(clioText("Reset")) { clock.reset() }
                        .buttonStyle(.bordered)
                        .disabled(clock.elapsed() == 0 && clock.laps.isEmpty)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                ForEach(Array(clock.laps.enumerated()), id: \.offset) { index, lap in
                    ClioStatRow(title: String(format: clioText("Lap %lld"), clock.laps.count - index),
                                value: ClioFormat.stopwatch(lap))
                }
            } header: {
                Text(clioText("Stopwatch"))
            }
            Section {
                switch clock.timerPhase {
                case .idle:
                    Stepper(value: $minutes, in: 1...180) {
                        Text(String(format: clioText("%lld min"), minutes))
                    }
                    Button(clioText("Start")) { clock.startTimer(minutes: minutes) }
                case .running, .paused:
                    TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                        Text(ClioFormat.clock(clock.remaining()))
                            .font(.system(size: 40, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    HStack(spacing: 12) {
                        Button(clock.timerPhase == .paused ? clioText("Resume") : clioText("Pause")) {
                            if clock.timerPhase == .paused { clock.resumeTimer() } else { clock.pauseTimer() }
                        }
                        .buttonStyle(.borderedProminent)
                        Button(role: .destructive) {
                            clock.cancelTimer()
                        } label: {
                            Text(clioText("Cancel"))
                        }
                        .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                case .finished:
                    Text(clioText("Time is up"))
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .center)
                    Button(clioText("OK")) { clock.dismissFinishedTimer() }
                        .frame(maxWidth: .infinity, alignment: .center)
                }
            } header: {
                Text(clioText("Timer"))
            }
        }
        .navigationTitle(clioText("Clock"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Voice Memos

struct ClioVoiceMemosScreen: View {
    private let runtime = ClioRuntime.shared

    var body: some View {
        let memos = runtime.memos
        let recorder = memos.recorder
        List {
            Section {
                switch recorder.phase {
                case .idle:
                    Button(clioText("Record")) { Task { await runtime.recordMemo() } }
                case .recording, .paused:
                    HStack(spacing: 10) {
                        Image(systemName: "waveform")
                        Text(ClioFormat.clock(recorder.elapsed)).monospacedDigit()
                        Spacer()
                    }
                    HStack(spacing: 12) {
                        Button(recorder.phase == .paused ? clioText("Resume") : clioText("Pause")) {
                            if recorder.phase == .paused { recorder.resume() } else { recorder.pause() }
                        }
                        .buttonStyle(.borderedProminent)
                        Button(clioText("Stop")) { _ = recorder.stop() }
                            .buttonStyle(.bordered)
                    }
                }
                if recorder.isDenied {
                    Text(clioText("Microphone access is off. Allow it in Settings, then turn Use Microphone on again."))
                        .font(.footnote).foregroundStyle(.secondary)
                } else if recorder.failed {
                    Text(clioText("Couldn't record. Check the microphone and try again."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                if memos.store.memos.isEmpty {
                    Text(clioText("No Recordings")).foregroundStyle(.secondary)
                } else {
                    ForEach(memos.store.memos) { memo in
                        let playing = memos.store.playingID == memo.id
                        Button {
                            memos.store.togglePlay(memo)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: playing ? "stop.circle.fill" : "play.circle.fill").font(.title2)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(memo.title ?? clioText("Voice Memo")).foregroundStyle(.primary)
                                    Text("\(memo.record.date.formatted(date: .abbreviated, time: .shortened)) · \(VoiceMemoNaming.duration(memo.record.duration))")
                                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .swipeActions {
                            Button(role: .destructive) {
                                memos.store.delete(memo)
                            } label: {
                                Text(clioText("Delete"))
                            }
                        }
                    }
                }
            } header: {
                Text(clioText("Recordings"))
            }
        }
        .navigationTitle(clioText("Voice Memos"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            memos.open()
            while !Task.isCancelled {
                memos.store.tick()
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        .onDisappear {
            if memos.recorder.phase != .idle { _ = memos.recorder.stop() }
            memos.store.stopPlaying()
        }
    }
}
#endif
