import NanoOnWatchCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// Settings: no group boxes or separators. Item names are white, current values
/// are glow; switches are the system Liquid Glass switch tinted ice blue. The
/// light is mist on every settings page.
struct ClioSettingsView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.clioSlot) private var slot
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @AppStorage(ClioShakeToShuffle.key) private var shakes = false
    #endif

    /// The rows Settings has, kept in one list and filtered by platform
    /// rather than rewritten: the phone keeps them all, the Mac shows the six
    /// rows of its ⌘, window, the TV the four rows of the design.
    private enum SettingsRow: CaseIterable {
        case podcastSpeed, lyricsOnline, quickplayOnHome, arrangeHome, pageChanges
        case shakeToShuffle, otherDevices, fitness, actionButton, importFiles, language, about

        var onThisPlatform: Bool {
            switch self {
            case .podcastSpeed, .lyricsOnline, .language, .about:
                true
            case .quickplayOnHome, .importFiles:
                #if os(tvOS)
                false
                #else
                true
                #endif
            case .arrangeHome, .pageChanges, .shakeToShuffle, .otherDevices, .fitness, .actionButton:
                #if os(iOS)
                true
                #else
                false
                #endif
            }
        }
    }

    var body: some View {
        ClioSettingsScaffold(title: String(localized: "settings"),
                             matchedID: "clio-word-settings", wide: true) {
          // iPad: listening on the left, the rest on the right.
          ClioPageColumns(turnsLines: true) {
            if SettingsRow.podcastSpeed.onThisPlatform {
            ClioSettingsRow(title: String(localized: "Podcast speed"),
                            trailing: podcastSpeedLabel,
                            focusID: "set:podcast-speed") {
                open("podcast-speed")
            }
            .clioLitRow(isLit("podcast-speed"))
            }
            if SettingsRow.lyricsOnline.onThisPlatform {
            #if !CLIO_NO_ONLINE_LYRICS
            ClioSettingsRow(title: String(localized: "Find lyrics online"),
                            subtitle: String(localized: "Sends the song's title, artist and length to LRCLIB, an open lyrics database, and may look the title up in Apple's catalog."),
                            toggle: Binding(get: { ClioLyricsStore.shared.online },
                                            set: { ClioLyricsStore.shared.online = $0 }),
                            focusID: "set:lyrics")
            #endif
            }
            #if !PUBLIC_EDITION
            if SettingsRow.quickplayOnHome.onThisPlatform {
            ClioSettingsRow(title: String(localized: "QuickPlay on Home"),
                            subtitle: String(localized: "Recent, pinned, Ice and Moments under the Home words. On Home, swipe the row down to fold it to one line."),
                            toggle: Binding(get: { ClioQuickplay.shared.onHome },
                                            set: { ClioQuickplay.shared.onHome = $0 }),
                            focusID: "set:quickplay")
            }
            #endif
            if SettingsRow.arrangeHome.onThisPlatform {
            ClioSettingsRow(title: String(localized: "Arrange Home"),
                            trailing: ClioHomeOrder.shared.arrangement.isDefault ? String(localized: "You can also hold a word on Home") : String(localized: "Your own order"),
                            focusID: "set:arrange") {
                runtime.route = .home
                ClioHomeOrder.shared.isArranging = true
            }
            }
            if SettingsRow.pageChanges.onThisPlatform, slot == nil {
                ClioSettingsRow(title: String(localized: "Page changes"),
                                trailing: ClioPageChange.shared.style.name,
                                focusID: "set:page-changes") { open("page-change") }
            }
            #if os(iOS)
            if SettingsRow.shakeToShuffle.onThisPlatform {
            ClioSettingsRow(title: String(localized: "Shake to shuffle"),
                            subtitle: String(localized: "Shake iPhone while ClioPod is open for another song. It rests during workouts."),
                            toggle: $shakes,
                            focusID: "set:shake")
            }
            #endif
            #if !PUBLIC_EDITION
            if SettingsRow.otherDevices.onThisPlatform {
            ClioSettingsRow(title: String(localized: "Continue on your other devices"),
                            subtitle: String(localized: "Your iCloud keeps where each iPhone, iPad and Apple Watch stopped, and your stars. QuickPlay offers the place on the others; each one still plays on its own."),
                            toggle: Binding(get: { ClioPlaceShelf.shared.isOn },
                                            set: { ClioPlaceShelf.shared.setOn($0); StarStore.shared.meetCloud() }),
                            focusID: "set:devices")
            }
            #endif
          } secondary: {
            if SettingsRow.fitness.onThisPlatform {
            ClioSettingsRow(title: String(localized: "Fitness"),
                            trailing: String(localized: "Save workouts to Health"),
                            focusID: "set:fitness") {
                open("fitness")
            }
            .clioLitRow(isLit("fitness"))
            }
            if SettingsRow.actionButton.onThisPlatform {
            ClioSettingsRow(title: String(localized: "Action Button"),
                            trailing: String(localized: "AirPods noise control & playback"),
                            focusID: "set:shortcut") {
                open("shortcut")
            }
            .clioLitRow(isLit("shortcut"))
            }
            if SettingsRow.importFiles.onThisPlatform {
            ClioSettingsRow(title: String(localized: "Import files"),
                            trailing: String(localized: "Songs, videos, photos, audiobooks and OPML"),
                            focusID: "set:import") {
                runtime.front.picksFiles = true
            }
            }
            if SettingsRow.language.onThisPlatform {
            ClioSettingsRow(title: String(localized: "Language"),
                            trailing: languageSubtitle,
                            focusID: "set:language") {
                open("language")
            }
            .clioLitRow(isLit("language"))
            }
            #if SELF_EDITION
            ClioSettingsRow(title: FaceText.appearance, trailing: FaceSwitch.shared.face.name) { open("face") }
                .clioLitRow(isLit("face"))
            #endif
            if SettingsRow.about.onThisPlatform {
            ClioSettingsRow(title: String(localized: "About ClioPod"),
                            trailing: String(format: String(localized: "Version %@"), Self.version),
                            focusID: "set:about") {
                open("about")
            }
            .clioLitRow(isLit("about"))
            }
          }
            if let message = runtime.lastMessage {
                Text(message)
                    .font(ClioType.note13())
                    .clioOnLight(.glow)
                    .padding(.top, 12)
            }
        }
    }

    /// The page beside the list until another row is picked.
    static let firstPage = "podcast-speed"

    private func isLit(_ page: String) -> Bool {
        slot != nil && (runtime.settingsPath.first ?? Self.firstPage) == page
    }

    private func open(_ page: String) {
        withAnimation(ClioMotion.animation(reduceMotion: reduceMotion, duration: 0.30)) {
            runtime.settingsPath = [page]
        }
        if let slot { runtime.spread.reveal(slot.depth + 1, reduceMotion: reduceMotion) }
    }

    private var podcastSpeedLabel: String {
        ClioSpeedLabel.label(runtime.playback.podcast.rate)
    }

    private var languageSubtitle: String {
        switch ClioAppText.selectedLanguage {
        case "zh-Hant": "繁體中文"
        case "zh-Hans": "简体中文"
        case "en": "English"
        default: String(localized: "Automatic")
        }
    }

    /// The developer's own shortcut in iCloud. It switches AirPods noise control
    /// and runs in Shortcuts; ClioPod only opens the link.
    static let noiseControlShortcut = URL(string: "https://www.icloud.com/shortcuts/227144f7fa3b45d18a27017abb5b8212")!

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }
}

