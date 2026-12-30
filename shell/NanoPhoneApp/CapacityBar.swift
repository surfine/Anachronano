import NanoOnWatchCore
import SwiftUI

/// iTunes' capacity bar: what the device's storage holds, by kind, and what is
/// free. The numbers are the ones the watch measured and reported.
struct CapacityBar: View {
    let capacity: WatchCapacity

    struct Segment: Identifiable {
        let id: String
        let title: String
        let bytes: Int64
        let color: Color
    }

    var segments: [Segment] {
        [
            Segment(id: "audio", title: "音訊", bytes: capacity.musicBytes, color: .blue),
            Segment(id: "photos", title: "照片", bytes: capacity.photoBytes, color: .orange),
            Segment(id: "memos", title: "語音備忘錄", bytes: capacity.memoBytes, color: .purple),
            Segment(id: "other", title: "其他", bytes: capacity.otherBytes, color: .yellow),
            Segment(id: "free", title: "可用", bytes: max(0, capacity.freeBytes), color: Color(.systemFill)),
        ]
    }

    var body: some View {
        let total = max(1, capacity.totalBytes)
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(segments) { s in
                        // A sliver stays visible so a small kind still shows.
                        let w = s.bytes > 0 ? max(2, geo.size.width * CGFloat(s.bytes) / CGFloat(total)) : 0
                        s.color.frame(width: w)
                    }
                }
                .frame(width: geo.size.width, alignment: .leading)
                .clipShape(.capsule)
            }
            .frame(height: 14)
            .accessibilityElement()
            .accessibilityLabel("容量")
            .accessibilityValue(segments.map { "\($0.title) \(Self.format($0.bytes))" }.joined(separator: "，"))

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(segments) { s in
                    HStack(spacing: 6) {
                        Circle().fill(s.color).frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(s.title).font(.caption)
                            Text(Self.format(s.bytes)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
            .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
    }

    static func format(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false // "0 KB", not "Zero KB"
        return f.string(fromByteCount: bytes)
    }
}
