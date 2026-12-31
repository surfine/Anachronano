import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import NanoOnWatchCore
import SwiftUI
import UIKit

/// Explains what the Action Button shortcut does, how every button combo works,
/// and launches a floating Picture-in-Picture step card over the iOS Settings
/// app so the user can bind the Action Button without memorizing the steps.
struct ClioShortcutGuideView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var pip = ClioActionButtonPiPController()

    private let combos: [(key: String, detail: String)] = [
        (String(localized: "Press Action Button"),
         String(localized: "Pause and switch to Transparency; press again to resume and return to Noise Cancellation.")),
        (String(localized: "Action Button + Volume Up"),
         String(localized: "Previous track. Press Volume Up twice to skip back 15 seconds.")),
        (String(localized: "Action Button + Volume Down"),
         String(localized: "Next track. Press Volume Down twice to skip forward 30 seconds.")),
    ]

    private let setupSteps: [String] = [
        String(localized: "Tap Action Button"),
        String(localized: "Swipe to Shortcut"),
        String(localized: "Tap Choose a Shortcut"),
        String(localized: "Search “AirPods companion”"),
    ]

    var body: some View {
        ClioSettingsScaffold(title: String(localized: "Action Button"), wide: true) {
            Text(String(localized: "Turn the iPhone Action Button into a blind remote for AirPods noise control and music playback. Volume is always restored automatically."))
                .font(ClioType.body17())
                .clioOnLight(.focus)
                .padding(.bottom, 20)

            sectionHeading(String(localized: "How it works"))
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(combos.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.key)
                            .font(ClioType.body17(item.key))
                            .clioOnLight(.focus)
                        Text(item.detail)
                            .font(ClioType.note13(item.detail))
                            .clioOnLight(.secondary)
                    }
                }
            }
            .padding(.bottom, 28)

            sectionHeading(String(localized: "Step 1: Add the shortcut"))
            Text(String(localized: "Import the shortcut and pick your primary AirPods. If you own multiple pairs, you can assign up to 5 slots or pick from a list automatically."))
                .font(ClioType.note13())
                .clioOnLight(.secondary)
                .padding(.bottom, 10)
            ClioFilledButton(title: String(localized: "Add Shortcut"), systemName: "arrow.up.right") {
                openURL(ClioSettingsView.noiseControlShortcut)
            }
            .padding(.bottom, 28)

            sectionHeading(String(localized: "Step 2: Bind the Action Button"))
            Text(String(localized: "Opens iOS Settings with a floating guide card on screen so you can follow along without switching back."))
                .font(ClioType.note13())
                .clioOnLight(.secondary)
                .padding(.bottom, 12)

            ClioFilledButton(title: String(localized: "Open Settings with Floating Guide"), systemName: "pip.enter") {
                pip.startAndOpenSettings(
                    header: String(localized: "Action Button"),
                    steps: setupSteps
                )
            }
            .padding(.bottom, 16)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(setupSteps.enumerated()), id: \.offset) { index, step in
                    Text("\(index + 1). \(step)")
                        .font(ClioType.note13(step))
                        .clioOnLight(.glow)
                }
            }
            .padding(.bottom, 28)

            rememberedDevicesSection

            // Hidden in-window AVSampleBufferDisplayLayer host required for PiP.
            ClioPiPHostView(controller: pip)
                .frame(width: 240, height: 150)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onAppear {
            ClioAirPodsStateStore.shared.reload()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { pip.stop() }
        }
        .onDisappear { pip.stop() }
    }

    @ViewBuilder
    private var rememberedDevicesSection: some View {
        let store = ClioAirPodsStateStore.shared
        sectionHeading(String(localized: "Remembered AirPods"))
        if store.slots.isEmpty {
            Text(String(localized: "Connect your AirPods and press the Action Button once to remember each pair automatically (up to 5 slots)."))
                .font(ClioType.note13())
                .clioOnLight(.secondary)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(store.slots.enumerated()), id: \.offset) { index, name in
                    Text("\(index + 1). \(name)")
                        .font(ClioType.body17(name))
                        .clioOnLight(.focus)
                }
            }
            .padding(.bottom, 10)
            ClioFilledButton(title: String(localized: "Clear remembered AirPods")) {
                store.clearSlots()
            }
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(ClioType.row22(title))
            .clioOnLight(.focus)
            .padding(.bottom, 8)
    }
}

// MARK: - Picture-in-Picture guide host

private struct ClioPiPHostView: UIViewRepresentable {
    let controller: ClioActionButtonPiPController

    func makeUIView(context: Context) -> ClioPiPSampleView {
        let view = ClioPiPSampleView()
        controller.attach(layer: view.displayLayer)
        return view
    }

    func updateUIView(_ uiView: ClioPiPSampleView, context: Context) {}
}

private final class ClioPiPSampleView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resizeAspect
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
final class ClioActionButtonPiPController: NSObject {
    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var keepAliveTask: Task<Void, Never>?
    private var lastHeader = ""
    private var lastSteps: [String] = []