/// The page behind one row of Settings.
struct ClioSettingsPage: View {
    let page: String
    let runtime: ClioRuntime

    var body: some View {
        switch page {
        case "about": ClioAboutView(runtime: runtime)
        case "podcast-speed": ClioPodcastSpeedView(runtime: runtime)
        case "page-change": ClioPageChangeView(runtime: runtime)
        case "fitness": ClioFitnessSettingsView(runtime: runtime)
        #if os(iOS)
        case "shortcut": ClioShortcutGuideView()
        #endif
        case "language": ClioLanguageSettingsView(runtime: runtime)
        #if SELF_EDITION
        case "face": ClioFacePage()
        #endif
        case let detail: ClioAboutDetail(sub: detail)
        }
    }
}

/// Mist light, a big title at the top left, the back glass in the top-left
/// corner and a scrolling column of rows with no cards or separators.
struct ClioSettingsScaffold<Content: View>: View {
    let title: String
    var matchedID: String? = nil
    /// Lets the page spread to two columns on a large iPad.
    var wide = false
    @ViewBuilder var content: () -> Content

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.clioStackNamespace) private var stackNamespace

    var body: some View {
        ZStack {
            ClioLight(palette: ClioLightName.mist.palette, sourceID: ClioLightName.mist.rawValue)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ClioScreenTitle(title: title)
                        .clioMatched(id: matchedID ?? "",
                                     namespace: matchedID == nil ? nil : stackNamespace,
                                     reduceMotion: reduceMotion)
                        .padding(.top, ClioLayout.titleBelowBar)
                    VStack(alignment: .leading, spacing: 0) {
                        // The wide page's columns turn their own lines.
                        ClioLines(turns: !wide) { content() }
                    }
                    .padding(.top, ClioLayout.titleGap)
                }
                .padding(.leading, ClioLayout.leading)
                .padding(.trailing, ClioLayout.leading)
                .padding(.bottom, ClioLayout.contentBottom)
                .clioReadableMeasure(maxWidth: wide ? clioWideMeasure : 720)
            }
            .scrollIndicators(.hidden)
            .clioPageBar(title: title)
        }
    }
}

