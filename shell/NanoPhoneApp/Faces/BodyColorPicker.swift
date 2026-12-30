#if NANO_QEMU
import NanoOnWatchCore
import SwiftUI

private func ft(_ key: String.LocalizationValue) -> String { FirmwareText.t(key) }

/// Swatches for the body under the sheet. Choosing one paints the body at once
/// and keeps the choice, in replica and in firmware.
struct BodyColorPicker: View {
    let face: AppFace
    @Environment(\.dismiss) private var dismiss
    @State private var chosen = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    preview
                    if face == .nano6 {
                        swatches(Nano6BodyColor.all.map { Swatch(id: $0.id, name: $0.name(chinese: zh),
                                                                fill: $0.aluminium) })
                    } else {
                        group(ft("2012"), Nano7BodyColor.models2012)
                        group(ft("2015"), Nano7BodyColor.models2015)
                    }
                }
                .padding(20)
            }
            .background(Color.black)
            .navigationTitle(ft("Body Color"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(ft("Done")) { dismiss() }
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .onAppear { chosen = BodyLook.shared.colorID(for: face) }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(.black)
    }

    private var zh: Bool { Locale.current.language.languageCode?.identifier.hasPrefix("zh") == true }

    private var preview: some View {
        let fill = currentFill
        return HStack(spacing: 14) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(fill)
                .frame(width: 44, height: 72)
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                }
            VStack(alignment: .leading, spacing: 4) {
                Text(currentName).font(.headline)
                Text(ft("The body changes as soon as you pick a colour."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private func group(_ title: String, _ colors: [Nano7BodyColor]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            swatches(colors.map { Swatch(id: $0.id, name: $0.name(chinese: zh), fill: $0.aluminium) })
        }
    }

    private func swatches(_ items: [Swatch]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 12)], spacing: 14) {
            ForEach(items) { item in
                Button {
                    chosen = item.id
                    BodyLook.shared.setColorID(item.id, for: face)
                } label: {
                    VStack(spacing: 6) {
                        Circle()
                            .fill(item.color)
                            .frame(width: 44, height: 44)
                            .overlay {
                                Circle().strokeBorder(.white.opacity(chosen == item.id ? 0.95 : 0.2),
                                                      lineWidth: chosen == item.id ? 3 : 1)
                            }
                        Text(item.name)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(item.name))
                .accessibilityAddTraits(chosen == item.id ? .isSelected : [])
                .accessibilityIdentifier("body.color.\(item.id)")
            }
        }
    }

    private var currentFill: Color {
        let c = face == .nano6 ? Nano6BodyColor.named(chosen).aluminium : Nano7BodyColor.named(chosen).aluminium
        return Color(.sRGB, red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }

    private var currentName: String {
        if face == .nano6 { return Nano6BodyColor.named(chosen).name(chinese: zh) }
        return Nano7BodyColor.named(chosen).name(chinese: zh)
    }

    private struct Swatch: Identifiable {
        let id: String
        let name: String
        let fill: Nano7RGB
        var color: Color {
            Color(.sRGB, red: Double(fill.r) / 255, green: Double(fill.g) / 255, blue: Double(fill.b) / 255)
        }
    }
}
#endif
