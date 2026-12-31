import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
/// A cover or bitmap in memory: UIImage where UIKit exists, NSImage on the Mac.
typealias ClioImage = UIImage
/// A platform colour: UIColor where UIKit exists, NSColor on the Mac.
typealias ClioPlatformColor = UIColor
#else
import AppKit
typealias ClioImage = NSImage
typealias ClioPlatformColor = NSColor
#endif

extension Color {
    /// A platform colour as a SwiftUI colour, on every platform.
    init(clioPlatform color: ClioPlatformColor) {
        #if canImport(UIKit)
        self.init(uiColor: color)
        #else
        self.init(nsColor: color)
        #endif
    }
}

extension Image {
    /// A cover image on every platform: UIImage where UIKit exists, NSImage on the Mac.
    init(clioImage image: ClioImage) {
        #if canImport(UIKit)
        self.init(uiImage: image)
        #else
        self.init(nsImage: image)
        #endif
    }
}

extension ClioImage {
    /// An image made from a bitmap, on every platform.
    nonisolated static func clio(cgImage cg: CGImage) -> ClioImage {
        #if canImport(UIKit)
        UIImage(cgImage: cg)
        #else
        NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #endif
    }

    /// The bitmap behind the image, on every platform.
    nonisolated var clioCGImage: CGImage? {
        #if canImport(UIKit)
        cgImage
        #else
        var rect = CGRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &rect, context: nil, hints: nil)
        #endif
    }
}
