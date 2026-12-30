import Foundation
import SwiftUI
import UIKit

/// 補充 2「組合鍵」：使用者要求的擴充（非韌體）。
/// The signed template shortcut shipped in the app bundle. The settings page
/// hands it to the system share sheet, which offers Shortcuts to import it.
enum ComboKeyShortcut {
    static let resourceName = "Combo Key"

    static func templateURL(in bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: resourceName, withExtension: "shortcut")
    }
}

struct ComboKeyShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ComboKeyShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
