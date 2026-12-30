import NanoOnWatchCore
import SwiftUI
import UIKit

/// Ticket B: the watch's remote Now Playing screen. It reuses the nano 6 Now
/// Playing parts (artwork, header, transport bitmaps, placeholder n6_1082), with a volume
/// slider where the time bar is. Everything is disabled while offline.
struct WatchRemoteView: View {
    @Bindable var store: PlayerOSStore
    @Environment(\.nanoCanvas) private var canvas
    @Environment(NanoServices.self) private var services: NanoServices?
    @Environment(\.scenePhase) private var scenePhase
    @State private var volumeDraft: Double?

    private var zh: Bool { store.settings.language == .zhTW }
    private var canvasHeight: CGFloat { CGFloat(canvas.canvasHeight) }

    var body: some View {
        let remote = services?.remote
        let online = remote?.connection == .online
        let track = online && remote?.hasTrack == true ? remote?.state : nil
        let controlsEnabled = online && track != nil
        ZStack {
            if track != nil {
                artwork(remote: remote)
            } else {
                Color.black
            }
            if let track {
                Color.black.opacity(0.6)
                Nano6PlayingHeader(lines: [track.artist, track.title, track.album]).at(120, canvas.screenTop + 32.7)
            } else {
                statusMessage(remote: remote, online: online).at(120, canvas.screenTop + 50)
            }
            controls(remote: remote, track: track, enabled: controlsEnabled)
        }
        .frame(width: 240, height: canvasHeight)
        .nanoDial { remote?.adjustVolume(quarterTurns: $0) }
        .onAppear {
            if scenePhase == .active { remote?.viewActive() }
        }
        .onDisappear {
            remote?.viewInactive()
            volumeDraft = nil
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                remote?.viewActive()
            } else {
                remote?.viewInactive()
                volumeDraft = nil
            }
        }
    }

    @ViewBuilder
    private func artwork(remote: WatchRemoteModel?) -> some View {
        if let data = remote?.artworkJPEG, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 240, height: canvasHeight)
                .clipped()
        } else {
            NanoImage("n6_1082", contentMode: .fill)
                .frame(width: 240, height: canvasHeight)
                .clipped()
        }
    }

    private func statusMessage(remote: WatchRemoteModel?, online: Bool) -> some View {
        let connection = remote?.connection ?? .offline
        let title: String
        let detail: String?
        if online {
            title = zh ? "沒有音樂" : "No Music"
            detail = zh ? "iPhone 未播放音樂" : "Nothing is playing on iPhone"
        } else if connection == .connecting || connection == .idle {
            title = zh ? "正在連線…" : "Connecting…"
            detail = nil
        } else {
            title = zh ? "無法連線" : "Unable to Connect"
            detail = zh ? "請開啟 iPhone 上的 iPod nano" : "Open iPod nano on iPhone"
        }
        return VStack(spacing: 6) {
            Text(title)
                .font(.nanoBold(17))
                .foregroundStyle(.white)
            if let detail {
                Text(detail)
                    .font(.nano(14.6))
                    .foregroundStyle(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
        }
        .frame(width: 240)
    }

    private func controls(remote: WatchRemoteModel?, track: WatchRemoteState?, enabled: Bool) -> some View {
        let duration = track?.duration ?? 0
        let isPlaying = track?.isPlaying ?? false
        let top = canvas.screenTop, drop = canvas.screenHeight - 240
        let volume = volumeDraft ?? remote?.displayedVolume ?? 0
        return ZStack {
            Group {
                Nano6Control(bitmap: "n6_1147", label: zh ? "上一首" : "Previous Track") { remote?.send(.previousTrack) }
                    .at(40, top + 112 + drop / 2)
                Nano6Control(bitmap: isPlaying ? "n6_1149" : "n6_1148",
                             label: isPlaying ? (zh ? "暫停" : "Pause") : (zh ? "播放" : "Play"), isPrimary: true) {
                    remote?.send(.togglePlayPause)
                }
                .at(120, top + 112 + drop / 2)
                Nano6Control(bitmap: "n6_1150", label: zh ? "下一首" : "Next Track") { remote?.send(.nextTrack) }
                    .at(200, top + 112 + drop / 2)
            }
            .disabled(!enabled)
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let elapsed = remote?.elapsedNow ?? 0
                HStack {
                    Text(fmt(elapsed))
                    Spacer()
                    Text("-" + fmt(max(0, duration - elapsed)))
                }
                .font(.nanoBold(14.6))
                .foregroundStyle(.white)
                .frame(width: 218)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(zh ? "音軌位置" : "Track position"))
                .accessibilityValue(Text(fmt(elapsed)))
            }
            .at(120, top + 160 + drop)
            HStack(spacing: 4) {
                NanoImage("n6_1412").colorInvert().frame(width: 20, height: 20)
                NanoScrubber(elapsed: volume, duration: 1, width: 150, onEnded: {
                    volumeDraft = nil
                    remote?.setVolume(fraction: WatchRemoteMapping.clampVolume($0))
                }) { volumeDraft = WatchRemoteMapping.clampVolume($0) }
                NanoImage("n6_1413").colorInvert().frame(width: 24, height: 20)
            }
            .disabled(!enabled)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(zh ? "音量" : "Volume"))
            .accessibilityValue(Text("\(Int((volume * 100).rounded()))%"))
            .accessibilityAdjustableAction { direction in
                guard enabled else { return }
                let v = WatchRemoteMapping.clampVolume(volume + (direction == .increment ? 1 : -1) / 16)
                volumeDraft = v
                remote?.setVolume(fraction: v)
            }
            .at(120, top + 192 + drop)
        }
        .opacity(enabled ? 1 : 0.35)
    }

    private func fmt(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