struct ClioPodcastSpeedView: View {
    @Bindable var runtime: ClioRuntime
    private let speeds: [Double] = [0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        ClioSettingsScaffold(title: String(localized: "Podcast speed")) {
            ForEach(Array(speeds.enumerated()), id: \.element) { index, rate in
                ClioSettingsRow(title: ClioSpeedLabel.label(rate),
                                selected: abs(runtime.playback.podcast.rate - rate) < 0.01,
                                focusID: "podcastspeed:\(index)") {
                    runtime.playback.podcast.setPlaybackRate(rate)
                    runtime.settingsPath = []
                }
            }
        }
    }
}

struct ClioPageChangeView: View {
    let runtime: ClioRuntime

    var body: some View {
        ClioSettingsScaffold(title: String(localized: "Page changes")) {
            ForEach(ClioPageChange.Style.allCases) { style in
                ClioSettingsRow(title: style.name, subtitle: Self.note(style),
                                selected: ClioPageChange.shared.style == style,
                                focusID: "pagechange:\(style.rawValue)") {
                    ClioPageChange.shared.style = style
                    runtime.settingsPath = []
                }
            }
        }
    }

    private static func note(_ style: ClioPageChange.Style) -> String {
        switch style {
        case .turn: String(localized: "The words turn away one by one, and the next page turns in.")
        case .zoom: String(localized: "The word you tap grows into the page's header. Tap the header to go back.")
        }
    }
}

struct ClioFitnessSettingsView: View {
    @Bindable var runtime: ClioRuntime

    var body: some View {
        ClioSettingsScaffold(title: String(localized: "Fitness")) {
            Text(String(localized: "Walks and runs you start in Fitness are saved as workouts in Health, with their time, distance, steps, active energy and heart rate."))
                .font(ClioType.body17())
                .clioOnLight(.secondary)
            Text(String(localized: "ClioPod also reads today's steps and heart rate from Health."))
                .font(ClioType.body17())
                .clioOnLight(.secondary)
                .padding(.top, 12)
            HStack(spacing: 12) {
                ClioFilledButton(title: String(localized: "allow")) {
                    Task { await runtime.fitness.open() }
                }
                Text(accessText)
                    .font(ClioType.secondary15())
                    .clioOnLight(.glow)
            }
            .padding(.top, 16)
        }
    }

    private var accessText: String {
        switch runtime.fitness.access {
        case .ready: String(localized: "Health access is on.")
        case .denied: String(localized: "Health access is off.")
        case .unknown: String(localized: "Not asked yet.")
        }
    }
}

struct ClioAboutView: View {
    let runtime: ClioRuntime

    var body: some View {
        ClioSettingsScaffold(title: String(localized: "About")) {
            ClioSettingsRow(title: String(localized: "Version"),
                            trailing: "\(ClioSettingsView.version) (\(ClioSettingsView.build))")
                #if SELF_EDITION
                .contentShape(.rect)
                .onTapGesture { FaceSwitch.shared.versionTapped() }
                #endif
            #if !PUBLIC_EDITION
            ClioSettingsRow(title: ClioCarol.song.title,
                            subtitle: String(localized: "A Christmas song from ClioPod"),
                            focusID: "about:carol") {
                runtime.playQuickplay(ClioQuickplayItem(content: .music(ClioCarol.entry)))
            }
            #endif
            #if os(iOS)
            #if SELF_EDITION
            Link(destination: ClioLinks.appStore) {
                ClioSettingsRow(title: String(localized: "Get ClioPod on the App Store"), external: true)
            }
            #endif
            Link(destination: ClioLinks.support) {
                ClioSettingsRow(title: String(localized: "Support"), external: true)
            }
            Link(destination: ClioLinks.privacy) {
                ClioSettingsRow(title: String(localized: "Privacy Policy"), external: true)
            }
            #elseif os(macOS)
            ClioSettingsRow(title: String(localized: "Support"), external: true) {
                NSWorkspace.shared.open(ClioLinks.support)
            }
            ClioSettingsRow(title: String(localized: "Privacy Policy"), external: true) {
                NSWorkspace.shared.open(ClioLinks.privacy)
            }
            #else
            // Apple TV has no browser: the two addresses are shown, not opened.
            ClioSettingsRow(title: String(localized: "Support"))
            ClioSettingsRow(title: String(localized: "Privacy Policy"))
            #endif
            ClioSettingsRow(title: String(localized: "Fonts"),
                            trailing: String(localized: "Bundled under the SIL Open Font License 1.1"))
            ClioSettingsRow(title: "Inter Tight", subtitle: "SIL OFL 1.1", focusID: "about:inter") { open("inter") }
            ClioSettingsRow(title: "Sarasa UI TC", subtitle: "SIL OFL 1.1", focusID: "about:sarasa") { open("sarasa") }
            ClioSettingsRow(title: "GenWanMin2 TC", subtitle: "SIL OFL 1.1", focusID: "about:genwan") { open("genwan") }
            ClioSettingsRow(title: "Iansui", subtitle: "SIL OFL 1.1", focusID: "about:iansui") { open("iansui") }
            ClioSettingsRow(title: String(localized: "Privacy"),
                            subtitle: String(localized: "What ClioPod stores and sends"),
                            focusID: "about:privacy") { open("privacy") }
            ClioSettingsRow(title: String(localized: "Colophon"), focusID: "about:colophon") { open("colophon") }
            Text(String(localized: "Made for iPhone, iPad and Apple Watch"))
                .font(ClioType.note13())
                .clioOnLight(.glow)
                .padding(.top, 16)
        }
    }

