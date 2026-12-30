import NanoOnWatchCore
import Observation
import os
import SwiftUI
import WebKit

/// MusicKit JS v3 in a hidden WKWebView: signs the in-app account in
/// (`authorize()` → Music User Token) and plays. The native side calls the
/// page's `nano.*` functions and the page posts its state back through the
/// `nano` script message handler. The lock screen's Now Playing and the remote
/// commands are published by `PlayerNowPlayingBridge` from that state; the page
/// sends WebKit's own media-session commands back here (`onRemote`) so both
/// paths follow the same rules.
///
/// Not verified in the Simulator (no FairPlay, no deployed Worker): whether
/// full tracks play or only 30-second previews, background playback, and the
/// sign-in popup. See docs/NANO6-PHONE-COMPANION.md and docs/NANO7-PHONE-SKIN.md
///「日用 1：鎖定畫面與耳機控制」.
@MainActor
@Observable
final class MusicKitWebPlayer: NSObject {
    static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "musickit-js")
    static let scriptURL = "https://js-cdn.music.apple.com/musickit/v3/musickit.js"

    private(set) var nowPlaying: NowPlayingInfo?
    /// 使用者要求的擴充（非韌體）：the playing item's catalog id (for `extend=audioVariants`).
    private(set) var currentItemID: String?
    /// Called when the playing item's id changes (the in-app account looks up its audio variants).
    @ObservationIgnored var onItemIDChange: ((String?) -> Void)?
    /// MusicKit JS says this account can only play previews (no subscription).
    private(set) var previewOnly = false
    /// The Apple sign-in window MusicKit JS opened; the app shows it in a sheet.
    var signInPopup: WKWebView?
    /// A command from WebKit's media session (lock screen controls WebKit itself
    /// publishes for the page, if it does): handled like MPRemoteCommandCenter's.
    @ObservationIgnored var onRemote: ((RemoteCommand) -> Void)?

    @ObservationIgnored let webView: WKWebView
    @ObservationIgnored private let origin: URL
    @ObservationIgnored private var pageLoaded: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var isPageLoaded = false
    @ObservationIgnored private var configuredToken: String?

    init(origin: URL) {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        // Playback starts from native buttons, not a tap inside the page.
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.websiteDataStore = .default()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        // The page needs an https origin of its own for storage; the Worker's is ours.
        var c = URLComponents()
        c.scheme = "https"
        c.host = origin.host()
        self.origin = c.url ?? origin
        super.init()
        config.userContentController.add(WeakHandler(self), name: "nano")
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.loadHTMLString(Self.page, baseURL: self.origin)
    }

    // MARK: Calls into the page

    private func waitForPage() async {
        guard !isPageLoaded else { return }
        await withCheckedContinuation { pageLoaded = $0 }
    }

    @discardableResult
    private func call(_ body: String, _ args: [String: Any] = [:]) async throws -> Any? {
        await waitForPage()
        return try await webView.callAsyncJavaScript(body, arguments: args, in: nil, contentWorld: .page)
    }

    /// Configure MusicKit JS with a developer token. Returns whether the page
    /// already holds a signed-in user (MusicKit JS keeps it in the page's storage).
    @discardableResult
    func configure(developerToken: String) async throws -> Bool {
        let r = try await call("return await nano.configure(token)", ["token": developerToken])
        configuredToken = developerToken
        return (r as? Bool) ?? false
    }

    var isConfigured: Bool { configuredToken != nil }

    /// Opens Apple's sign-in; returns the Music User Token.
    func authorize() async throws -> String {
        guard let token = try await call("return await nano.authorize()") as? String, !token.isEmpty else {
            throw MusicBackendError(message: "登入沒有完成。")
        }
        return token
    }

    func unauthorize() async {
        _ = try? await call("await nano.unauthorize()")
        nowPlaying = nil
    }

    func play(ids: [String], startAt: Int) async throws {
        PlayerAudioSession.activateForPlayback()
        try await call("await nano.play(ids, start)", ["ids": ids, "start": startAt])
    }

    func togglePlayPause() {
        if nowPlaying?.isPlaying == true { pause() } else { resume() }
    }

    func resume() {
        PlayerAudioSession.activateForPlayback()
        Task { _ = try? await call("await nano.resume()") }
    }

    func pause() { Task { _ = try? await call("nano.pause()") } }
    func next() { Task { _ = try? await call("await nano.next()") } }
    func previous() { Task { _ = try? await call("await nano.previous()") } }
    func seek(to t: TimeInterval) { Task { _ = try? await call("await nano.seek(t)", ["t": t]) } }
    /// MusicKit JS: repeatMode 0 none, 1 one, 2 all; shuffleMode 0 off, 1 songs.
    func setModes(repeat mode: Int, shuffle: Bool) {
        let r = mode == 2 ? 1 : (mode == 1 ? 2 : 0)
        Task { _ = try? await call("nano.modes(r, s)", ["r": r, "s": shuffle ? 1 : 0]) }
    }

    /// App playback volume 0...1 (watch remote, MusicKit JS `music.volume`).
    func setVolume(_ value: Double) {
        let v = WatchRemoteMapping.clampVolume(value)
        Task { _ = try? await call("nano.volume(v)", ["v": v]) }
    }

    // MARK: Messages from the page

    fileprivate func received(_ body: Any) {
        guard let m = body as? [String: Any], let type = m["type"] as? String else { return }
        switch type {
        case "state":
            previewOnly = (m["previewOnly"] as? Bool) ?? false
            let info = NowPlayingInfo.fromBridge(m)
            if info != nowPlaying { nowPlaying = info }
            let itemID = (m["itemID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if itemID != currentItemID {
                currentItemID = itemID
                onItemIDChange?(itemID)
            }
        case "remote":
            switch m["command"] as? String {
            case "play": onRemote?(.play)
            case "pause": onRemote?(.pause)
            case "next": onRemote?(.nextTrack)
            case "previous": onRemote?(.previousTrack)
            case "seek": if let t = (m["time"] as? NSNumber)?.doubleValue { onRemote?(.changePosition(t)) }
            default: break
            }
        case "log":
            Self.log.info("page: \(String(describing: m["message"] ?? ""), privacy: .public)")
        case "error":
            Self.log.error("page error: \(String(describing: m["message"] ?? ""), privacy: .public)")
        default:
            break
        }
    }

    // MARK: The page

    static let page = """
    <!doctype html>
    <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
    <script src="\(scriptURL)" async></script></head><body><script>
    (function () {
      const post = (m) => window.webkit.messageHandlers.nano.postMessage(m);
      let music = null, lastTime = -1, volume = 1;
      const ready = () => new Promise((resolve) => {
        if (window.MusicKit) return resolve();
        document.addEventListener('musickitloaded', () => resolve(), { once: true });
      });
      function state() {
        if (!music) return;
        const it = music.nowPlayingItem;
        post({ type: 'state', title: it ? (it.title || '') : '', artist: it ? (it.artistName || '') : '',
               album: it ? (it.albumName || '') : '', artwork: it && it.artwork ? it.artwork.url : null,
               itemID: it ? ((it.playParams && it.playParams.catalogId) || it.id || null) : null,
               duration: music.currentPlaybackDuration || 0, time: music.currentPlaybackTime || 0,
               playing: !!music.isPlaying, previewOnly: !!music.previewOnly });
      }
      // WebKit may publish its own lock screen controls for the page's media; route
      // its commands to the app so they follow the same rules as MPRemoteCommandCenter.
      // Set again after each song change in case MusicKit JS installs its own.
      function routeMediaSession() {
        const ms = navigator.mediaSession;
        if (!ms) return;
        const send = (command, extra) => post(Object.assign({ type: 'remote', command }, extra || {}));
        const set = (action, fn) => { try { ms.setActionHandler(action, fn); } catch (e) {} };
        set('play', () => send('play'));
        set('pause', () => send('pause'));
        set('nexttrack', () => send('next'));
        set('previoustrack', () => send('previous'));
        set('seekto', (d) => send('seek', { time: d.seekTime || 0 }));
      }
      window.nano = {
        async configure(token) {
          await ready();
          music = await MusicKit.configure({ developerToken: token, app: { name: 'iPod nano', build: '1.0' } });
          music.volume = volume;
          music.addEventListener('playbackStateDidChange', state);
          music.addEventListener('nowPlayingItemDidChange', () => { routeMediaSession(); state(); });
          routeMediaSession();
          music.addEventListener('playbackTimeDidChange', () => {
            const t = Math.floor(music.currentPlaybackTime || 0);
            if (t !== lastTime) { lastTime = t; state(); }
          });
          return !!music.isAuthorized;
        },
        async authorize() { return await music.authorize(); },
        async unauthorize() { if (music) await music.unauthorize(); },
        async play(ids, start) {
          await music.setQueue({ songs: ids, startWith: start, startPlaying: true });
          state();
        },
        async resume() { if (music && !music.isPlaying) await music.play(); },
        pause() { if (music && music.isPlaying) music.pause(); },
        async next() { if (music) await music.skipToNextItem(); },
        async previous() { if (music) await music.skipToPreviousItem(); },
        async seek(t) { if (music) await music.seekToTime(t); },
        modes(r, s) { if (music) { music.repeatMode = r; music.shuffleMode = s; } },
        volume(v) { volume = v; if (music) music.volume = v; },
      };
      window.addEventListener('error', (e) => post({ type: 'error', message: String(e.message) }));
    })();
    </script></body></html>
    """
}

