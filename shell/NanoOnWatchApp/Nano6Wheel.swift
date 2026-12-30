import SwiftUI

/// The turning wheels of the timer and of the goals (figure p.44): 167 high, 53 a row,
/// the chosen row at 85.
struct Nano6Wheel: View {
    let labels: [String]
    let unit: String
    /// Right end of the numbers, left end of the unit.
    let numberEnd: CGFloat
    let unitStart: CGFloat
    @Binding var index: Int
    @State private var drag: CGFloat = 0
    static let row: CGFloat = 53, height: CGFloat = 167

    var body: some View {
        ZStack {
            ForEach(labels.indices, id: \.self) { i in
                Text(labels[i])
                    .font(.nanoBold(38))
                    .fixedSize()
                    .frame(width: numberEnd, alignment: .trailing)
                    .position(x: numberEnd / 2, y: 85 + CGFloat(i - index) * Self.row + drag)
            }
            Text(unit).font(.nano(20)).fixedSize()
                .frame(width: 119 - unitStart, alignment: .leading)
                .position(x: unitStart + (119 - unitStart) / 2, y: 90)
        }
        .foregroundStyle(.white)
        .frame(width: 119, height: Self.height)
        .background(Color(hex: 0x5E5E5E))
        .clipped()
        .contentShape(.rect)
        .nanoKeepsSwipe()
        .highPriorityGesture(
            DragGesture(minimumDistance: 2)
                .onChanged { drag = $0.translation.height }
                .onEnded { v in
                    let rows = Int((-v.predictedEndTranslation.height / Self.row).rounded())
                    withAnimation(.easeOut(duration: 0.25 + 0.04 * Double(min(10, abs(rows))))) {
                        index = min(labels.count - 1, max(0, index + rows))
                        drag = 0
                    }
                }
        )
        .accessibilityElement()
        .accessibilityLabel(Text(unit))
        .accessibilityValue(Text(labels.indices.contains(index) ? labels[index] : ""))
        .accessibilityAdjustableAction { index = min(labels.count - 1, max(0, index + ($0 == .increment ? 1 : -1))) }
    }
}

/// Two wheels side by side under the shade of bitmap 0958.
struct Nano6WheelPair: View {
    let left: Nano6Wheel
    let right: Nano6Wheel

    var body: some View {
        HStack(spacing: 2) { left; right }
            .background(.black)
            .overlay { NanoImage("n6_0958", contentMode: .fill).allowsHitTesting(false) }
            .frame(width: 240, height: Nano6Wheel.height)
            .clipped()
    }
}

/// The dark strip with the big buttons, from 167 down.
struct Nano6ButtonPanel<Content: View>: View {
    @Environment(\.nanoCanvas) private var canvas
    @ViewBuilder let content: Content

    var body: some View {
        let height = canvas.screenHeight - 167
        ZStack {
            LinearGradient(colors: [Color(hex: 0x3A3D42), Color(hex: 0x2A2C2F), Color(hex: 0x171717)], startPoint: .top, endPoint: .bottom)
                .overlay(alignment: .top) { Color(hex: 0x5A5E64).frame(height: 1) }
            content.position(x: 120, y: 32)
        }
        .frame(width: 240, height: height)
    }
}
