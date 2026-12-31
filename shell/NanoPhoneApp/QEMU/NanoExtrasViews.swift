#if NANO_QEMU
import AVFoundation
import Contacts
import EventKit
import NanoOnWatchCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

nonisolated private struct PickedMovie: Transferable {
    let url: URL
    let title: String
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "." + ext)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest, title: received.file.deletingPathExtension().lastPathComponent)
        }
    }
}

/// Photos, videos and personal data on their way to the iPod. The work lives
/// here, so closing the sheet doesn't lose it.
@MainActor
@Observable
final class NanoExtras {
    static let shared = NanoExtras()

    enum Job { case photos, video }
    struct Note { let text: String; var failed = false }

    private(set) var photoCount = 0
    private(set) var videoCount = 0
    private(set) var job: Job?
    private(set) var removingVideos = false
    private(set) var done = 0
    private(set) var total = 0
    private(set) var progress = 0.0
    private(set) var photoNote: Note?
    private(set) var videoNote: Note?
    private(set) var personal = 0
    private(set) var personalDenied = false
    private(set) var personalPartial = false
    @ObservationIgnored private var cancelled = false
    var working: Bool { job != nil }
    private var six: Bool { NanoQEMUEngine.shared.isSix }

    func refresh() {
        if six {
            Task { photoCount = await NanoQEMUEngine.shared.sixPhotoCount() }
            return
        }
        photoCount = Int(nano_extras_photo_count())
        videoCount = Int(nano_extras_video_count())
        personal = Int(nano_extras_pim_mask())
        personalPartial = personal != 0 && nano_extras_pim_last() & 2 != 0
        nano_clock_set_notify_text(ft("Timer"), ft("Time is up"))
    }

    func opened() {
        if job == nil { photoNote = nil; videoNote = nil }
        personalDenied = false
        refresh()
    }

    func cancel() {
        cancelled = true
        if job == .video { nano_extras_video_cancel() }
    }

    private var soon: String { ft("Added. It appears on iPod within a minute.") }

    // MARK: Photos

    func addPhotos(_ items: [PhotosPickerItem]) {
        Task {
            await addPhotos(count: items.count) { i in try? await items[i].loadTransferable(type: Data.self) }
        }
    }

    func addPhotos(count: Int, load: (Int) async -> Data?) async {
        guard job == nil, count > 0 else { return }
        job = .photos; done = 0; total = count; cancelled = false; photoNote = nil
        let work = FileManager.default.temporaryDirectory.appending(path: "photos-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer {
            job = nil
            try? FileManager.default.removeItem(at: work)
            refresh()
        }
        let failure = Note(text: ft("Couldn't add photos. Nothing on iPod changed. Try again."), failed: true)
        var paths: [String] = []
        for i in 0..<count {
            if cancelled { return }
            guard let data = await load(i) else { photoNote = failure; return }
            let url = work.appending(path: "\(i).img")
            guard (try? data.write(to: url)) != nil else { photoNote = failure; return }
            paths.append(url.path)
            done = (i + 1) / 2
        }
        let files = paths
        var ok: Bool
        if six {
            let tree = work.appending(path: "tree")
            let root = tree.path
            ok = await Task.detached { writeSixPhotos(tree: root, paths: files) }.value
            if cancelled { return }
            done = count
            if ok { ok = await NanoQEMUEngine.shared.replaceSixFiles(under: "Photos", with: tree) }
        } else {
            ok = await Task.detached { nano_extras_photos_begin() == NANO_EX_OK }.value
            for (i, path) in files.enumerated() where ok {
                if cancelled { nano_extras_photos_cancel(); return }
                ok = await Task.detached { nano_extras_photos_add(path) == NANO_EX_OK }.value
                done = count / 2 + (i + 1) / 2
            }
            if ok, !cancelled {
                ok = await Task.detached { nano_extras_photos_publish() == NANO_EX_OK }.value
            } else {
                nano_extras_photos_cancel()
                if cancelled { return }
            }
        }
        photoNote = !ok ? failure : Note(text: six ? ft("Photos synced to iPod") : soon)
    }

    func removePhotos() {
        guard job == nil else { return }
        job = .photos; done = 0; total = 0; photoNote = nil
        Task {
            let ok = six ? await NanoQEMUEngine.shared.replaceSixFiles(under: "Photos", with: nil)
                : await Task.detached { nano_extras_photos_remove() == NANO_EX_OK }.value
            job = nil
            photoNote = ok ? Note(text: ft("Photos removed from iPod"))
                : Note(text: ft("Couldn't remove photos. Try again."), failed: true)
            refresh()
        }
    }

