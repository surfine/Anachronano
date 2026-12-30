import NanoOnWatchCore
import SwiftUI

// Looks and measures: the user guide, p.45–46 (docs/NANO6-SCREENS.md). The guide has
// no picture of the recorder; where its two buttons stand is an inference.

private func text(_ date: Date, _ template: String, _ zh: Bool) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: zh ? "zh_TW" : "en_US")
    if template == "short" { f.dateStyle = .short; f.timeStyle = .none } else { f.setLocalizedDateFormatFromTemplate(template) }
    return f.string(from: date)
}

public struct Nano6VoiceMemosView: View {
    let store: PlayerOSStore
    /// Debug only: a level held for a screenshot of the meter.
    @State private var debugLevel: Double?
    @Environment(\.nanoCanvas) private var canvas

    private var needleDegrees: Double {
        if let debugLevel { return VUMeter.needleDegrees(forDB: debugLevel) }
        return VUMeter.needleDegrees(forDB: store.voiceMemo.isRecording ? store.voiceMemo.inputPower : VUMeter.floorDB)
    }

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let memo = store.voiceMemo
        let top = canvas.screenTop, drop = canvas.screenHeight - 240
        // Between them, black: the drawing keeps its size, its lower panel stays at the bottom.
        ZStack(alignment: .top) {
            Color.black
            meter.offset(y: top + drop / 2)
            VStack(spacing: 0) {
                // While recording the bar shows the time (p.45).
                NanoStatusBar(store: store, titleOverride: memo.isRecording ? VoiceMemoNaming.duration(memo.elapsed)
                                : (zh ? "語音備忘錄" : "Voice Memos"), look: .black)
                if memo.isRecording {
                    Text(memo.isPaused ? (zh ? "已暫停" : "Paused") : (zh ? "正在錄音" : "Recording"))
                        .font(.nano(13)).foregroundStyle(.white.opacity(0.7))
                }
            }
            ZStack {
                if memo.isRecording {
                    RoundButton(sign: memo.isPaused ? .record : .pause,
                                label: memo.isPaused ? (zh ? "繼續錄音" : "Resume Recording") : (zh ? "暫停" : "Pause")) { store.voiceMemoRecordButton() }
                        .at(85, 0)
                    RoundButton(sign: .stop, label: zh ? "停止" : "Stop") { store.voiceMemoStop() }
                        .at(155, 0)
                } else {
                    RoundButton(sign: .record, label: zh ? "錄音" : "Record") { store.voiceMemoRecordButton() }
                        .at(85, 0)
                    RoundButton(sign: .list, label: zh ? "語音備忘錄列表" : "Voice Memo List") { store.push(.voiceMemoList) }
                        .at(155, 0)
                }
            }
            .frame(width: 240, height: 0)
            .offset(y: top + 205 + drop * 0.75)
        }
        .nanoScreenFrame()
        // 使用者要求的擴充（非韌體）: Double Tap starts recording, then stops and keeps it.
        .nanoPress { store.voiceMemo.isRecording ? store.voiceMemoStop() : store.voiceMemoRecordButton() }
        #if DEBUG
        .onAppear { debugStart() }
        #endif
    }

    private var meter: some View {
        ZStack(alignment: .topLeading) {
            NanoImage("n6_0263", contentMode: .fill).frame(width: 240, height: 240)
            // n6_0268: the 67-pixel needle, pivoting at the cap drawn in n6_0264.
            NanoImage("n6_0268", contentMode: .fill)
                .frame(width: 1.5, height: 67)
                .rotationEffect(.degrees(needleDegrees), anchor: .bottom)
                .offset(x: VUMeter.pivot.x - 0.75, y: VUMeter.pivot.y - 67)
                .animation(.nano(PlayerTransitions.vuNeedle), value: needleDegrees)
            // The meter's glass and the lower panel with the needle's cap.
            NanoImage("n6_0264", contentMode: .fill).frame(width: 240, height: 240)
        }
        .frame(width: 240, height: 240)
        .clipped()
        .accessibilityHidden(true)
    }

    #if DEBUG
    private func debugStart() {
        let defaults = UserDefaults.standard
        // `-nano6DebugVoiceList YES` opens the list for a screenshot; with no recordings
        // saved it shows six stand-in rows without files.
        if defaults.bool(forKey: "nano6DebugVoiceList") {
            if store.voiceMemo.memos.isEmpty {
                store.voiceMemo.memos = (0..<6).map {
                    VoiceMemoRecord(id: "debug\($0)", date: Date(timeIntervalSince1970: Double($0) * 90_000), duration: 75, tag: $0 == 1 ? .idea : .memo)
                }
            }
            store.push(.voiceMemoList)
        }
        // `-nano6DebugVoiceRecord YES` starts a real recording (the simulator uses the Mac's microphone).
        if defaults.bool(forKey: "nano6DebugVoiceRecord"), !store.voiceMemo.isRecording { store.voiceMemoRecordButton() }
        // `-nano6DebugVoiceLevel <n>` holds the needle at -n dBFS (a launch argument's
        // value cannot start with "-").
        if defaults.object(forKey: "nano6DebugVoiceLevel") != nil {
            debugLevel = -abs(defaults.double(forKey: "nano6DebugVoiceLevel"))
        }
        // `-nano6DebugVoiceRecordSeconds <n>`: record n seconds, keep it, open the list;
        // with `-nano6DebugVoicePlayFirst YES`, then play the newest memo.
        let seconds = defaults.integer(forKey: "nano6DebugVoiceRecordSeconds")
        if seconds > 0, !store.voiceMemo.isRecording {
            store.voiceMemoRecordButton()
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                store.voiceMemoStop()
                store.push(.voiceMemoList)
                if defaults.bool(forKey: "nano6DebugVoicePlayFirst"), let first = store.voiceMemo.memos.first {
                    try? await Task.sleep(for: .milliseconds(500))
                    store.toggleVoiceMemoPlayback(id: first.id)
                }
            }
        }
    }
    #endif
}

