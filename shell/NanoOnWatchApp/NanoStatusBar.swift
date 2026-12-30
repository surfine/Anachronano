import NanoOnWatchCore
import SwiftUI
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

public struct NanoStatusBar: View {
    public let store: PlayerOSStore
    public var titleOverride: String? = nil
    enum Look { case silver, black, clear }
    /// Lists have the silver bar, Fitness a black one, pictures none of their own.
    var look = Look.silver
    var centred = false
    @Environment(\.nanoCanvas) private var canvas
    @Environment(\.nanoListScroller) private var listScroller
    @Environment(\.nanoLayer) private var layer

    public var body: some View {
        Group {
            // A bar with a title never shows the time: no once-a-second redraw for it.
            if let titleOverride {
                bar(title: titleOverride)
            } else {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    bar(title: formattedTime(context.date))
                }
            }
        }
        .contentShape(.rect)
        // Above the list beside it: scrolled rows reach under the bar, and without
        // this a tap on the bar would open the row hidden beneath it.
        .zIndex(1)
        .onTapGesture {
            // nano 6 user guide (user_guide.txt lines 238, 504): tap the status bar at
            // the top of the screen to go to the top of the list. Screens without a
            // list have no bound position, so the call does nothing there.
            listScroller?.scrollToTop()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { listScroller?.scrollToTop() }
        // One-handed (使用者要求的擴充，非韌體): the crown reaches the title bar above the
        // first row, and Double Tap there goes back.
        .modifier(BackTarget(isOn: titleOverride != nil && layer > 0 && layer < NanoCrown.Layer.sheet) {
            if store.currentRoute == .clock, store.clockTab > 0 { store.clockTab -= 1 } else { _ = store.pop() }
        })
    }

    private func bar(title: String) -> some View {
        VStack(spacing: 0) {
            // Black under the line watchOS writes its time on; a clear bar shows its screen.
            Color.black.opacity(look == .clear ? 0 : 1).frame(height: canvas.screenTop)
            ZStack {
                switch look {
                case .silver: Nano6Slice(name: "n6_0007")
                case .black: Color.black
                case .clear: Color.clear
                }
                HStack(spacing: 0) {
                    Spacer()
                    status.frame(width: 21, height: 27)
                    Nano6Battery(isWhite: look != .silver)
                }
                .padding(.trailing, max(5, inset))
                if titleOverride == nil || centred {
                    Text(title).font(.nanoBold(16)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(look == .clear ? 0.45 : 0), radius: 1, y: 1)
                } else {
                    Nano6Line(text: title, font: .nanoBold(17), color: look == .silver ? .black : .white, width: 172)
                        .frame(width: 240 - 2 * max(Nano6Layout.textX, inset), alignment: .leading)
                }
            }
            .frame(width: 240, height: Nano6Layout.titleBar)
        }
        .frame(width: 240)
    }

    /// What is playing (user guide p.7): blue on the silver bar, white on the others.
    @ViewBuilder private var status: some View {
        if store.radio.isPlaying {
            if look == .silver { NanoImage("n6_1296") } else {
                NanoImage("n6_1296").colorMultiply(.white).saturation(0).brightness(0.6)
            }
        } else if store.playback.isPlaying {
            if look == .silver { NanoImage("n6_1044") } else {
                Path { $0.addLines([CGPoint(x: 5, y: 7.5), CGPoint(x: 16.5, y: 13.5), CGPoint(x: 5, y: 19.5)]) }.fill(.white)
            }
        } else if store.playbackElapsed > 0 {
            if look == .silver { NanoImage("n6_1043") } else {
                Path { $0.addRect(CGRect(x: 6, y: 8, width: 4, height: 11)); $0.addRect(CGRect(x: 12, y: 8, width: 4, height: 11)) }.fill(.white)
            }
        } else if store.fitness.isWorkoutActive {
            // The guide's walking sign is a glyph, not a bitmap: this one stands in for it.
            Image(systemName: "shoe.fill").font(.system(size: 12)).foregroundStyle(look == .silver ? Nano6Color.blue : .white)
        }
    }

    private var inset: CGFloat { CGFloat(canvas.cornerInset(y0: 0, y1: Nano6Layout.titleBar)) }

    private func formattedTime(_ date: Date) -> String {
        (store.settings.is24HourTime ? Self.time24 : Self.time12).string(from: date)
    }

    /// Built once: a new formatter every second showed up in Time Profiler.
    private static let time24 = Self.formatter("HH:mm")
    private static let time12 = Self.formatter("h:mm a")
    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.timeZone = .autoupdatingCurrent
        f.dateFormat = format
        return f
    }
}

private struct BackTarget: ViewModifier {
    let isOn: Bool
    let back: () -> Void

    func body(content: Content) -> some View {
        if isOn { content.nanoTarget(NanoCrown.titleBar, press: back) } else { content }
    }
}

/// The green battery bitmaps, from empty (0022) to full (0044), and the white outline
/// the guide shows over dark screens.
private struct Nano6Battery: View {
    let isWhite: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            let device = NanoDevice.current()
            let level = device.batteryLevel < 0 ? 1 : Double(device.batteryLevel)
            if isWhite {
                HStack(spacing: 1) {
                    RoundedRectangle(cornerRadius: 1.5).strokeBorder(.white, lineWidth: 1.2)
                        .overlay(alignment: .leading) { Rectangle().fill(.white).padding(2.2).frame(width: 4.4 + 18.6 * level) }
                        .frame(width: 23, height: 11)
                    Rectangle().fill(.white).frame(width: 1.6, height: 4)
                }
                .frame(width: 26, height: 13)
            } else {
                NanoImage(String(format: "n6_%04d", 22 + Int((level * 22).rounded())))
                    .overlay { if device.batteryState == .charging || device.batteryState == .full { NanoImage("n6_0046") } }
                    .frame(width: 26, height: 13)
            }
        }
        .onAppear { NanoDevice.current().isBatteryMonitoringEnabled = true }
    }
}
