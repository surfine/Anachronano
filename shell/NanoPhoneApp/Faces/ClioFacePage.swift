import SwiftUI

/// ClioPod 的「設定」›「外觀」。
struct ClioFacePage: View {
    @State private var faces = FaceSwitch.shared

    var body: some View {
        ClioSettingsScaffold(title: FaceText.appearance) {
            ForEach(Array(AppFace.choices.enumerated()), id: \.element) { index, face in
                ClioSettingsRow(title: face.name, selected: faces.face == face) {
                    faces.change(to: face)
                }
                    .clioRise(index: index)
            }
        }
    }
}
