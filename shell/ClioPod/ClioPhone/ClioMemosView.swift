import AVKit
import NanoOnWatchCore
import SwiftUI

/// Voice memos: recorded here or on the Apple Watch. One button; when it is let go
/// the words are there. The list reads as what was said.
struct ClioMemosView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.clioStackNamespace) private var stackNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var opened: Opened?
    @State private var query = ""

    private struct Opened: Identifiable { let id: String }
    private var memos: ClioMemos { runtime.memos }
    private var recorder: MemoRecorder { memos.recorder }
    private var isRecording: Bool { recorder.phase != .idle }

    var body: some View {
        ZStack {
            ClioLight(palette: ClioLightName.mist.palette, sourceID: ClioLightName.mist.rawValue,
                      wash: recorder.phase == .paused ? .paused : nil)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClioScreenTitle(title: String(localized: "memos"))
                        .clioMatched(id: ClioHomeWord.memos.matchedID,
                                     namespace: stackNamespace, reduceMotion: reduceMotion)
                        .padding(.top, ClioLayout.titleBelowBar)
                        .padding(.bottom, ClioLayout.titleGap)
                    if isRecording { live.transition(.opacity) }
                    if recorder.isDenied { denied }
                    if recorder.failed { failure }
                    list
                }
                .padding(.horizontal, ClioLayout.leading)
                .padding(.bottom, ClioLayout.sectionGap)
                .clioReadableMeasure()
            }
            .scrollIndicators(.hidden)
            .clioPageBar(title: String(localized: "memos"))
            .clioBottomBar { actionBar }
        }
        .animation(ClioMotion.animation(reduceMotion: reduceMotion), value: isRecording)
        .sensoryFeedback(trigger: recorder.phase, Self.feedback)
        .sensoryFeedback(.error, trigger: recorder.failed) { _, now in now }
        .task(id: memos.store.memos.count) { memos.open() }
        .onChange(of: memos.latest, initial: true) { _, id in
            guard let id else { return }
            memos.latest = nil
            opened = Opened(id: id)
        }
        #if DEBUG
        .task { if UserDefaults.standard.bool(forKey: "clioMemoRecording") { recorder.showDemo() } }
        #endif
        .sheet(item: $opened) { memo in
            ClioMemoSheet(memos: memos, id: memo.id, quiet: { _ = runtime.playback.handle(.pause) })
        }
    }

    private static func feedback(_ old: MemoRecorder.Phase, _ new: MemoRecorder.Phase) -> SensoryFeedback? {
        switch new {
        // The start and stop haptics play on Apple Watch only.
        case .recording, .idle: .impact(weight: .medium)
        case .paused: .impact(weight: .light)
        }
    }

    private var live: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(ClioTime.playback(recorder.elapsed))
                .font(ClioType.big72())
                .tracking(ClioType.stepsTracking)
                .monospacedDigit()
                .clioOnLight(.focus)
                .accessibilityLabel(Text(recorder.phase == .paused ? String(localized: "paused") : String(localized: "recording")))
                .accessibilityValue(Text(ClioTime.playback(recorder.elapsed)))
            ClioVoiceLine(levels: recorder.levels)
                .frame(height: 64)
                .opacity(recorder.phase == .paused ? 0.4 : 1)
            if !recorder.microphone.isEmpty { ClioMicrophonePicker(name: recorder.microphone) }
        }
        .padding(.bottom, 28)
    }

    private var failure: some View {
        Text(isRecording ? String(localized: "The microphone went silent. What was said is kept; resume to go on.")
                         : String(localized: "The microphone is in use by another app. Nothing was recorded."))
            .font(ClioType.body17())
            .clioOnLight(.focus)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 20)
    }

    private var denied: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "Microphone access is off."))
                .font(ClioType.body17())
                .clioOnLight(.secondary)
            ClioFilledButton(title: String(localized: "allow")) {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        }
        .padding(.bottom, 20)
    }

    @ViewBuilder
    private var list: some View {
        let all = memos.found(query)
        if memos.store.memos.isEmpty, !isRecording {
            Text(String(localized: "Tap the microphone and speak, or hold it for as long as you speak. Your words are written on this iPhone and stay here."))
                .font(ClioType.body17())
                .clioOnLight(.glow)
                .fixedSize(horizontal: false, vertical: true)
        }
        if !isRecording, memos.store.memos.count > 5 || !query.isEmpty {
            ClioInputField(placeholder: String(localized: "Search what was said"), text: $query)
                .padding(.bottom, 12)
            if all.isEmpty {
                Text(String(localized: "No memo says that."))
                    .font(ClioType.body17())
                    .clioOnLight(.glow)
            }
        }
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(all.enumerated()), id: \.element.id) { index, memo in
                ClioListRow(title: memos.title(memo),
                            subtitle: ClioMemoSheet.line(memo),
                            trailing: ClioTime.playback(memo.record.duration)) {
                    opened = Opened(id: memo.id)
                }
                .contextMenu {
                    if let text = memos.text(memo) {
                        Button(String(localized: "Copy"), systemImage: "document.on.document") { UIPasteboard.general.string = text.best }
                    }
                    ShareLink(item: memos.store.url(of: memo))
                    Button(String(localized: "Delete"), systemImage: "trash", role: .destructive) {
                        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion)) { memos.delete(memo) }
                    }
                }
                .clioRise(index: index)
            }
        }
        .disabled(isRecording)
        .opacity(isRecording ? 0.4 : 1)
    }

    private var actionBar: some View {
        HStack(alignment: .center) {
            if isRecording {
                let paused = recorder.phase == .paused
                ClioGlassIconButton(systemName: paused ? "mic.fill" : "pause.fill",
                                    label: paused ? String(localized: "resume") : String(localized: "pause")) {
                    paused ? recorder.resume() : recorder.pause()
                }
            }
            Spacer()
            ClioRecordButton(recorder: recorder) { await runtime.recordMemo() }
        }
    }
}

