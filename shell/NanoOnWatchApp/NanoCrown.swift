import NanoOnWatchCore
import Observation
import SwiftUI
#if os(watchOS)
import WatchKit
#else
import UIKit
#endif

/// 使用者要求的擴充（非韌體）：單手操作。The Digital Crown is the wheel and the Double
/// Tap gesture the centre button. Turning the crown brings up the nano 6's own VoiceOver
/// cursor (user guide, "VoiceOver": the selected item is enclosed in a black rectangle),
/// without VoiceOver; a touch puts it away. On screens with a value or a list of their
/// own (`nanoDial`) the crown changes that instead.
@MainActor
@Observable
final class NanoCrown {
    struct Target {
        /// The view that placed it: a lazy list may draw the item anew before the old view goes.
        var owner: UUID
        var layer: Int
        var label: String
        var frame: CGRect
        /// The list the item scrolls with; nil for one that stays put.
        var scroller: NanoListScroller?
        var press: () -> Void
    }

    struct Dial {
        var layer: Int
        var turn: (Int) -> Void
    }

    /// Layers: the Home screen is 0, a screen its depth in the stack, and what lies
    /// over the screens is higher.
    enum Layer {
        static let sheet = 500, hint = 1000, passcode = 1001, menu = 1002, alert = 1003, system = 1005
    }

    /// A list scrolled by a finger has taken the crown: it is switched off for a moment.
    private(set) var isReclaiming = false
    func reclaim() {
        guard !isUsed else { return }
        takeBack()
    }

