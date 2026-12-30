import NanoOnWatchCore
import SwiftUI

// 組合鍵（補充 2）：使用者要求的擴充（非韌體）。
// Uses only the existing nano 7 settings rows and text (no new artwork).

struct Nano7ComboKeyScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    @State private var store = ComboKeyHeadphoneStore.shared
    @State private var shareItem: ComboKeyShareItem?

    private var text: Nano7SettingsText { Nano7SettingsText(language: Nano7Assets.shared.language) }

    var body: some View {
        Nano7GroupedScreen(title: text.comboKey, playback: playback) {
            if store.headphones.isEmpty {
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: text.noHeadphones, subtitle: text.maxHeadphonesText, accessory: .none), nil),
                ], router: router)
            } else {
                Nano7Group(rows: store.headphones.enumerated().map { index, headphone in
                    (Nano7GroupedRowContent(title: headphone.name,
                                            subtitle: text.slotSubtitle(slot: index + 1, mode: text.modeName(headphone.mode))),
                     { router.push(.comboKeyHeadphone(headphone.id)) })
                }, router: router)
            }
            Nano7GroupHeader(text: text.pressesHeader)
            Nano7Group(rows: text.pressRows.map { row in
                (Nano7GroupedRowContent(title: row.press, subtitle: row.action, accessory: .none), nil)
            }, router: router)
            Nano7Group(rows: [
                (Nano7GroupedRowContent(title: text.addToShortcuts, accessory: .none, centred: true),
                 {
                     if let url = ComboKeyShortcut.templateURL() {
                         shareItem = ComboKeyShareItem(url: url)
                     }
                 }),
            ], router: router)
            VStack(spacing: 6) {
                if store.headphones.isEmpty {
                    Text(text.comboEmptyHint)
                }
                Text(text.comboPauseNote)
                Text(text.comboImportNote)
                Text(text.comboSlotZeroNote)
            }
            .nano7Text(bold: false, size: 13, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
            .multilineTextAlignment(.center)
            .frame(width: 216)
        }
        .onAppear { store.rememberCurrentRoute() }
        .sheet(item: $shareItem) { item in
            ComboKeyShareSheet(url: item.url)
        }
    }
}

struct Nano7ComboKeyHeadphoneScreen: View {
    let router: Nano7Router
    let playback: PlayerPlayback
    let id: String
    @State private var store = ComboKeyHeadphoneStore.shared

    private var text: Nano7SettingsText { Nano7SettingsText(language: Nano7Assets.shared.language) }

    var body: some View {
        let index = store.headphones.firstIndex(where: { $0.id == id })
        let headphone = index.map { store.headphones[$0] }
        Nano7GroupedScreen(title: headphone?.name ?? text.comboKey, playback: playback) {
            if let headphone, let index {
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: text.currentMode,
                                            subtitle: text.modeName(headphone.mode),
                                            accessory: .none), nil),
                ], router: router)
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: text.moveUp, accessory: .none, centred: true,
                                            enabled: index > 0),
                     { store.moveUp(id: headphone.id) }),
                    (Nano7GroupedRowContent(title: text.moveDown, accessory: .none, centred: true,
                                            enabled: index < store.headphones.count - 1),
                     { store.moveDown(id: headphone.id) }),
                ], router: router)
                Nano7Group(rows: [
                    (Nano7GroupedRowContent(title: text.delete, accessory: .none, centred: true), {
                        store.remove(id: headphone.id)
                        router.back()
                    }),
                ], router: router)
                Text(text.slotSubtitle(slot: index + 1, mode: text.modeName(headphone.mode)))
                    .nano7Text(bold: false, size: 15, color: Color(red: 0.42, green: 0.46, blue: 0.53), shadow: .white)
                    .multilineTextAlignment(.center)
                    .frame(width: 216)
            }
        }
    }
}
