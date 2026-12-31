#if PUBLIC_EDITION
import NanoOnWatchCore
import SwiftUI
import UIKit

/// The words of the simplified ClioPod pages. They live in the same catalog as the
/// emulator words, so English, Simplified and Traditional Chinese come from one place.
func clioText(_ key: String.LocalizationValue) -> String {
    String(localized: key, table: "SelfEdition")
}

/// Pages of the simplified ClioPod face: one for each app on the iPod nano firmware's
/// Home screen, and the settings of the face itself.
enum ClioPodRoute: Hashable {
    case music, photos, videos, podcasts, subscription(String), fitness, radio, clock, memos, settings
}

/// ClioPod in the App Store build: the home of the app and where the nano body's
/// Replica comes from. Only the apps the nano firmware has are here, on iPhone's own
/// screens; they play, show and count the same engines the replica uses.
struct PublicClioFace: View {
    var body: some View {
        NavigationStack {
            ClioHomeScreen()
                .navigationDestination(for: ClioPodRoute.self) { route in
                    switch route {
                    case .music: ClioMusicScreen()
                    case .photos: ClioPhotosScreen()
                    case .videos: ClioVideosScreen()
                    case .podcasts: ClioPodcastsScreen()
                    case let .subscription(id): ClioPodcastEpisodesScreen(subscriptionID: id)
                    case .fitness: ClioFitnessScreen()
                    case .radio: ClioRadioScreen()
                    case .clock: ClioClockScreen()
                    case .memos: ClioVoiceMemosScreen()
                    case .settings: ClioSettingsScreen()
                    }
                }
        }
        .preferredColorScheme(.dark)
        .accessibilityIdentifier("clio.face")
    }
}

/// The apps of the nano firmware Home screen, in its order.
enum ClioHomeApp: String, CaseIterable, Identifiable {
    case music, videos, fitness, podcasts, photos, radio, clock, memos, settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .music: clioText("Music")
        case .videos: clioText("Videos")
        case .fitness: clioText("Fitness")
        case .podcasts: clioText("Podcasts")
        case .photos: clioText("Photos")
        case .radio: clioText("Radio")
        case .clock: clioText("Clock")
        case .memos: clioText("Voice Memos")
        case .settings: clioText("Settings")
        }
    }

    var symbol: String {
        switch self {
        case .music: "music.note"
        case .videos: "film"
        case .fitness: "figure.walk"
        case .podcasts: "mic"
        case .photos: "photo.on.rectangle"
        case .radio: "dot.radiowaves.left.and.right"
        case .clock: "clock"
        case .memos: "waveform"
        case .settings: "gearshape"
        }
    }

    var tint: Color {
        switch self {
        case .music: .pink
        case .videos: .purple
        case .fitness: .green
        case .podcasts: .indigo
        case .photos: .orange
        case .radio: .teal
        case .clock: .yellow
        case .memos: .red
        case .settings: .gray
        }
    }

    var route: ClioPodRoute {
        switch self {
        case .music: .music
        case .videos: .videos
        case .fitness: .fitness
        case .podcasts: .podcasts
        case .photos: .photos
        case .radio: .radio
        case .clock: .clock
        case .memos: .memos
        case .settings: .settings
        }
    }
}

/// The ClioPod light (night preset) behind the Home page.
struct ClioBackdrop: View {
    var body: some View {
        let stops = ClioLightName.night.stops.compactMap { ClioRGB(hex: $0) }
        LinearGradient(colors: stops.map { Color(red: $0.red, green: $0.green, blue: $0.blue) },
                       startPoint: .top, endPoint: .bottom)
            .overlay { Color.black.opacity(0.22) }
            .ignoresSafeArea()
    }
}