    /// The pages of the Home screen came to rest after the crown turned them.
    func takeBack() {
        guard !isReclaiming else { return }
        isReclaiming = true
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            isReclaiming = false
        }
    }

    /// The layer on top of everything else (`RootView` sets it from the store).
    var rootLayer = 0 { didSet { if rootLayer != oldValue { layerChanged() } } }
    /// Sheets a screen shows over itself.
    private var sheets: [UUID: Int] = [:]
    var activeLayer: Int { max(rootLayer, sheets.values.max() ?? 0) }

    private(set) var selected: AnyHashable?
    /// The selected item's place on the canvas.
    private(set) var frame: CGRect = .zero
    var label: String { selected.flatMap { targets[$0]?.label } ?? "" }

    @ObservationIgnored private var targets: [AnyHashable: Target] = [:]
    @ObservationIgnored private var dials: [UUID: Dial] = [:]
    /// The crown was turned since the last touch: the cursor stays from screen to screen.
    /// The lists then do not scroll by themselves: a list that has been scrolled once takes
    /// the crown away from the cursor.
    private(set) var isUsed = false
    @ObservationIgnored private var pressing = false
    @ObservationIgnored private var justPressed = false
    @ObservationIgnored private var steppedAt = Date.distantPast
    /// The label last opened on each layer, to come back to.
    @ObservationIgnored private var opened: [Int: String] = [:]
    @ObservationIgnored private var offsets: [Int: Double] = [:]
    @ObservationIgnored private var settling: Task<Void, Never>?
    /// The Home screen lays out every page itself.
    @ObservationIgnored var turnHome: ((Int) -> AnyHashable?)?

    /// A finger is on something that slides sideways itself: the swipe back leaves it alone.
    @ObservationIgnored var swipeKeptAt = Date.distantPast
    var keepsSwipe: Bool { Date().timeIntervalSince(swipeKeptAt) < 0.3 }

    // MARK: Items

    func place(_ key: AnyHashable, _ target: Target) {
        targets[key] = target
        if key == selected { frame = target.frame }
    }

    func remove(_ key: AnyHashable, owner: UUID) {
        guard targets[key]?.owner == owner else { return }
        targets[key] = nil
        if key == selected { selected = nil }
    }

    func addDial(_ id: UUID, _ dial: Dial) { dials[id] = dial }
    func removeDial(_ id: UUID) { dials[id] = nil }

    func addSheet(_ id: UUID, _ layer: Int) { sheets[id] = layer; layerChanged() }
    func removeSheet(_ id: UUID) { sheets[id] = nil; layerChanged() }

    /// Items on the top layer, in reading order.
    private var items: [(key: AnyHashable, target: Target)] {
        targets.filter { $0.value.layer == activeLayer && $0.value.frame.width > 0 }
            .map { ($0.key, $0.value) }
            .sorted {
                let a = $0.1.frame, b = $1.1.frame
                return abs(a.midY - b.midY) > 4 ? a.midY < b.midY : a.minX < b.minX
            }
    }

    // MARK: Turning and pressing

    func turn(_ steps: Int) {
        guard steps != 0 else { return }
        if !isUsed { isUsed = true }
        if let dial = dials.values.filter({ $0.layer == activeLayer }).first { return dial.turn(steps) }
        if activeLayer == 0, let turnHome {
            if let key = turnHome(selected == nil ? 0 : steps) { select(key) }
            return
        }
        guard selected != nil else { return selectFirst() }
        // A long list: turned fast, each step takes more rows (never more than are drawn).
        let now = Date(), gap = now.timeIntervalSince(steppedAt) / Double(abs(steps))
        steppedAt = now
        let stride = gap < 0.045 ? 3 : gap < 0.08 ? 2 : 1
        for _ in 0..<min(abs(steps) * stride, 40) { step(steps > 0 ? 1 : -1) }
    }

    /// Double Tap: the selected item.
    func press() {
        guard let selected, let target = targets[selected] else { return }
        opened[target.layer] = target.label
        pressing = true
        justPressed = true
        target.press()
        pressing = false
        Task { try? await Task.sleep(for: .milliseconds(300)); justPressed = false }
    }

    /// A tap or a drag puts the cursor away, after what is under it has acted.
    func tapped() {
        Task { if !justPressed { touched() }; justPressed = false }
    }

    /// A finger on the screen puts the cursor away.
    func touched() {
        guard !pressing, isUsed || selected != nil else { return }
        isUsed = false
        selected = nil
        opened = [:]
    }

    private func step(_ by: Int) {
        let items = items
        guard let selected, let i = items.firstIndex(where: { $0.key == selected }) else { return selectFirst() }
        let next = i + by
        let scroller = items[i].target.scroller
        if items.indices.contains(next) {
            let target = items[next].target
            // The title bar is above the first row only when the list is at its top.
            if by < 0, target.scroller == nil, let scroller, scroller.offset > 1 {
                scroller.scroll(by: -44)
                return
            }
            select(items[next].key)
        } else if by > 0 {
            // Rows a long list has not drawn yet.
            scroller?.scroll(by: 44)
        }
    }

    private func selectFirst() {
        let items = items
        let visible = items.first { item in
            guard let scroller = item.target.scroller else { return false }
            return item.target.frame.minY >= scroller.viewport.minY - 1
        }
        guard let pick = visible ?? items.first(where: { $0.target.label != Self.titleBar }) ?? items.first else { return }
        select(pick.key)
    }

    private func select(_ key: AnyHashable) {
        selected = key
        guard let target = targets[key] else { return }
        frame = target.frame
        target.scroller?.reveal(target.frame)
    }

    /// The label the title bar registers with: selected last, never first.
    static let titleBar = "\u{0}title"

    // MARK: Screens

    private func layerChanged() {
        selected = nil
        settling?.cancel()
        let layer = activeLayer
        // A screen opened anew starts at its top.
        opened = opened.filter { $0.key <= layer }
        guard isUsed, dials.values.allSatisfy({ $0.layer != layer }) else { return }
        // One-handed use goes on: the new screen shows the cursor once it has slid in.
        settling = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled, isUsed, selected == nil, activeLayer == layer,
                  dials.values.allSatisfy({ $0.layer != layer }) else { return }
            if layer == 0 {
                if let key = turnHome?(0) { select(key) }
            } else if let label = opened[layer], let item = items.first(where: { $0.target.label == label }) {
                select(item.key)
            } else {
                selectFirst()
            }
        }
    }

    /// How far down a screen's list was when a deeper screen covered it: going back
    /// finds it there.
    func keepOffset(_ y: Double, layer: Int) { offsets[layer] = y }
    func offset(layer: Int) -> Double? { offsets[layer] }
    func stackChanged(depth: Int) { offsets = offsets.filter { $0.key <= depth } }
}