    // MARK: Videos

    func addVideo(_ item: PhotosPickerItem) {
        Task {
            await addVideo(temporary: true) {
                guard let m = try? await item.loadTransferable(type: PickedMovie.self) else { return nil }
                return (m.url, m.title)
            }
        }
    }

    func addVideo(temporary: Bool, load: () async -> (URL, String)?) async {
        guard job == nil else { return }
        job = .video; progress = 0; cancelled = false; videoNote = nil
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            job = nil
            UIApplication.shared.isIdleTimerDisabled = false
            refresh()
        }
        let failure = Note(text: ft("Couldn't add this video. Check that it plays on iPhone and that there's enough space."), failed: true)
        guard let (url, title) = await load() else { if !cancelled { videoNote = failure }; return }
        defer { if temporary { try? FileManager.default.removeItem(at: url) } }
        if cancelled { return }
        guard nano_extras_video_start(url.path, title) == NANO_EX_OK else { videoNote = failure; return }
        while Int(nano_extras_video_status()) == NANO_VIDEO_WORK {
            progress = Double(nano_extras_video_progress())
            try? await Task.sleep(for: .milliseconds(250))
        }
        switch Int(nano_extras_video_status()) {
        case NANO_VIDEO_OK: videoNote = Note(text: soon)
        case NANO_VIDEO_CANCELLED: break
        default: videoNote = failure
        }
    }

    func removeVideos() {
        guard job == nil else { return }
        job = .video; removingVideos = true; videoNote = nil
        Task {
            let ok = await Task.detached { nano_extras_videos_remove() == NANO_EX_OK }.value
            job = nil
            removingVideos = false
            videoNote = ok ? Note(text: ft("Videos removed from iPod"))
                : Note(text: ft("Couldn't remove videos. Try again."), failed: true)
            refresh()
        }
    }

    // MARK: Contacts, calendars, reminders, notes

    static let personalApps = ["Contacts", "Calendar", "Reminders", "Notes"]

    func setPersonal(_ kind: Int, _ on: Bool) {
        personalDenied = false
        if on { personal |= 1 << kind } else { personal &= ~(1 << kind) }
        Task {
            if on, nano_extras_pim_authorized(Int32(kind)) == 0 {
                guard await Self.ask(kind) else {
                    personalDenied = true
                    refresh()
                    return
                }
            }
            nano_extras_pim_set(Int32(kind), on ? 1 : 0)
            if on { NanoApps.shared.ensure([Self.personalApps[kind]]) }
            refresh()
        }
    }

    private nonisolated static func ask(_ kind: Int) async -> Bool {
        switch kind {
        case 0: (try? await CNContactStore().requestAccess(for: .contacts)) ?? false
        case 1: (try? await EKEventStore().requestFullAccessToEvents()) ?? false
        case 2: (try? await EKEventStore().requestFullAccessToReminders()) ?? false
        default: true
        }
    }
}

nonisolated private func writeSixPhotos(tree: String, paths: [String]) -> Bool {
    var owned: [UnsafeMutablePointer<CChar>] = paths.compactMap { strdup($0) }
    defer { owned.forEach { free($0) } }
    return owned.withUnsafeMutableBufferPointer {
        nano_extras_photos_six_write(tree, $0.baseAddress!, Int32(paths.count)) == NANO_EX_OK
    }
}

private struct NoteLabel: View {
    let note: NanoExtras.Note
    var body: some View {
        Label {
            Text(note.text)
        } icon: {
            Image(systemName: note.failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(note.failed ? .orange : .green)
        }
    }
}

private struct SettingsLink: View {
    @Environment(\.openURL) private var openURL
    var body: some View {
        Button(ft("Allow Access in Settings")) {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }
}

private struct MediaRow: View {
    let title: String
    let symbol: String
    let count: Int
    var body: some View {
        LabeledContent {
            Text(count > 0 ? count.formatted() : ft("Not Synced")).monospacedDigit()
        } label: {
            Label(title, systemImage: symbol)
        }
    }
}

struct NanoPhotosSection: View {
    @State private var extras = NanoExtras.shared
    @State private var picked: [PhotosPickerItem] = []
    @State private var picking = false
    @State private var confirms = false