/// Tap to start and tap to stop, or hold for as long as you speak. Recording begins
/// as the finger comes down, so the first word is there.
private struct ClioRecordButton: View {
    let recorder: MemoRecorder
    let record: () async -> Void
    @State private var down: (at: Date, stops: Bool)?

    private var isRecording: Bool { recorder.phase != .idle }

    private func toggle() {
        if isRecording { recorder.stop() } else { Task { await record() } }
    }

    var body: some View {
        Image(systemName: isRecording ? "stop.fill" : "mic.fill")
            .contentTransition(.symbolEffect(.replace))
            .font(ClioType.icon.weight(.semibold))
            .clioGlassGlyph()
            .frame(width: 72, height: 72)
            .contentShape(.circle)
            .glassEffect(isRecording ? .regular.tint(.red.opacity(0.7)).interactive() : .regular.interactive(), in: .circle)
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard down == nil else { return }
                    down = (Date(), isRecording)
                    if !isRecording { Task { await record() } }
                }
                .onEnded { _ in
                    guard let down else { return }
                    self.down = nil
                    if down.stops || Date().timeIntervalSince(down.at) > 0.6 { recorder.stop() }
                })
            .environment(\.colorScheme, .dark)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(Text(isRecording ? String(localized: "stop") : String(localized: "record")))
            .accessibilityAction { toggle() }
            .accessibilityAction(.magicTap) { toggle() }
            .accessibilityIdentifier("clio.memos.record")
            .keyboardShortcutButton { toggle() }
    }
}

private extension View {
    /// Command-R on a keyboard, as in every recorder.
    func keyboardShortcutButton(_ action: @escaping () -> Void) -> some View {
        background {
            Button("", action: action)
                .keyboardShortcut("r")
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}

/// Which microphone is listening. A tap opens the system's own list, with live levels.
private struct ClioMicrophonePicker: View {
    let name: String
    @State private var picker = AVInputPickerInteraction(audioSession: .sharedInstance())

    var body: some View {
        ClioTextToggle(title: name, keepsCase: true) { picker.present() }
            .background(Anchor(interaction: picker))
            .accessibilityHint(Text(String(localized: "Choose a microphone")))
    }

    private struct Anchor: UIViewRepresentable {
        let interaction: AVInputPickerInteraction
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.addInteraction(interaction)
            return view
        }
        func updateUIView(_ view: UIView, context: Context) {}
    }
}

/// The voice as a row of lines, the newest at the right.
private struct ClioVoiceLine: View {
    let levels: [Double]