extension EnvironmentValues {
    @Entry var nanoCrown: NanoCrown? = nil
    @Entry var nanoLayer = 0
}

/// An item the cursor can stand on.
private struct NanoTarget: ViewModifier {
    let label: String
    let key: AnyHashable?
    let press: () -> Void
    @State private var id = UUID()
    @State private var frame: CGRect = .zero
    @Environment(\.nanoCrown) private var crown
    @Environment(\.nanoLayer) private var layer
    @Environment(\.nanoListScroller) private var scroller
    @Environment(\.nanoCanvas) private var canvas

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { [scale = canvas.scale] g in
                let shown = g.frame(in: .named(NanoCanvasSpace.name))
                // Inside a TabView page the frame comes back with the canvas scale applied.
                guard g.size.width > 0, abs(shown.width / g.size.width - scale) < 0.01 else { return shown }
                return CGRect(x: shown.minX / scale, y: shown.minY / scale, width: g.size.width, height: g.size.height)
            } action: {
                frame = $0
                place()
            }
            // The action holds what the row shows now, so it is renewed with the row.
            .onChange(of: label) { place() }
            .onDisappear { crown?.remove(key ?? AnyHashable(id), owner: id) }
    }

    private func place() {
        crown?.place(key ?? AnyHashable(id),
                     .init(owner: id, layer: layer, label: label, frame: frame,
                           scroller: label == NanoCrown.titleBar ? nil : scroller, press: press))
    }
}

/// The crown changes a value or scrolls a list of the screen's own.
private struct NanoDial: ViewModifier {
    let isOn: Bool
    let turn: (Int) -> Void
    @State private var id = UUID()
    @Environment(\.nanoCrown) private var crown
    @Environment(\.nanoLayer) private var layer

    func body(content: Content) -> some View {
        content
            .onChange(of: isOn, initial: true) { _, on in
                on ? crown?.addDial(id, .init(layer: layer, turn: turn)) : crown?.removeDial(id)
            }
            .onDisappear { crown?.removeDial(id) }
    }
}

/// Something a screen shows over itself, with items of its own.
private struct NanoSheetLayer: ViewModifier {
    let layer: Int
    @State private var id = UUID()
    @Environment(\.nanoCrown) private var crown

    func body(content: Content) -> some View {
        content
            .environment(\.nanoLayer, layer)
            .onAppear { crown?.addSheet(id, layer) }
            .onDisappear { crown?.removeSheet(id) }
    }
}

/// The button Double Tap presses on this screen, unless something lies over it.
private struct NanoPrimaryAction: ViewModifier {
    let isOn: Bool
    @Environment(\.nanoCrown) private var crown
    @Environment(\.nanoLayer) private var layer

    func body(content: Content) -> some View {
        #if os(watchOS)
        content.handGestureShortcut(.primaryAction, isEnabled: isOn && (crown?.activeLayer ?? layer) == layer)
        #else
        content
        #endif
    }
}

extension View {
    func nanoTarget(_ label: String, key: AnyHashable? = nil, press: @escaping () -> Void) -> some View {
        modifier(NanoTarget(label: label, key: key, press: press))
    }

    func nanoDial(_ isOn: Bool = true, turn: @escaping (Int) -> Void) -> some View {
        modifier(NanoDial(isOn: isOn, turn: turn))
    }

    func nanoSheetLayer(_ layer: Int = NanoCrown.Layer.sheet) -> some View { modifier(NanoSheetLayer(layer: layer)) }

    func nanoPrimaryAction(_ isOn: Bool = true) -> some View { modifier(NanoPrimaryAction(isOn: isOn)) }
}