    private func open(_ detail: String) { runtime.settingsPath = ["about", detail] }
}

struct ClioAboutDetail: View {
    let sub: String

    private var title: String {
        switch sub {
        case "inter", "sarasa", "genwan", "iansui": String(localized: "Font license")
        case "colophon": String(localized: "Colophon")
        default: String(localized: "Privacy")
        }
    }

    private var bodyText: String {
        switch sub {
        case "inter": Self.license("OFL-InterTight")
        case "sarasa": Self.license("OFL-SarasaGothic")
        case "genwan": Self.license("OFL-GenWanMin2TC")
        case "iansui": Self.license("OFL-Iansui")
        default: String(localized: "privacy.body")
        }
    }

    var body: some View {
        ClioSettingsScaffold(title: title) {
            if sub == "colophon" {
                ForEach(ClioColophon.rows) { row in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.label)
                            .font(ClioType.note13())
                            .clioOnLight(.glow)
                        Text(row.value)
                            .font(ClioType.secondary15())
                            .clioOnLight(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 6)
                }
                #if os(iOS)
                Link(destination: ClioColophon.tondal) {
                    ClioSettingsRow(title: "Tondal", subtitle: "tondal.rcex.live", external: true)
                }
                #elseif os(macOS)
                ClioSettingsRow(title: "Tondal", subtitle: "tondal.rcex.live", external: true) {
                    NSWorkspace.shared.open(ClioColophon.tondal)
                }
                #else
                ClioSettingsRow(title: "Tondal", subtitle: "tondal.rcex.live")
                #endif
            } else {
            Text(bodyText)
                .font(ClioType.secondary15())
                .lineSpacing(5)
                .clioOnLight(.secondary)
                #if !os(tvOS)
                .textSelection(.enabled)
                #endif
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private static func license(_ name: String) -> String {
        let url = Bundle.main.url(forResource: name, withExtension: "txt", subdirectory: "Fonts")
            ?? Bundle.main.url(forResource: name, withExtension: "txt", subdirectory: "BookletFonts")
            ?? Bundle.main.url(forResource: name, withExtension: "txt")
        return url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }
}

struct ClioLanguageSettingsView: View {
    @Bindable var runtime: ClioRuntime
    @Environment(\.openURL) private var openURL
    @AppStorage(ClioAppText.appLanguageKey) private var selected = ""

    private let options: [(code: String, label: String)] = [
        ("", String(localized: "Automatic")),
        ("zh-Hant", "繁體中文"),
        ("zh-Hans", "简体中文"),
        ("en", "English"),
    ]

    var body: some View {
        ClioSettingsScaffold(title: String(localized: "Language")) {
            ForEach(Array(options.enumerated()), id: \.element.code) { index, option in
                ClioSettingsRow(title: option.label, selected: selected == option.code,
                                focusID: "language:\(index)") {
                    ClioAppText.applyLanguage(option.code)
                    selected = option.code
                    runtime.toast = String(localized: "Reopen ClioPod to apply the language everywhere.")
                }
            }
            #if os(iOS)
            Text(String(localized: "Some system labels update after you reopen ClioPod. You can also change the app language in iOS Settings."))
                .font(ClioType.note13())
                .clioOnLight(.glow)
                .padding(.top, 16)
                .padding(.bottom, 12)
            ClioFilledButton(title: String(localized: "Open iOS Settings"), systemName: "arrow.up.right") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    openURL(url)
                }
            }
            #else
            Text(String(localized: "Reopen ClioPod to apply the language everywhere."))
                .font(ClioType.note13())
                .clioOnLight(.glow)
                .padding(.top, 16)
            #endif
        }
    }
}