/// n6_1426–1429, darkened by n6_1425 while pressed.
private struct RoundButton: View {
    enum Sign: Int { case pause = 1426, record, stop, list }
    let sign: Sign
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { NanoImage("n6_\(sign.rawValue)").frame(width: 62, height: 62) }
            .buttonStyle(Look())
            .nanoTarget(label, press: action)
            .accessibilityLabel(Text(label))
    }

    private struct Look: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .overlay { if configuration.isPressed { NanoImage("n6_1425").frame(width: 62, height: 62) } }
                .contentShape(.circle)
        }
    }
}

/// The recordings (figure p.46).
struct VoiceMemoListView: View {
    let store: PlayerOSStore
    @State private var isEditing = false
    @State private var armed: String?
    @State private var asking: String?

    var body: some View {
        let zh = store.settings.language == .zhTW
        let memos = store.voiceMemo.memos
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "語音備忘錄" : "Voice Memos")
            if memos.isEmpty {
                Nano6Empty(sign: "n6_0991", title: zh ? "無語音備忘錄" : "No Memos",
                           detail: zh ? "此 iPod 上未包含語音備忘錄。" : "This iPod does not contain any voice memos.")
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        bar(zh)
                        ForEach(memos) { memo in row(memo, zh) }
                    }
                }
                .nanoListClearance()
            }
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
        .overlay {
            if let id = asking {
                // 0x0dad0ae0, 0x0dad0ae1
                Nano6Alert(title: zh ? "您要刪除此語音備忘錄？" : "Delete this voice memo?",
                           message: zh ? "這樣將會從 iPod 上永久移除此語音備忘錄。" : "This will permanently remove it from the iPod.") {
                    Nano6Button(title: zh ? "取消" : "Cancel", look: .alert, width: 97) { (asking, armed) = (nil, nil) }
                    Nano6Button(title: zh ? "刪除" : "Delete", look: .alert, width: 97, allowsPress: false) {
                        store.deleteVoiceMemo(id: id)
                        (asking, armed) = (nil, nil)
                        if store.voiceMemo.memos.isEmpty { isEditing = false }
                    }
                }
                .nanoSheetLayer()
            }
        }
    }

    private func bar(_ zh: Bool) -> some View {
        Nano6ButtonBar {
            Nano6Button(title: isEditing ? (zh ? "完成" : "Done") : (zh ? "編輯" : "Edit"), look: isEditing ? .barBlue : .bar, width: 82) {
                isEditing.toggle()
                armed = nil
            }
            Spacer().frame(width: 95)
            Button { _ = store.pop() } label: { NanoImage("n6_1432").frame(width: 38, height: 36).contentShape(.rect) }
                .buttonStyle(NanoPlainStyle())
                .nanoTarget(zh ? "錄音" : "Record") { _ = store.pop() }
                .accessibilityLabel(Text(zh ? "錄音" : "Record"))
        }
    }

    /// The hour, then the day; a label of its own comes first.
    @ViewBuilder private func row(_ memo: VoiceMemoRecord, _ zh: Bool) -> some View {
        let time = text(memo.date, "jmm", zh), day = text(memo.date, "short", zh)
        let hasLabel = memo.tag != .memo
        let title = hasLabel ? memo.tag.title(store.settings.language) : time
        let detail = hasLabel ? "\(day) \(time)" : day
        if isEditing {
            Nano6EditRow(title: title, subtitle: detail, isArmed: armed == memo.id, showsGrip: false, zh: zh) {
                armed = armed == memo.id ? nil : memo.id
            } delete: {
                asking = memo.id
            }
        } else {
            NanoListRow(title: title, subtitle: detail, isActive: store.voiceMemo.playingMemoID == memo.id) { store.push(.voiceMemo(memo.id)) }
        }
    }
}

/// One recording: play it, give it a label.
struct VoiceMemoPage: View {
    let store: PlayerOSStore
    let id: String

    var body: some View {
        let zh = store.settings.language == .zhTW
        let memo = store.voiceMemo.memos.first { $0.id == id }
        let playing = store.voiceMemo.playingMemoID == id
        Nano6ListPage(store: store, title: zh ? "語音備忘錄" : "Voice Memo") {
            if let memo {
                NanoListRow(title: text(memo.date, "jmm", zh), subtitle: "\(text(memo.date, "short", zh))  \(VoiceMemoNaming.duration(memo.duration))",
                            isActive: playing, showsChevron: false) { store.toggleVoiceMemoPlayback(id: id) }
                    .overlay(alignment: .trailing) {
                        NanoImage(playing ? "n6_1300" : "n6_1299").frame(width: 27, height: 27).padding(.trailing, 12).allowsHitTesting(false)
                    }
                NanoListRow(title: zh ? "標籤" : "Label", subtitle: memo.tag.title(store.settings.language)) { store.push(.voiceMemoLabel(id)) }
            }
        }
    }
}

struct VoiceMemoLabelView: View {
    let store: PlayerOSStore
    let id: String

    var body: some View {
        let tag = store.voiceMemo.memos.first { $0.id == id }?.tag
        Nano6ListPage(store: store, title: store.settings.language == .zhTW ? "標籤" : "Label") {
            ForEach(VoiceMemoTag.nano6, id: \.self) { option in
                SettingsCheckRow(title: option.title(store.settings.language), selected: option == tag) {
                    store.setVoiceMemoLabel(id: id, option)
                    _ = store.pop()
                }
            }
        }
    }
}
