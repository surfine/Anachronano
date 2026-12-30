import Foundation

/// Domain model for "Sing to You" / 唱給你聽 (1.2 Mother's Day, S1, S2, S3, S4).
///
/// MusicKit 3.3.6(D) compliance:
/// The user's recorded vocal clip and the MusicKit track reference are kept
/// strictly separate—never mixed or synchronized on the same timeline without
/// Apple's written approval. Playback is sequential: vocal clip first, then
/// an optional user tap to listen to the original song. Clips never expire.
public struct ClioDedicatedClip: Codable, Equatable, Identifiable, Sendable {
    public enum Step: String, Codable, Equatable, Sendable {
        case vocalFirst
        case thenOriginal
    }

    public static let lyricLimit = 160
    public static let noteLimit = 80
    public static let senderLimit = 40

    public var id: String
    public var createdAt: Date
    /// Local filename inside Application Support (vocal only, no original music).
    public var vocalFilename: String
    public var durationSeconds: TimeInterval
    public var lyricLine: String
    public var sender: String?
    public var note: String?
    /// Separate MusicKit reference for the follow-up "Listen to original" step.
    public var originalSongID: String?
    public var originalSongTitle: String?
    public var originalArtistName: String?
    public var originalStartSeconds: TimeInterval?

    /// Enforces sequential, non-simultaneous playback under MusicKit 3.3.6(D).
    public var playbackSequence: [Step] {
        originalSongID == nil ? [.vocalFirst] : [.vocalFirst, .thenOriginal]
    }

    /// Dedicated vocal clips never melt or expire (S4).
    public var expires: Bool { false }

    public init(
        id: String = UUID().uuidString,
        createdAt: Date = Date(),
        vocalFilename: String,
        durationSeconds: TimeInterval,
        lyricLine: String,
        sender: String? = nil,
        note: String? = nil,
        originalSongID: String? = nil,
        originalSongTitle: String? = nil,
        originalArtistName: String? = nil,
        originalStartSeconds: TimeInterval? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.vocalFilename = vocalFilename
        self.durationSeconds = max(0, durationSeconds)
        self.lyricLine = String(lyricLine.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.lyricLimit))
        self.sender = sender.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.senderLimit)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        self.note = note.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.noteLimit)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        self.originalSongID = originalSongID
        self.originalSongTitle = originalSongTitle
        self.originalArtistName = originalArtistName
        self.originalStartSeconds = originalStartSeconds.map { max(0, $0) }
    }
}

/// Optional handwritten dedication tucked inside an album Booklet when passed (1.2, S31).
/// Designed to pair with the bundled Iansui (芫荽) typeface.
public struct ClioDedication: Codable, Equatable, Identifiable, Sendable {
    public static let messageLimit = 80
    public static let senderLimit = 40

    public var id: String
    public var albumKey: String
    public var message: String
    public var sender: String?
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        albumKey: String,
        message: String,
        sender: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.albumKey = albumKey
        self.message = String(message.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.messageLimit))
        self.sender = sender.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.senderLimit)) }
            .flatMap { $0.isEmpty ? nil : $0 }
        self.createdAt = createdAt
    }

    public var isEmpty: Bool { message.isEmpty }
}
