import Foundation

// The system plays Apple Music for ClioPod, so ClioPod itself is suspended as
// soon as another app is in front and hears nothing of a new song or a pause.
// A widget therefore asks the system player itself each time it is redrawn,
// and never shows a song as playing past its end.

extension PlayerNowPlayingSnapshot {
    /// When the song ends, if it plays on.
    public var endDate: Date? {
        guard let startDate, let duration else { return nil }
        return startDate.addingTimeInterval(duration)
    }

    /// The song at rest, once its time has run out and nobody has said what
    /// came next: its name stays, without a moving bar or a line of lyrics.
    public func settled(at date: Date) -> PlayerNowPlayingSnapshot {
        guard let endDate, endDate <= date else { return self }
        var rest = self
        rest.isPlaying = false
        rest.duration = nil
        rest.elapsed = nil
        rest.lyrics = nil
        return rest
    }

    /// The same recording, by name, or for classical music by album and
    /// length: the app shows a movement under its work's name, the system player does not.
    public func isSameSong(as other: PlayerNowPlayingSnapshot) -> Bool {
        func same(_ a: String, _ b: String) -> Bool {
            a.compare(b, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) == .orderedSame
        }
        let gap = abs((duration ?? 0) - (other.duration ?? 0))
        if same(title, other.title) { return duration == nil || other.duration == nil || gap <= 3 }
        return isClassical == true && !album.isEmpty && same(album, other.album) && duration != nil && gap < 0.5
    }
}

public enum ClioWidgetLive {
    /// What a widget shows: `stored` is the app's last word, `live` what the
    /// system player says now (nil when it can't be read). Without it, a song
    /// that has run out gives way to the one in `coming` whose turn it is.
    public static func current(stored: PlayerNowPlayingSnapshot, live: PlayerNowPlayingSnapshot?,
                               coming: ClioComing? = nil, now: Date) -> PlayerNowPlayingSnapshot {
        guard let live, !live.isEmpty else {
            let turn = stored.ownAudio == true ? nil
                : chain(stored, coming: coming).last { $0.startDate.map { $0 <= now } ?? false }
            return (turn ?? stored).settled(at: now)
        }
        // Radio, podcasts, videos and imported songs play inside ClioPod; the
        // system player knows nothing of them and only counts when it plays.
        let own = stored.ownAudio == true || stored.playingSource != .music
        if own, !stored.isEmpty, !live.isPlaying { return stored.settled(at: now) }
        guard !own, stored.isSameSong(as: live) else { return live }
        var s = stored
        s.isPlaying = live.isPlaying
        s.elapsed = live.elapsed
        s.updatedAt = live.updatedAt
        if s.duration == nil { s.duration = live.duration }
        return s
    }

    /// The song playing and the ones known to follow it, each starting as the
    /// one before ends. The widget goes on from song to song by itself, even
    /// when the system redraws it late. `coming` is trusted only when it was
    /// written for this song.
    public static func chain(_ current: PlayerNowPlayingSnapshot, coming: ClioComing?) -> [PlayerNowPlayingSnapshot] {
        guard var end = current.endDate, let coming, coming.after.isSameSong(as: current) else { return [current] }
        var out = [current]
        for var song in coming.songs {
            guard let duration = song.duration, duration > 0 else { break }
            song.isPlaying = true
            song.elapsed = 0
            song.updatedAt = end
            song.source = .music
            end = end.addingTimeInterval(duration)
            out.append(song)
        }
        return out
    }

    /// How soon a pause made elsewhere (AirPods taken out, Control Center) is
    /// looked for. The system redraws a widget 40 to 70 times a day: often at
    /// first, then sparingly, so the day's listening is covered. `checks` are the
    /// times it was drawn; those of the last 24 hours count.
    public static func checkInterval(after checks: [Date], now: Date) -> TimeInterval {
        switch checks.count(where: { now.timeIntervalSince($0) < 86_400 }) {
        case ..<20: 3 * 60
        case ..<35: 6 * 60
        case ..<50: 12 * 60
        default: 25 * 60
        }
    }

    /// When the widget should ask again. While songs play it shows what follows
    /// by itself, and looks now and then for a pause or a skip made elsewhere,
    /// which nobody tells it. The system grants a limited number of these a day.
    public static func nextCheck(for snapshot: PlayerNowPlayingSnapshot, lyricsPending: Bool = false,
                                 chainEnd: Date? = nil, checks: [Date] = [], now: Date) -> Date {
        if lyricsPending { return now.addingTimeInterval(60) }
        if snapshot.isPlaying {
            let often = now.addingTimeInterval(checkInterval(after: checks, now: now))
            guard let end = chainEnd ?? snapshot.endDate else { return often }
            return min(often, max(end.addingTimeInterval(1), now.addingTimeInterval(5)))
        }
        // A song just put down is often picked up again from the earphones or
        // Control Center. One put down long ago: look in rarely.
        let rest = now.timeIntervalSince(snapshot.updatedAt)
        return now.addingTimeInterval(rest < 3600 ? 15 * 60 : rest < 3 * 3600 ? 30 * 60 : 3 * 3600)
    }
}

/// The songs after the one playing, as the app last knew them, for the widgets.
public struct ClioComing: Codable, Equatable, Sendable {
    public var after: PlayerNowPlayingSnapshot
    public var songs: [PlayerNowPlayingSnapshot]

    public init(after: PlayerNowPlayingSnapshot, songs: [PlayerNowPlayingSnapshot]) {
        self.after = after
        self.songs = songs
    }

    /// The same list, seen from a later song in it: the player has gone on
    /// since the app last wrote. Nil when `current` is not in the list.
    public func from(_ current: PlayerNowPlayingSnapshot) -> ClioComing? {
        if after.isSameSong(as: current) { return self }
        guard let i = songs.firstIndex(where: { $0.isSameSong(as: current) && $0.artist == current.artist }) else { return nil }
        return ClioComing(after: songs[i], songs: Array(songs[(i + 1)...]))
    }
}