    var body: some View {
        Section {
            MediaRow(title: ft("Photos"), symbol: "photo", count: extras.photoCount)
                .photosPicker(isPresented: $picking, selection: $picked, maxSelectionCount: 64,
                              selectionBehavior: .ordered, matching: .images)
                .onChange(of: picked) { _, items in
                    guard !items.isEmpty else { return }
                    picked = []
                    extras.addPhotos(items)
                }
            if extras.job == .photos {
                if extras.total > 0 {
                    ProgressView(value: Double(min(extras.done, extras.total)), total: Double(extras.total)) {
                        Text(ft("Adding photos"))
                    }
                    Button(ft("Stop Syncing"), role: .destructive) { extras.cancel() }
                } else {
                    HStack(spacing: 12) { ProgressView(); Text(ft("Removing photos")) }
                }
            } else {
                Button(extras.photoCount > 0 ? ft("Choose Different Photos") : ft("Choose Photos")) { picking = true }
                    .disabled(extras.working)
                if extras.photoCount > 0 {
                    Button(ft("Remove Photos from iPod"), role: .destructive) { confirms = true }
                        .disabled(extras.working)
                        .confirmationDialog(ft("Remove photos from iPod?"), isPresented: $confirms, titleVisibility: .visible) {
                            Button(ft("Remove"), role: .destructive) { extras.removePhotos() }
                        } message: {
                            Text(ft("Photos on iPhone stay where they are."))
                        }
                }
            }
        } footer: {
            if let note = extras.photoNote {
                NoteLabel(note: note)
            } else if NanoQEMUEngine.shared.isSix {
                Text(ft("iPod restarts after syncing."))
            }
        }
    }
}

struct NanoVideosSection: View {
    @State private var extras = NanoExtras.shared
    @State private var picked: PhotosPickerItem?
    @State private var picking = false
    @State private var importing = false
    @State private var confirms = false

    var body: some View {
        Section {
            MediaRow(title: ft("Videos"), symbol: "film", count: extras.videoCount)
                .photosPicker(isPresented: $picking, selection: $picked, matching: .videos, preferredItemEncoding: .current)
                .onChange(of: picked) { _, item in
                    guard let item else { return }
                    picked = nil
                    extras.addVideo(item)
                }
                .fileImporter(isPresented: $importing, allowedContentTypes: [.movie]) { result in
                    guard case let .success(url) = result else { return }
                    Task {
                        let granted = url.startAccessingSecurityScopedResource()
                        defer { if granted { url.stopAccessingSecurityScopedResource() } }
                        await extras.addVideo(temporary: false) { (url, url.deletingPathExtension().lastPathComponent) }
                    }
                }
            if extras.removingVideos {
                HStack(spacing: 12) { ProgressView(); Text(ft("Removing videos")) }
            } else if extras.job == .video {
                ProgressView(value: extras.progress) { Text(ft("Adding video")) }
                Button(ft("Stop Syncing"), role: .destructive) { extras.cancel() }
            } else {
                Menu(ft("Add Video")) {
                    Button(ft("Photo Library"), systemImage: "photo.on.rectangle") { picking = true }
                    Button(ft("Files"), systemImage: "folder") { importing = true }
                    let own = ImportedVideoStore.shared.videos
                    if !own.isEmpty {
                        Menu(ft("Videos in ClioPod"), systemImage: "film.stack") {
                            ForEach(own) { v in
                                Button(v.title) {
                                    let url = ImportedVideoStore.shared.fileURL(v), title = v.title
                                    Task { await extras.addVideo(temporary: false) { (url, title) } }
                                }
                            }
                        }
                    }
                }
                .disabled(extras.working)
                if extras.videoCount > 0 {
                    Button(ft("Remove Videos from iPod"), role: .destructive) { confirms = true }
                        .disabled(extras.working)
                        .confirmationDialog(ft("Remove videos from iPod?"), isPresented: $confirms, titleVisibility: .visible) {
                            Button(ft("Remove"), role: .destructive) { extras.removeVideos() }
                        } message: {
                            Text(ft("The original videos stay where they are."))
                        }
                }
            }
        } footer: {
            if extras.job == .video && !extras.removingVideos {
                Text(ft("Keep the app open until this finishes."))
            } else if let note = extras.videoNote {
                NoteLabel(note: note)
            }
        }
    }
}

struct NanoPersonalSection: View {
    @State private var extras = NanoExtras.shared