    private var launchTask: Task<Void, Never>?

    func attach(layer: AVSampleBufferDisplayLayer) {
        if displayLayer !== layer { stop() }
        displayLayer = layer
    }

    func startAndOpenSettings(header: String, steps: [String]) {
        guard launchTask == nil else { return }
        lastHeader = header
        lastSteps = steps
        if let layer = displayLayer, AVPictureInPictureController.isPictureInPictureSupported() {
            configureAudioSession()
            renderGuideFrame(header: header, steps: steps)
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: layer, playbackDelegate: self)
            let pip = AVPictureInPictureController(contentSource: source)
            pip.delegate = self
            pip.requiresLinearPlayback = true
            pip.canStartPictureInPictureAutomaticallyFromInline = false
            pipController = pip
        }

        launchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let pip = pipController {
                // The first frame can take a moment to become eligible for PiP.
                for _ in 0..<20 where !pip.isPictureInPicturePossible {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                }
                guard !Task.isCancelled else { return }
                if pip.isPictureInPicturePossible {
                    startKeepAlive()
                    pip.startPictureInPicture()
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                }
            }
            guard !Task.isCancelled else { return }
            guard let url = URL(string: UIApplication.openSettingsURLString),
                  await UIApplication.shared.open(url) else {
                if !Task.isCancelled { stop() }
                return
            }
        }
    }

    func stop() {
        launchTask?.cancel()
        launchTask = nil
        keepAliveTask?.cancel()
        keepAliveTask = nil
        pipController?.delegate = nil
        pipController?.stopPictureInPicture()
        pipController = nil
        displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func startKeepAlive() {
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            for _ in 0..<180 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.renderGuideFrame(header: self.lastHeader, steps: self.lastSteps)
            }
            if !Task.isCancelled { self?.stop() }
        }
    }

    func renderGuideFrame(header: String, steps: [String]) {
        guard let displayLayer else { return }
        if displayLayer.sampleBufferRenderer.status == .failed {
            displayLayer.sampleBufferRenderer.flush()
        }
        guard let sampleBuffer = Self.makeGuideSampleBuffer(header: header, steps: steps) else { return }
        displayLayer.sampleBufferRenderer.enqueue(sampleBuffer)
    }

    /// Renders a high-contrast localized step card into a 640×400 BGRA CMSampleBuffer.
    private static func makeGuideSampleBuffer(header: String, steps: [String]) -> CMSampleBuffer? {
        let width = 640
        let height = 400
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pb = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb),
              let ctx = CGContext(
                  data: base,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
              )
        else { return nil }

        // Flip to UIKit coordinates so NSAttributedString draws upright.
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        UIColor(red: 0.11, green: 0.12, blue: 0.15, alpha: 1).setFill()
        UIRectFill(rect)

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 24, weight: .semibold),
            .foregroundColor: UIColor(white: 0.72, alpha: 1),
        ]
        (header as NSString).draw(in: CGRect(x: 34, y: 26, width: width - 68, height: 34), withAttributes: titleAttrs)

        let symbols = ["button.vertical.left.press", "arrow.left.and.right", "square.stack.3d.up", "magnifyingglass"]
        let stepAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 30, weight: .semibold),
            .foregroundColor: UIColor.white,
        ]
        let numAttrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 22, weight: .bold),
            .foregroundColor: UIColor(red: 0.52, green: 0.78, blue: 1.0, alpha: 1),
        ]

        var y: CGFloat = 82
        for (i, step) in steps.prefix(4).enumerated() {
            let iconName = symbols[min(i, symbols.count - 1)]
            let iconRect = CGRect(x: 34, y: y + 4, width: 32, height: 32)
            if let img = UIImage(systemName: iconName)?.withTintColor(
                UIColor(red: 0.52, green: 0.78, blue: 1.0, alpha: 1), renderingMode: .alwaysOriginal
            ) {
                img.draw(in: iconRect)
            } else {
                ("\(i + 1)" as NSString).draw(in: iconRect, withAttributes: numAttrs)
            }
            (step as NSString).draw(
                in: CGRect(x: 82, y: y, width: CGFloat(width - 116), height: 46),
                withAttributes: stepAttrs
            )
            y += 74
        }

        var formatDesc: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &formatDesc
        ) == noErr, let desc = formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 1),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: desc,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr, let out = sample else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
        }
        return out
    }
}

extension ClioActionButtonPiPController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        setPlaying playing: Bool
    ) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(
        _ pictureInPictureController: AVPictureInPictureController
    ) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {
        let id = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor in
            guard self.pipController.map(ObjectIdentifier.init) == id else { return }
            self.renderGuideFrame(header: self.lastHeader, steps: self.lastSteps)
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime,
        completion completionHandler: @escaping () -> Void
    ) {
        completionHandler()
    }
}

extension ClioActionButtonPiPController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        let id = ObjectIdentifier(pictureInPictureController)
        Task { @MainActor in
            guard self.pipController.map(ObjectIdentifier.init) == id else { return }
            self.stop()
        }
    }
}