private struct NanoKeepsSwipe: ViewModifier {
    let isOn: Bool
    @Environment(\.nanoCrown) private var crown
    func body(content: Content) -> some View {
        content.simultaneousGesture(DragGesture(minimumDistance: 1).onChanged { _ in if isOn { crown?.swipeKeptAt = Date() } })
    }
}

extension View {
    /// A drag that starts here does not go back a screen.
    func nanoKeepsSwipe(_ isOn: Bool = true) -> some View { modifier(NanoKeepsSwipe(isOn: isOn)) }

    /// Double Tap on a screen without a button for it.
    func nanoPress(_ isOn: Bool = true, _ action: @escaping () -> Void) -> some View {
        background {
            if isOn {
                Button(action: action) { Color.clear }
                    .buttonStyle(.plain)
                    .nanoPrimaryAction()
                    .accessibilityHidden(true)
            }
        }
    }

    /// The picture turns to the person across when the wrist turns over (使用者要求的
    /// 擴充，非韌體; it takes the place of the nano's two-finger rotation).
    func nanoTurnsWithWrist(_ isOn: Bool = true) -> some View {
        #if os(watchOS)
        onChange(of: isOn, initial: true) { _, on in WKApplication.shared().isAutorotating = on }
            .onDisappear { WKApplication.shared().isAutorotating = false }
        #else
        self
        #endif
    }
}

/// The cursor, drawn over the whole canvas, and the crown that moves it.
struct NanoCrownLayer: ViewModifier {
    let crown: NanoCrown
    @State private var angle = 0.0
    @FocusState private var hasCrown: Bool

    func body(content: Content) -> some View {
        #if os(watchOS)
        content
            .overlay(alignment: .topLeading) {
                if crown.selected != nil { cursor }
            }
            // Apart from the lists: as their ancestor it would share the crown with them.
            .overlay {
                Color.clear
                    .focusable()
                    .focused($hasCrown)
                    .focusEffectDisabled()
                    .digitalCrownRotation(detent: $angle, from: -500, through: 500, by: 1,
                                          sensitivity: .medium, isContinuous: true, isHapticFeedbackEnabled: true)
                    .onAppear { hasCrown = true }
                    .allowsHitTesting(false)
            }
            .onChange(of: angle) { old, new in crown.turn(Int(new.rounded()) - Int(old.rounded())) }
            .onChange(of: crown.activeLayer) { hasCrown = true }
            .onChange(of: crown.isReclaiming) { _, reclaims in hasCrown = !reclaims }
            // Leaving a page of the Home screen takes the crown along.
            .onChange(of: hasCrown) { _, has in
                guard !has, !crown.isReclaiming else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    hasCrown = true
                }
            }
        #else
        content
        #endif
    }

    /// The black rectangle of the guide. This recreation's lists are dark, so a hair of
    /// white outside keeps it visible; the original's width and corners are not measured.
    private var cursor: some View {
        Button { crown.press() } label: {
            Rectangle()
                .strokeBorder(.white.opacity(0.9), lineWidth: 1)
                .overlay { Rectangle().inset(by: 1).strokeBorder(.black, lineWidth: 3) }
                .overlay { Rectangle().inset(by: 4).strokeBorder(.white.opacity(0.9), lineWidth: 0.5) }
                // Only the frame itself takes a touch: a finger inside it presses, holds and
                // scrolls the item below. (Double Tap needs a control that can be touched.)
                .contentShape(.interaction, Rectangle().inset(by: 2).stroke(lineWidth: 5))
        }
        .buttonStyle(.plain)
        #if os(watchOS)
        .handGestureShortcut(.primaryAction)
        #endif
        .frame(width: crown.frame.width, height: crown.frame.height)
        .offset(x: crown.frame.minX, y: crown.frame.minY)
        .accessibilityLabel(Text(crown.label))
        .accessibilityIdentifier("nanoCursor")
    }
}