    var body: some View {
        Section {
            toggle(0, ft("Contacts"), "person.crop.circle")
            toggle(1, ft("Calendars"), "calendar")
            toggle(2, ft("Reminders"), "checklist")
            toggle(3, ft("Notes"), "note.text")
            if extras.personalDenied { SettingsLink() }
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if extras.personalPartial {
                    NoteLabel(note: .init(text: ft("Some changes couldn't sync. iPod tries again automatically."), failed: true))
                }
                if extras.personal != 0 {
                    Text(ft("Edits and deletions on iPod also apply on iPhone. Notes are text files in Files › On My iPhone › Anachronano › Nano Notes."))
                }
            }
        }
    }

    private func toggle(_ kind: Int, _ title: String, _ symbol: String) -> some View {
        Toggle(isOn: Binding { extras.personal & (1 << kind) != 0 } set: { extras.setPersonal(kind, $0) }) {
            Label(title, systemImage: symbol)
        }
    }
}

struct NanoRecordingsView: View {
    @State private var files: [URL]?
    @State private var micOn = nano_extras_mic_on() != 0
    @State private var micDenied = false
    @State private var player: AVAudioPlayer?
    @State private var playing: URL?
    private var six: Bool { NanoQEMUEngine.shared.isSix }

    var body: some View {
        Form {
            if !six {
                Section {
                    Toggle(ft("Use Microphone"), isOn: Binding { micOn } set: { on in Task { await setMic(on) } })
                    if micDenied { SettingsLink() }
                } footer: {
                    Text(ft("Lets Voice Memos on iPod record with iPhone's microphone."))
                }
            }
            if let files {
                if files.isEmpty {
                    ContentUnavailableView(ft("No Recordings"), systemImage: "waveform",
                                           description: Text(six ? ft("Workouts you finish on iPod appear here.")
                                                             : ft("Voice memos and workouts you finish on iPod appear here.")))
                } else {
                    Section { ForEach(files, id: \.path) { row($0) } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(six ? ft("Workouts") : ft("Recordings and Workouts"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .task(id: playing) {
            while playing != nil, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                if player?.isPlaying != true { stop() }
            }
        }
        .onDisappear { stop() }
    }

    private func row(_ url: URL) -> some View {
        let audio = ["m4a", "wav", "aac", "caf"].contains(url.pathExtension.lowercased())
        let name = Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(url.deletingPathExtension().lastPathComponent).foregroundStyle(Color.primary)
                if !six {
                    Text(audio ? ft("Voice Memo") : ft("Workout")).font(.footnote).foregroundStyle(Color.secondary)
                }
            }
        } icon: {
            Image(systemName: !audio ? "figure.run" : playing == url ? "stop.fill" : "play.fill")
        }
        return HStack {
            if audio {
                Button { toggle(url) } label: { name.contentShape(.rect) }.buttonStyle(.plain)
            } else {
                name
            }
            Spacer()
            ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(ft("Share")))
        }
    }

    private func load() async {
        if six {
            files = await NanoQEMUEngine.shared.sixRecordings()
        } else {
            files = await Task.detached { nano_extras_rec_files().compactMap { $0["url"] as? URL } }.value
        }
    }

    private func setMic(_ on: Bool) async {
        micDenied = false
        let granted = on ? await AVAudioApplication.requestRecordPermission() : true
        if !granted {
            micDenied = true
            return
        }
        nano_mic_set(on ? 1 : 0)
        micOn = nano_extras_mic_on() != 0
    }

    private func toggle(_ url: URL) {
        let same = playing == url
        stop()
        guard !same, let p = try? AVAudioPlayer(contentsOf: url), p.play() else { return }
        player = p
        playing = url
    }

    private func stop() {
        player?.stop()
        player = nil
        playing = nil
    }
}

/// The iPod's clock and settings, read again while a page shows them.
private struct ClockState: Equatable {
    var ready = false
    var timer = 0, left = 0, timerReady = false, timerFailed = false
    var alerts = false, alertsFailed = false
    var watch = 0, total = 0, laps: [Int] = [], watchReady = false, watchFailed = false
    var settings: [Int: Bool] = [:]
    var settingsReady = false, settingsFailed = false

    static let keys = [NANO7_SET_SHAKE, NANO7_SET_SOUND_CHECK, NANO7_SET_SLIDE_REPEAT,
                       NANO7_SET_SLIDE_SHUFFLE, NANO7_SET_VIDEO_START].map { Int($0) }

    static func read() -> ClockState {
        var s = ClockState()
        s.ready = nano_clock_ready() != 0
        guard s.ready else { return s }
        s.timer = Int(nano_clock_timer_state())
        s.left = Int(nano_clock_timer_remain_ms()) / 1000
        s.timerReady = nano_clock_timer_acked() != 0
        s.timerFailed = nano_clock_timer_failed() != 0
        s.alerts = nano_clock_alerts() != 0
        s.alertsFailed = nano_clock_alerts_failed() != 0
        s.watch = Int(nano_clock_watch_state())
        s.total = Int(nano_clock_watch_total_ms()) / 100
        s.laps = (0..<max(0, nano_clock_watch_laps())).map { Int(nano_clock_watch_lap($0)) }
        s.watchReady = nano_clock_watch_acked() != 0
        s.watchFailed = nano_clock_watch_failed() != 0
        for k in keys {
            let v = nano_clock_setting(Int32(k))
            if v == 0 || v == 1 { s.settings[k] = v == 1 }
        }
        s.settingsReady = nano_clock_setting_acked() != 0
        s.settingsFailed = nano_clock_setting_failed() != 0
        return s
    }
}

private struct ClockPolling: ViewModifier {
    @Binding var state: ClockState
    func body(content: Content) -> some View {
        content.task {
            while !Task.isCancelled {
                let now = ClockState.read()
                if now != state { state = now }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }
}

struct NanoClockView: View {
    @State private var s = ClockState.read()
    @State private var hours = 0
    @State private var minutes = 5
    @State private var seconds = 0

    var body: some View {
        Form {
            if !s.ready {
                HStack(spacing: 12) { ProgressView(); Text(ft("Starting")) }
            } else {
                Section {
                    timer
                    Toggle(ft("Notify When Done"), isOn: Binding { s.alerts } set: {
                        s.alerts = $0
                        nano_clock_set_alerts($0 ? 1 : 0)
                    })
                    if s.alertsFailed { SettingsLink() }
                } header: {
                    Text(ft("Timer"))
                } footer: {
                    if s.timerFailed { failed }
                }
                Section {
                    stopwatch
                } header: {
                    Text(ft("Stopwatch"))
                } footer: {
                    if s.watchFailed { failed }
                }
            }
        }
        .navigationTitle(ft("Timer and Stopwatch"))
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ClockPolling(state: $s))
    }

    private var failed: some View {
        NoteLabel(note: .init(text: ft("iPod didn't respond. Try again."), failed: true))
    }

    private func face(_ text: String) -> some View {
        Text(text).font(.system(size: 44, weight: .light)).monospacedDigit().frame(maxWidth: .infinity)
    }

    @ViewBuilder private var timer: some View {
        let runs = s.timer == Int(NANO7_TIMER_RUNS)
        if runs || s.timer == Int(NANO7_TIMER_PAUSED) {
            face(Self.clock(s.left))
            HStack {
                Button(ft("Cancel"), role: .destructive) { _ = nano_clock_timer_cancel() }
                Spacer()
                Button(runs ? ft("Pause") : ft("Resume")) {
                    _ = runs ? nano_clock_timer_pause() : nano_clock_timer_resume()
                }
            }
            .buttonStyle(.bordered)
            .disabled(!s.timerReady)
        } else {
            HStack(spacing: 0) {
                wheel(ft("hr"), $hours, 24)
                wheel(ft("min"), $minutes, 60)
                wheel(ft("sec"), $seconds, 60)
            }
            .frame(height: 130)
            let total = hours * 3600 + minutes * 60 + seconds
            Button(ft("Start")) { _ = nano_clock_timer_start(UInt32(total)) }
                .disabled(!s.timerReady || total == 0)
        }
    }

    private func wheel(_ unit: String, _ value: Binding<Int>, _ n: Int) -> some View {
        Picker(unit, selection: value) {
            ForEach(0..<n, id: \.self) { Text(verbatim: "\($0) \(unit)").tag($0) }
        }
        .pickerStyle(.wheel)
        .frame(maxWidth: .infinity)
        .clipped()
        .contentShape(.rect)
    }

    @ViewBuilder private var stopwatch: some View {
        let runs = s.watch == Int(NANO7_WATCH_RUNS)
        face(Self.clock(s.total / 10) + ".\(max(0, s.total) % 10)")
        HStack {
            Button(runs ? ft("Lap") : ft("Reset")) { _ = nano_clock_watch_secondary() }
                .disabled(s.watch == Int(NANO7_WATCH_NONE) || (runs && s.laps.count >= 199))
            Spacer()
            Button(runs ? ft("Stop") : ft("Start")) { _ = nano_clock_watch_toggle() }
                .tint(runs ? .red : .green)
        }
        .buttonStyle(.bordered)
        .disabled(!s.watchReady)
        ForEach(s.laps.indices.reversed(), id: \.self) { i in
            let ms = s.laps[i]
            LabeledContent(String(format: ft("Lap %lld"), i + 1)) {
                Text(Self.clock(ms / 1000) + String(format: ".%02d", (ms % 1000) / 10)).monospacedDigit()
            }
        }
    }

    private static func clock(_ t: Int) -> String {
        let t = max(t, 0)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
            : String(format: "%02d:%02d", t / 60, t % 60)
    }
}

/// Settings that live on the iPod. Time format, time zone and units follow iPhone.
struct NanoDeviceSettingsSection: View {
    @State private var s = ClockState.read()

    private func name(_ k: Int) -> String {
        switch k {
        case Int(NANO7_SET_SHAKE): ft("Shake to Shuffle")
        case Int(NANO7_SET_SOUND_CHECK): ft("Sound Check")
        case Int(NANO7_SET_SLIDE_REPEAT): ft("Repeat Slideshow")
        case Int(NANO7_SET_SLIDE_SHUFFLE): ft("Shuffle Slideshow")
        default: ft("Resume Videos")
        }
    }

    var body: some View {
        let known = ClockState.keys.filter { s.settings[$0] != nil }
        if !known.isEmpty {
            Section {
                ForEach(known, id: \.self) { k in
                    Toggle(name(k), isOn: Binding { s.settings[k] ?? false } set: { on in
                        if nano_clock_set_toggle(Int32(k), on ? 1 : 0) != 0 { s.settings[k] = on }
                    })
                }
            } header: {
                Text(verbatim: "iPod").modifier(ClockPolling(state: $s))
            } footer: {
                if s.settingsFailed {
                    NoteLabel(note: .init(text: ft("iPod didn't respond. Try again."), failed: true))
                }
            }
        }
    }
}

/// Continues the current song on the other side. Shown only when it can.
struct NanoHandoffRow: View {
    @State private var direction = NanoHandoffRow.now()
    @State private var busy = false
    @State private var failed: String?

    /// 0 nothing, 1 to iPod, 2 to Music, 3 to iPod through shared playback.
    private static func now() -> Int {
        if nano_qemu_bridge_handoff_auto_ready() { return 3 }
        if nano_qemu_bridge_handoff_is_shared() { return 0 }
        let d = Int(nano_handoff_direction())
        return d == NANO_HAND_TO_MUSIC ? 2 : d == NANO_HAND_TO_IPOD ? 1 : 0
    }

    var body: some View {
        if direction != 0 {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button(direction == 2 ? ft("Continue in Music") : ft("Continue on iPod"),
                           systemImage: "arrow.left.arrow.right") { Task { await run() } }
                        .disabled(busy)
                    if busy { Spacer(); ProgressView() }
                }
                if let failed { Text(failed).font(.footnote).foregroundStyle(.secondary) }
            }
        }
    }

    private func run() async {
        failed = nil
        busy = true
        defer { busy = false }
        nano_qemu_bridge_wake()
        try? await Task.sleep(for: .milliseconds(600))
        var code = Int(NANO_EX_OK)
        if direction == 3 {
            if !nano_qemu_bridge_handoff_auto() { code = Int(NANO_EX_FAIL) }
        } else {
            code = Int(nano_handoff_start(direction == 2 ? 1 : 0))
            if code == Int(NANO_EX_OK) {
                while Int(nano_handoff_status()) == NANO_HAND_WORK { try? await Task.sleep(for: .milliseconds(150)) }
                code = Int(nano_handoff_result())
            }
        }
        switch code {
        case Int(NANO_EX_OK): BodyFirmware.shared.sheet = nil
        case Int(NANO_EX_FILM): failed = ft("Leave the video player on the iPod, then try again.")
        case Int(NANO_EX_NOT_IN_LIBRARY): failed = ft("Sync music to the iPod first, then continue playback.")
        case Int(NANO_EX_QUEUE): failed = ft("Could not read the iPod queue. Playback was left as it was.")
        default: failed = ft("Could not continue playback. Wait a moment and try again.")
        }
    }
}
#endif
