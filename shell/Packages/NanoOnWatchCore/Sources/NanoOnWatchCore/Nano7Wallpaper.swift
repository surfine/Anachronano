/// The nano 7's wallpapers (Settings › General › Wallpaper): five patterns, in the
/// device's own colour.
///
/// The OS keeps one list of images (osos.dec 0x84486c): plain, rays, weave and circles in
/// twelve colours, full size and thumbnail, then a fifth choice per colour: black for
/// Slate and Space Gray, the plain slate one for Silver, silver for the rest.
public enum Nano7Wallpaper {
    public static let defaultsKey = "nano7.wallpaper"
    public static let count = 5

    /// `n7_NNNN`, 240 wide.
    public static func image(_ choice: Int, bodyID: String) -> Int { index(choice, bodyID, [342, 368, 394, 420], [446, 342, 447]) }
    /// `n7_NNNN`, for the grid.
    public static func thumbnail(_ choice: Int, bodyID: String) -> Int { index(choice, bodyID, [355, 381, 407, 433], [449, 355, 450]) }

    private static func index(_ choice: Int, _ bodyID: String, _ patterns: [Int], _ fifth: [Int]) -> Int {
        let slot = Nano7FaceTone.colorSlot(bodyID)
        if patterns.indices.contains(choice) { return patterns[choice] + slot }
        guard choice == patterns.count else { return patterns[0] + slot }
        return switch slot {
        case 0, 8: fifth[0]
        case 1: fifth[1]
        default: fifth[2]
        }
    }
}