    var body: some View {
        Canvas { context, size in
            let step = size.width / CGFloat(MemoRecorder.shownLevels)
            for (i, level) in levels.enumerated() {
                let x = size.width - step * (CGFloat(levels.count - i) - 0.5)
                let h = max(3, size.height * level)
                let bar = CGRect(x: x - 1.5, y: (size.height - h) / 2, width: 3, height: h)
                context.fill(Path(roundedRect: bar, cornerRadius: 1.5), with: .color(.white.opacity(0.35 + 0.65 * Double(i + 1) / Double(levels.count))))
            }
        }
        .accessibilityHidden(true)
    }
}

/// One memo: what it says, tidied, and as it was said, where a line touched plays
/// from there.
private struct ClioMemoSheet: View {
    let memos: ClioMemos
    let id: String
    let quiet: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var renames = false
    @State private var name = ""
    @State private var deletes = false
    @State private var asSaid = false
    @State private var edits = false
    @State private var draft = ""
    @State private var copied = false

    private var store: ReceivedMemoStore { memos.store }

    /// When, and over which song.
    static func line(_ memo: ReceivedMemoStore.Memo) -> String {
        let date = memo.record.date.formatted(date: .abbreviated, time: .shortened)
        return memo.heard.map { date + "  ♪ " + $0 } ?? date
    }

    var body: some View {
        if let memo = store.memos.first(where: { $0.id == id }) {
            ClioSheetPage(title: memo.title ?? memo.record.date.formatted(.dateTime.month().day().hour().minute()),
                          // Its own first words would stand twice.
                          subtitle: memo.title != nil ? Self.line(memo) : memo.heard.map { "♪ " + $0 } ?? "",
                          closeTitle: String(localized: "Done"), onClose: {
                              if edits { finishEditing() } else { dismiss() }
                          }) {
                words(memo)
                TimelineView(.periodic(from: .now, by: 0.2)) { _ in player(memo) }
                    .padding(.top, 12)
            }
            .interactiveDismissDisabled(edits)
            .sensoryFeedback(.success, trigger: copied) { _, now in now }
            .onDisappear { store.stopPlaying() }
            .alert(String(localized: "Rename"), isPresented: $renames) {
                TextField(memos.title(memo), text: $name)
                Button(String(localized: "Cancel"), role: .cancel) {}
                Button(String(localized: "Save")) {
                    store.rename(id, to: name.trimmingCharacters(in: .whitespaces))
                    memos.sendNotes()
                }
            }
            .confirmationDialog(String(localized: "Delete this memo?"), isPresented: $deletes, titleVisibility: .visible) {
                Button(String(localized: "Delete"), role: .destructive) {
                    memos.delete(memo)
                    dismiss()
                }
            } message: {
                Text(String(localized: "The recording and its words are deleted from this iPhone."))
            }
        } else {
            Color.clear.onAppear { dismiss() }
        }
    }

