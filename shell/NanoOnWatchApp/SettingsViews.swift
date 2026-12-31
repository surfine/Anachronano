import NanoOnWatchCore
import SwiftUI
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

public struct SettingsRootView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "設定" : "Settings")
            ScrollView {
                VStack(spacing: 0) {
                    NanoListRow(title: zh ? "一般" : "General") { store.push(.settingsGeneral) }
                    NanoListRow(title: zh ? "音樂" : "Music") { store.push(.settingsMusic) }
                    NanoListRow(title: zh ? "廣播" : "Radio") { store.push(.settingsRadio) }
                    NanoListRow(title: zh ? "照片" : "Photos") { store.push(.settingsPhotos) }
                    NanoListRow(title: zh ? "運動" : "Fitness") { store.push(.settingsFitness) }
                    NanoListRow(title: zh ? "重置選單" : "Reset Menu") { store.push(.settingsReset) }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsGeneralView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "一般" : "General")
            ScrollView {
                VStack(spacing: 0) {
                    NanoListRow(title: zh ? "關於本機" : "About") { store.push(.settingsAbout) }
                    NanoListRow(
                        title: zh ? "亮度" : "Brightness",
                        subtitle: "\(Int((store.settings.brightness * 100).rounded()))%"
                    ) { store.push(.settingsBrightness) }
                    NanoListRow(title: zh ? "桌面背景" : "Wallpaper", subtitle: store.settings.wallpaper.displayName) { store.push(.settingsWallpaper) }
                    NanoListRow(title: zh ? "主畫面螢幕" : "Home Screen") { store.push(.settingsHomeScreen) }
                    NanoListRow(title: zh ? "日期與時間" : "Date & Time") { store.push(.settingsDateTime) }
                    NanoListRow(title: zh ? "輔助使用" : "Accessibility") { store.push(.settingsAccessibility) }
                    NanoListRow(
                        title: zh ? "背光燈" : "Backlight",
                        subtitle: store.settings.backlight.title(store.settings.language)
                    ) { store.push(.settingsBacklight) }
                    NanoListRow(
                        title: zh ? "密碼鎖定" : "Passcode Lock",
                        subtitle: store.passcode == nil ? (zh ? "關閉" : "Off") : (zh ? "開啟" : "On")
                    ) { store.push(.settingsPasscode) }
                    NanoListRow(
                        title: zh ? "語言" : "Language",
                        subtitle: store.settings.language.displayName
                    ) { store.push(.settingsLanguage) }
                    // 換外觀：使用者要求的擴充（非韌體）。The iPhone changes with the watch.
                    NanoListRow(title: zh ? "外觀" : "Appearance", subtitle: FaceSwitch.shared.face.name) {
                        store.push(.settingsFace)
                    }
                    #if os(watchOS)
                    // Watch-only setting (self-authored; the nano has a single 1:1 screen).
                    // A tap switches between filling the watch screen and the original 1:1.
                    NanoListRow(
                        title: zh ? "顯示模式" : "Display",
                        subtitle: store.settings.displayMode == .fill
                            ? (zh ? "填滿" : "Fill")
                            : (zh ? "原比例 1:1" : "Original 1:1")
                    ) {
                        store.settings.displayMode = store.settings.displayMode == .fill ? .square : .fill
                    }
                    #endif
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

/// 外觀（使用者要求的擴充，非韌體）: nano 6 or ClioPod.
struct SettingsFaceView: View {
    let store: PlayerOSStore

    var body: some View {
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: store.settings.language == .zhTW ? "外觀" : "Appearance")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(AppFace.choices, id: \.self) { face in
                        SettingsCheckRow(title: face.name, selected: FaceSwitch.shared.face == face) {
                            FaceSwitch.shared.change(to: face)
                        }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsAboutView: View {
    @Bindable var store: PlayerOSStore

    /// The volume the app's library lives on, as FileManager reports it.
    static var volume: (capacity: String, available: String) {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        let total = (attrs?[.systemSize] as? NSNumber)?.int64Value ?? 0
        let free = (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        func f(_ bytes: Int64) -> String {
            bytes > 0 ? ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) : "—"
        }
        return (f(total), f(free))
    }

    private static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "—"
        guard let build = info?["CFBundleVersion"] as? String, !build.isEmpty else { return short }
        return "\(short) (\(build))"
    }

    public var body: some View {
        let zh = store.settings.language == .zhTW
        let podcasts = store.catalog.library.tracks.filter { $0.mediaKind == .podcast && $0.isPlayable }.count
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "關於本機" : "About")
            ScrollView {
                VStack(spacing: 0) {
                    InfoRow(label: zh ? "名稱" : "Name", value: NanoDevice.current().name)
                    // 使用者要求的擴充（非韌體）：連按五下換外觀。
                    InfoRow(label: zh ? "版本" : "Version", value: Self.version)
                        .contentShape(.rect)
                        .onTapGesture { FaceSwitch.shared.versionTapped() }
                    InfoRow(label: zh ? "機型" : "Model", value: NanoDevice.current().model)
                    InfoRow(label: zh ? "歌曲" : "Songs", value: "\(store.catalog.songs.filter(\.isPlayable).count)")
                    // User guide: About shows capacity, space available and the number of
                    // songs, photos and podcasts. Real numbers from the watch's volume
                    // and synced media.
                    InfoRow(label: zh ? "照片" : "Photos", value: "\(store.photoLibrary.photos.count)")
                    InfoRow(label: zh ? "Podcast" : "Podcasts", value: "\(podcasts)")
                    InfoRow(label: zh ? "容量" : "Capacity", value: Self.volume.capacity)
                    InfoRow(label: zh ? "可用空間" : "Available", value: Self.volume.available)
                    NanoListRow(title: zh ? "版權資訊" : "Legal") { store.push(.settingsLegal) }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

/// `TCSettings_Legal`. The text is the firmware's own 0x790068–0x793128 legal block,
/// extracted from osos_strings.txt into Resources/NanoAssets/legal.txt.
public struct SettingsLegalView: View {
    @Bindable var store: PlayerOSStore

    private static let text: String = {
        #if APP_STORE_BUILD
        // The App Store copy ships no firmware text; it states its own position instead.
        return """
        Anachronano is an independent project and is not affiliated with, endorsed by or sponsored by Apple.

        iPod, iPod nano, iPhone and iOS are trademarks of Apple Inc.

        Anachronano ships no Apple firmware, boot ROM or disk image. Firmware is copied into the app only by the user, from hardware the user owns.
        """
        #else
        if let url = Bundle.main.url(
            forResource: "legal", withExtension: "txt"
        ), let loaded = try? String(contentsOf: url, encoding: .utf8) {
            return loaded
        }
        return "Legal information is unavailable."
        #endif
    }()

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "版權資訊" : "Legal")
            ScrollView {
                Text(Self.text)
                    .font(.nano(8))
                    .foregroundStyle(.black.opacity(0.8))
                    .lineSpacing(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            }
            .nanoListClearance(horizontalPadding: 8)
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsMusicView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "音樂" : "Music")
            ScrollView {
                VStack(spacing: 0) {
                    NanoToggleRow(
                        title: zh ? "晃動來隨機播放" : "Shake to Shuffle",
                        isOn: $store.settings.shakeToShuffle
                    )
                    NanoToggleRow(
                        title: zh ? "音量平衡" : "Sound Check",
                        isOn: $store.settings.soundCheck
                    )
                    NanoListRow(
                        title: zh ? "睡眠∕喚醒按鈕" : "Sleep/Wake Button",
                        subtitle: store.settings.sleepWakeAction.title(store.settings.language)
                    ) { store.push(.settingsSleepWake) }
                    NanoListRow(
                        title: "EQ",
                        subtitle: store.settings.eqPreset.title
                    ) { store.push(.settingsEQ) }
                    NanoListRow(
                        title: zh ? "音量限制" : "Volume Limit",
                        subtitle: volumeLimitSubtitle(zh: zh)
                    ) { store.push(.settingsVolumeLimit) }
                    NanoToggleRow(
                        title: zh ? "音訊交互混音" : "Audio Crossfade",
                        isOn: $store.settings.crossfade
                    )
                    NanoToggleRow(
                        title: zh ? "群組合輯" : "Group Compilations",
                        isOn: $store.settings.groupCompilations
                    )
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }

    private func volumeLimitSubtitle(zh: Bool) -> String {
        let percent = Int((store.settings.volumeLimit * 100).rounded())
        if store.volumeLimitPasscode != nil {
            return "\(percent)%" + (zh ? "（已鎖定）" : " (Locked)")
        }
        return percent >= 100 ? (zh ? "關閉" : "Off") : "\(percent)%"
    }
}

public struct SettingsBrightnessView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        Nano6StripedPage(store: store, title: store.settings.language == .zhTW ? "亮度" : "Brightness") {
            Nano6Card {
                HStack(spacing: 4) {
                    NanoImage("n6_1415").frame(width: 24, height: 24)
                    Nano6Slider(value: $store.settings.brightness, range: 0.1...1.0, width: 158)
                    NanoImage("n6_1416").frame(width: 24, height: 24)
                }
            }
            .padding(.top, 36)
            .nanoDial { store.settings.brightness = min(1, max(0.1, store.settings.brightness + Double($0) * 0.05)) }
            .nanoPress { _ = store.pop() }
            .accessibilityElement()
            .accessibilityLabel(Text(store.settings.language == .zhTW ? "亮度" : "Brightness"))
            .accessibilityValue(Text("\(Int((store.settings.brightness * 100).rounded()))%"))
            .accessibilityAdjustableAction {
                store.settings.brightness = min(1, max(0.1, store.settings.brightness + ($0 == .increment ? 0.05 : -0.05)))
            }
        }
    }
}

public struct SettingsBacklightView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "背光燈" : "Backlight")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(BacklightTimer.allCases, id: \.self) { option in
                        SettingsCheckRow(
                            title: option.title(store.settings.language),
                            selected: store.settings.backlight == option
                        ) { store.settings.backlight = option }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsLanguageView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "語言" : "Language")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(PlayerLanguage.allCases, id: \.self) { language in
                        SettingsCheckRow(
                            title: language.displayName,
                            selected: store.settings.language == language
                        ) { store.settings.language = language }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsEQView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: "EQ")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(EQPreset.allCases, id: \.self) { preset in
                        SettingsCheckRow(
                            title: preset.title,
                            selected: store.settings.eqPreset == preset
                        ) { store.settings.eqPreset = preset }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsSleepWakeView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "睡眠∕喚醒按鈕" : "Sleep/Wake Button")
            ScrollView {
                VStack(spacing: 0) {
                    SectionHeaderRow(title: zh ? "按兩下來：" : "Double-click for:")
                    ForEach(SleepWakeAction.allCases, id: \.self) { action in
                        SettingsCheckRow(
                            title: action.title(store.settings.language),
                            selected: store.settings.sleepWakeAction == action
                        ) { store.settings.sleepWakeAction = action }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsVolumeLimitView: View {
    @Bindable var store: PlayerOSStore

    /// User guide p.23: a card with the slider, a card that locks it.
    public var body: some View {
        let zh = store.settings.language == .zhTW
        let locked = store.volumeLimitPasscode != nil && !store.volumeLimitUnlocked
        let title = zh ? "音量限制" : "Volume Limit"
        Nano6StripedPage(store: store, title: title) {
            Nano6Card {
                HStack(spacing: 4) {
                    NanoImage("n6_1412").frame(width: 20, height: 20)
                    Nano6Slider(value: Binding(get: { store.settings.volumeLimit }, set: { store.setVolumeLimit(max(0.05, $0)) }),
                                range: 0...1)
                    NanoImage("n6_1413").frame(width: 24, height: 20)
                }
            }
            .disabled(locked)
            .opacity(locked ? 0.45 : 1)
            .padding(.top, 36)
            .nanoDial(!locked) { store.setVolumeLimit(max(0.05, store.settings.volumeLimit + Double($0) * 0.05)) }
            .nanoPress { _ = store.pop() }
            .accessibilityElement()
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text("\(Int((store.settings.volumeLimit * 100).rounded()))%"))
            .accessibilityAdjustableAction {
                if !locked { store.setVolumeLimit(max(0.05, store.settings.volumeLimit + ($0 == .increment ? 0.05 : -0.05))) }
            }
            if store.volumeLimitPasscode == nil || locked {
                let label = locked ? (zh ? "解鎖音量限制" : "Unlock Volume Limit") : (zh ? "鎖定音量限制" : "Lock Volume Limit")
                Button { store.beginVolumeLimitPasscode(lock: !locked) } label: {
                    Nano6Card { Text(label).font(.nanoBold(18)).foregroundStyle(.black).minimumScaleFactor(0.7).lineLimit(1) }
                        .contentShape(.rect)
                }
                .buttonStyle(NanoPlainStyle())
                .nanoTarget(label) { store.beginVolumeLimitPasscode(lock: !locked) }
                .padding(.top, 20)
            }
        }
    }
}

public struct SettingsResetView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "重置設定" : "Reset Settings")
            ScrollView {
                VStack(spacing: 0) {
                    NanoListRow(title: zh ? "重置" : "Reset") { store.push(.settingsResetLanguage) }
                    NanoListRow(title: zh ? "取消" : "Cancel") { _ = store.pop() }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsResetLanguageView: View {
    @Bindable var store: PlayerOSStore
    @State private var selected: PlayerLanguage?

    public var body: some View {
        let zh = (selected ?? store.settings.language) == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "語言" : "Language")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(PlayerLanguage.allCases, id: \.self) { language in
                        SettingsCheckRow(
                            title: language.displayName,
                            selected: (selected ?? store.settings.language) == language
                        ) { selected = language }
                    }
                    NanoListRow(title: zh ? "完成" : "Done", allowsPress: false) {
                        store.performReset(language: selected ?? store.settings.language)
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsPhotosView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "照片" : "Photos")
            ScrollView {
                VStack(spacing: 0) {
                    NanoListRow(
                        title: zh ? "每張幻燈片的時間" : "Time per Slide",
                        subtitle: store.settings.photoDuration.title(store.settings.language)
                    ) { store.settings.photoDuration = next(store.settings.photoDuration) }
                    NanoListRow(
                        title: zh ? "過場效果" : "Transitions",
                        subtitle: store.settings.photoTransition.title(store.settings.language)
                    ) { store.settings.photoTransition = next(store.settings.photoTransition) }
                    NanoToggleRow(
                        title: zh ? "重複" : "Repeat",
                        isOn: $store.settings.photoRepeat
                    )
                    NanoToggleRow(
                        title: zh ? "隨機顯示照片" : "Shuffle Photos",
                        isOn: $store.settings.photoShuffle
                    )
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }

    private func next<T: CaseIterable & Equatable>(_ value: T) -> T {
        let all = Array(T.allCases)
        guard let idx = all.firstIndex(of: value) else { return value }
        return all[(idx + 1) % all.count]
    }
}

public struct SettingsFitnessView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "運動" : "Fitness")
            ScrollView {
                VStack(spacing: 0) {
                    NanoListRow(
                        title: "PowerSong",
                        subtitle: powerSongTitle(zh)
                    ) { store.push(.settingsPowerSong) }
                    NanoListRow(
                        title: zh ? "體重" : "Weight",
                        subtitle: "\(Int(store.settings.weightKg.rounded())) kg"
                    ) { store.push(.settingsWeight) }
                    NanoListRow(
                        title: zh ? "重置校正" : "Reset Calibration",
                        subtitle: "Apple Watch"
                    ) { store.push(.settingsCalibrationReset) }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }

    private func powerSongTitle(_ zh: Bool) -> String {
        guard let id = store.settings.powerSongID,
              let track = store.catalog.track(id: id)
        else { return zh ? "無" : "None" }
        return track.displayTitle(store.settings.language)
    }
}


public struct SettingsPowerSongView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: "PowerSong")
            ScrollView {
                VStack(spacing: 0) {
                    SettingsCheckRow(title: zh ? "無" : "None", selected: store.settings.powerSongID == nil) {
                        store.settings.powerSongID = nil
                    }
                    ForEach(store.catalog.songs.filter(\.isPlayable)) { track in
                        SettingsCheckRow(
                            title: track.displayTitle(store.settings.language),
                            selected: store.settings.powerSongID == track.id
                        ) { store.settings.powerSongID = track.id }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsWeightView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        Nano6StripedPage(store: store, title: zh ? "體重" : "Weight") {
            Text("\(Int(store.settings.weightKg.rounded())) kg")
                .font(.nanoBold(28)).foregroundStyle(Nano6Color.heading)
                .padding(.vertical, 12)
            Nano6Card { Nano6Slider(value: $store.settings.weightKg, range: 30...150, width: 200) }
                .nanoDial { store.settings.weightKg = min(150, max(30, store.settings.weightKg + Double($0))) }
                .accessibilityElement()
                .accessibilityLabel(Text(zh ? "體重" : "Weight"))
                .accessibilityValue(Text("\(Int(store.settings.weightKg.rounded())) kg"))
                .accessibilityAdjustableAction { store.settings.weightKg += $0 == .increment ? 1 : -1 }
            Nano6Button(title: zh ? "完成" : "Done", look: .green, width: 113) { _ = store.pop() }
                .padding(.top, 14)
        }
    }
}

/// Settings › Fitness › Reset Calibration. Apple Watch keeps its own stride
/// calibration (GPS during outdoor walks and runs), and only the Watch app on the
/// iPhone can reset it; there is no API for apps. So this screen says where to do it
/// instead of resetting something the watch does not use.
public struct SettingsCalibrationResetView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "重置校正" : "Reset Calibration")
            ScrollView {
                VStack(spacing: 0) {
                    Text(zh ? "Apple Watch 會在戶外步行或跑步時用 GPS 自動校正步幅。若要重新開始，請在 iPhone 的 Watch App 打開「隱私權」，點一下「重置體能校正資料」。"
                            : "Apple Watch calibrates your stride with GPS during outdoor walks and runs. To start over, open the Watch app on iPhone, tap Privacy, then Reset Fitness Calibration Data.")
                        .font(.nano(15))
                        .foregroundStyle(Nano6Color.heading)
                        .multilineTextAlignment(.center)
                        .frame(width: 216)
                        .padding(.vertical, 14)
                    NanoListRow(title: zh ? "完成" : "Done") { _ = store.pop() }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsDateTimeView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "日期與時間" : "Date & Time")
            ScrollView {
                VStack(spacing: 0) {
                    NanoToggleRow(
                        title: zh ? "24 小時制" : "24-Hour Time",
                        isOn: $store.settings.is24HourTime
                    )
                    NanoToggleRow(
                        title: zh ? "喚醒時顯示時間" : "Time on Wake",
                        isOn: $store.settings.wakeToClock
                    )
                    NanoListRow(title: zh ? "時鐘表面" : "Clock Face", subtitle: store.settings.clockFace.displayName) {
                        store.push(.settingsClockFace)
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsHomeScreenView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "主畫面螢幕" : "Home Screen")
            ScrollView {
                VStack(spacing: 0) {
                    NanoToggleRow(
                        title: zh ? "小圖像" : "Small Icons",
                        isOn: Binding(
                            get: { store.springBoard.useSmallIcons },
                            set: { store.setUseSmallIcons($0) }
                        )
                    )
                    ForEach(PlayerAppID.optionalIcons) { app in
                        NanoToggleRow(
                            title: store.appTitle(app),
                            isOn: Binding(
                                get: { store.springBoard.icons.contains(app) },
                                set: { store.setHomeIconEnabled(app, enabled: $0) }
                            )
                        )
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsAccessibilityView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "輔助使用" : "Accessibility")
            ScrollView {
                VStack(spacing: 0) {
                    NanoToggleRow(title: zh ? "黑底白字" : "White on Black", isOn: $store.settings.whiteOnBlack)
                    NanoToggleRow(title: zh ? "單聲道音訊" : "Mono Audio", isOn: $store.settings.monoAudio)
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsRadioView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "廣播" : "Radio")
            ScrollView {
                VStack(spacing: 0) {
                    NanoToggleRow(
                        title: zh ? "即時暫停" : "Live Pause",
                        isOn: Binding(
                            get: { store.settings.radioLivePause },
                            set: {
                                store.settings.radioLivePause = $0
                                store.radio.livePauseEnabled = $0
                            }
                        )
                    )
                    NanoListRow(title: zh ? "廣播區域" : "Radio Region", subtitle: store.settings.radioRegion.rawValue) {
                        let all = RadioRegion.allCases
                        if let idx = all.firstIndex(of: store.settings.radioRegion) {
                            let next = all[(idx + 1) % all.count]
                            store.settings.radioRegion = next
                            store.radio.region = next
                            store.radio.tune(to: store.radio.frequencyMHz)
                        }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsClockFacePickerView: View {
    @Bindable var store: PlayerOSStore
    private let columns = [
        GridItem(.fixed(68), spacing: 8),
        GridItem(.fixed(68), spacing: 8),
        GridItem(.fixed(68), spacing: 8),
    ]

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "錶盤" : "Watch Faces")
            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(ClockFaceID.allCases) { face in
                        Button {
                            store.settings.clockFace = face
                        } label: {
                            NanoImage(face.previewAsset)
                                .frame(width: 66, height: 66)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    if store.settings.clockFace == face {
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Nano6Color.blue, lineWidth: 3)
                                    }
                                }
                        }
                        .buttonStyle(NanoPlainStyle())
                        .nanoTarget(face.displayName) { store.settings.clockFace = face }
                        .accessibilityLabel(Text(face.displayName))
                        .accessibilityAddTraits(store.settings.clockFace == face ? .isSelected : [])
                    }
                }
                .padding(8)
            }
            // The 66-wide thumbnails start 11 in from the edge.
            .nanoListClearance(horizontalPadding: 10)
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

public struct SettingsWallpaperPickerView: View {
    @Bindable var store: PlayerOSStore
    private let columns = [
        GridItem(.fixed(68), spacing: 8),
        GridItem(.fixed(68), spacing: 8),
        GridItem(.fixed(68), spacing: 8),
    ]

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "背景圖片" : "Wallpaper")
            ScrollView {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(WallpaperID.allCases) { wp in
                        Button {
                            store.settings.wallpaper = wp
                        } label: {
                            NanoImage(wp.fullAsset, contentMode: .fill)
                                .frame(width: 66, height: 66)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    if store.settings.wallpaper == wp {
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Nano6Color.blue, lineWidth: 3)
                                    }
                                }
                        }
                        .buttonStyle(NanoPlainStyle())
                        .accessibilityLabel(Text(wp.displayName))
                        .accessibilityAddTraits(store.settings.wallpaper == wp ? .isSelected : [])
                    }
                }
                .padding(8)
            }
            // The 66-wide thumbnails start 11 in from the edge.
            .nanoListClearance(horizontalPadding: 10)
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}

/// `TSettingsPasscodeLockMenuCntlr`: Passcode Lock / Require Passcode / Change Passcode /
/// Turn Passcode Off. Every entry opens the shared 4-digit entry screen.
public struct SettingsPasscodeView: View {
    @Bindable var store: PlayerOSStore

    public var body: some View {
        let zh = store.settings.language == .zhTW
        VStack(spacing: 0) {
            NanoStatusBar(store: store, titleOverride: zh ? "密碼鎖定" : "Passcode Lock")
            ScrollView {
                VStack(spacing: 0) {
                    if store.passcode == nil {
                        NanoListRow(
                            title: zh ? "需要密碼" : "Require Passcode",
                            subtitle: zh ? "關閉" : "Off"
                        ) {
                            store.beginPasscode(.set)
                        }
                    } else {
                        // The original chose when the passcode is needed; the store has
                        // no field for that, so this row is plain text, not a control.
                        InfoRow(
                            label: zh ? "需要密碼" : "Require Passcode",
                            value: zh ? "開啟" : "On"
                        )
                        NanoListRow(title: zh ? "更改密碼" : "Change Passcode") {
                            store.beginPasscode(.change)
                        }
                        NanoListRow(title: zh ? "關閉密碼" : "Turn Passcode Off") {
                            store.beginPasscode(.turnOff)
                        }
                    }
                }
            }
            .nanoListClearance()
        }
        .nanoScreenFrame(alignment: .top)
        .background(Color.white)
    }
}