struct ClioHomeScreen: View {
    private let runtime = ClioRuntime.shared
    private let columns = [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14),
                           GridItem(.flexible(), spacing: 14)]

    var body: some View {
        ZStack {
            ClioBackdrop()
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    nanoCard
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(ClioHomeApp.allCases) { app in
                            NavigationLink(value: app.route) { ClioAppTile(app: app) }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("clio.app.\(app.rawValue)")
                        }
                    }
                    if runtime.playback.nowPlaying != nil {
                        ClioNowPlayingBar()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 28)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .accessibilityIdentifier("clio.home")
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: "ClioPod")
                .font(.system(size: 34, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
            Spacer()
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(context.date.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 20, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
    }

    /// The nano body's replica, the way into the Replica and Firmware modes.
    private var nanoCard: some View {
        let face = BodyFirmware.shared.last
        return Button {
            BodyFirmware.shared.openFromClio(face)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "ipod")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 46, height: 46)
                    .background(.white.opacity(0.12), in: .rect(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(clioText("Emulator")).font(.headline).foregroundStyle(.white)
                    Text(clioText("Open the replica")).font(.subheadline).foregroundStyle(.white.opacity(0.65))
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .padding(14)
            .background(.white.opacity(0.08), in: .rect(cornerRadius: 20, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.08)) }
            .contentShape(.rect(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("clio.nano")
    }
}

private struct ClioAppTile: View {
    let app: ClioHomeApp

    var body: some View {
        VStack(spacing: 7) {
            Image(systemName: app.symbol)
                .font(.system(size: 25, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 66)
                .background(
                    LinearGradient(colors: [app.tint.opacity(0.95), app.tint.opacity(0.55)],
                                   startPoint: .top, endPoint: .bottom),
                    in: .rect(cornerRadius: 18, style: .continuous)
                )
                .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.12)) }
            Text(app.title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

/// What is playing (music, podcasts, video or radio), above the Home apps and in Music.
struct ClioNowPlayingBar: View {
    private let runtime = ClioRuntime.shared

    var body: some View {
        if let now = runtime.playback.nowPlaying {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(now.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text(now.artist.isEmpty ? now.album : now.artist)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                Button { runtime.playback.skipBackward() } label: { Image(systemName: "backward.fill") }
                    .accessibilityLabel(Text(clioText("Previous")))
                Button { runtime.playback.togglePlayPause() } label: {
                    Image(systemName: now.isPlaying ? "pause.fill" : "play.fill")
                }
                .accessibilityLabel(Text(now.isPlaying ? clioText("Pause") : clioText("Play")))
                Button { runtime.playback.skipForward() } label: { Image(systemName: "forward.fill") }
                    .accessibilityLabel(Text(clioText("Next")))
            }
            .buttonStyle(.borderless)
            .tint(.white)
            .padding(14)
            .background(.white.opacity(0.10), in: .rect(cornerRadius: 20, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("clio.nowPlaying")
        }
    }
}

/// ClioPod's Settings: the face (ClioPod, or a nano body) and the app's own page.
struct ClioSettingsScreen: View {
    private let faces = FaceSwitch.shared

    var body: some View {
        List {
            Section(clioText("Appearance")) {
                ForEach(AppFace.choices, id: \.self) { face in
                    Button { faces.change(to: face) } label: {
                        HStack {
                            Text(verbatim: face.name).foregroundStyle(.primary)
                            Spacer()
                            if faces.face == face {
                                Image(systemName: "checkmark").foregroundStyle(.tint)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            Section(clioText("About")) {
                LabeledContent(clioText("Version"), value: Self.version)
                Link(clioText("Privacy Policy"), destination: Self.privacyPolicyURL)
            }
            Section {
                Text(clioText("A cyber archaeology project: keeping the touch-screen iPod nano era and the software we grew up with running on today's devices."))
                Text(clioText("Firmware is not included; you supply your own firmware folder. iPod and iPod nano are trademarks of Apple Inc."))
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .navigationTitle(clioText("Settings"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    private static let privacyPolicyURL = URL(string: "https://github.com/surfine/Anachronano/blob/main/docs/privacy.md")!
}
#endif