    private func finishEditing() {
        edits = false
        memos.edit(id, to: draft.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func player(_ memo: ReceivedMemoStore.Memo) -> some View {
        let here = store.playingID == id
        let at = here ? store.position : 0
        return HStack(spacing: 16) {
            ClioBuoy(systemName: here && store.isPlaying ? "pause.fill" : "play.fill",
                     label: here && store.isPlaying ? String(localized: "Pause") : String(localized: "Play")) {
                if !here { quiet(); store.togglePlay(memo) } else if store.isPlaying { store.pausePlaying() } else { store.resumePlaying() }
            }
            VStack(spacing: 6) {
                ClioProgressBar(fraction: memo.record.duration > 0 ? at / memo.record.duration : 0, showsThumb: false)
                    .frame(height: 12)
                HStack {
                    Text(ClioTime.playback(at))
                    Spacer()
                    Text(ClioTime.playback(memo.record.duration))
                }
                .font(ClioType.note13())
                .monospacedDigit()
                .clioOnLight(.secondary)
            }
            more(memo)
        }
        // At its end the memo is ready to be played again.
        .onChange(of: here && !store.isPlaying && at == 0) { _, ended in if ended { store.tick() } }
    }

    private func more(_ memo: ReceivedMemoStore.Memo) -> some View {
        Menu {
            Button(String(localized: "Rename"), systemImage: "pencil") {
                name = memo.title ?? ""
                renames = true
            }
            Picker(String(localized: "Label"), systemImage: "tag", selection: Binding(get: { memo.record.tag }, set: { store.setTag(id, $0) })) {
                ForEach(VoiceMemoTag.allCases, id: \.self) { Text(ClioMemos.name($0)).tag($0) }
            }
            .pickerStyle(.menu)
            ShareLink(item: store.url(of: memo))
            if let text = memos.text(memo) {
                ShareLink(String(localized: "Share the words"), item: text.best)
            }
            Button(String(localized: "Delete"), systemImage: "trash", role: .destructive) { deletes = true }
        } label: {
            Image(systemName: "ellipsis")
                .font(ClioType.icon)
                .clioOnLight(.focus)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .accessibilityLabel(Text(String(localized: "More")))
    }

    @ViewBuilder
    private func words(_ memo: ReceivedMemoStore.Memo) -> some View {
        switch memos.words[id] {
        case .heard(let text) where !text.cues.isEmpty || text.tidy != nil:
            if edits {
                TextField("", text: $draft, axis: .vertical)
                    .font(ClioType.row22(draft))
                    .foregroundStyle(.white)
                    .accessibilityLabel(Text(String(localized: "Edit")))
            } else {
                HStack(spacing: 20) {
                    ClioTextToggle(title: copied ? String(localized: "copied") : String(localized: "Copy"), active: true) {
                        UIPasteboard.general.string = asSaid ? text.said : text.best
                        copied = true
                    }
                    if !asSaid {
                        ClioTextToggle(title: String(localized: "Edit")) {
                            draft = text.best
                            edits = true
                        }
                    }
                    if let tidy = text.tidy, tidy != text.said, !text.cues.isEmpty {
                        ClioTextToggle(title: asSaid ? String(localized: "tidied") : String(localized: "as said")) {
                            asSaid.toggle()
                            copied = false
                        }
                    }
                }
                if asSaid || text.tidy == nil { said(memo, text.cues) } else {
                    Text(text.best)
                        .font(ClioType.row22(text.best))
                        .lineSpacing(4)
                        .clioOnLight(.focus)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        case .heard: again(memo, String(localized: "No words were heard."))
        case .unavailable: again(memo, String(localized: "The words could not be made in this language."))
        case .waiting, .listening, nil:
            Label(String(localized: "Writing it down…"), systemImage: "waveform")
                .symbolEffect(.variableColor.iterative)
                .font(ClioType.body17())
                .clioOnLight(.glow)
        }
    }

    private func said(_ memo: ReceivedMemoStore.Memo, _ cues: [PodcastCue]) -> some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            let at = store.playingID == id ? store.position : nil
            VStack(alignment: .leading, spacing: 14) {
                ForEach(cues, id: \.start) { cue in
                    let lit = at.map { $0 >= cue.start - 0.1 && $0 < cue.end + 0.4 } ?? true
                    Button { quiet(); store.seek(memo, to: cue.start) } label: {
                        Text(cue.text)
                            .font(ClioType.row22(cue.text))
                            .clioOnLight(lit ? .focus : .glow)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(.rect)
                    }
                    .buttonStyle(ClioPressFade())
                }
            }
        }
    }

    private func again(_ memo: ReceivedMemoStore.Memo, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text)
                .font(ClioType.body17())
                .clioOnLight(.glow)
            HStack(spacing: 16) {
                ForEach([("zh-TW", "中文"), ("en-US", "English"), ("ja-JP", "日本語")], id: \.0) { code, label in
                    ClioTextToggle(title: label, active: false) { memos.listenAgain(to: memo, language: code) }
                }
            }
        }
    }
}