extension MusicKitWebPlayer: WKNavigationDelegate, WKUIDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            guard webView === self.webView else { return }
            isPageLoaded = true
            pageLoaded?.resume()
            pageLoaded = nil
        }
    }

    /// MusicKit JS opens Apple's sign-in in a new window: give it a web view the
    /// app shows in a sheet.
    nonisolated func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                             for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        MainActor.assumeIsolated {
            let popup = WKWebView(frame: .zero, configuration: configuration)
            popup.uiDelegate = self
            signInPopup = popup
            return popup
        }
    }

    nonisolated func webViewDidClose(_ webView: WKWebView) {
        MainActor.assumeIsolated {
            if webView === signInPopup { signInPopup = nil }
        }
    }
}

/// WKUserContentController keeps its handlers strongly.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: MusicKitWebPlayer?
    init(_ target: MusicKitWebPlayer) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body
        MainActor.assumeIsolated { target?.received(body) }
    }
}

/// Keeps the player's web view in the window (a detached WKWebView may not run
/// timers or play audio). It is 1 pt, transparent and hidden from accessibility.
struct MusicKitWebPlayerHost: UIViewRepresentable {
    let player: MusicKitWebPlayer

    func makeUIView(context: Context) -> WKWebView { player.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// Apple's sign-in window, shown when MusicKit JS opens it.
struct SignInPopupView: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
