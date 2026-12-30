import Foundation

/// Self-authored features with no firmware evidence, kept off the 1:1 main line.
///
/// Off by default. Turn one on with a launch argument or a defaults write, e.g.
/// `-nano6ExperimentalRadioBand YES`.
enum NanoExperiments {
    /// The Radio Band / HD shells (`TRadioBandSelectionCntlr`, `TRadioHDProgramListCntlr`)
    /// and the tappable "FM" label that opens them. The manual and VLyt show neither.
    static var radioBand: Bool {
        UserDefaults.standard.bool(forKey: "nano6ExperimentalRadioBand")
    }
}
