// The station directory belongs to the personal build only (App Review 5.2.3).
#if SELF_EDITION
import Foundation
import NanoOnWatchCore

nonisolated extension RadioBrowser {
    /// Used when server discovery fails. The API documents discovery through
    /// `all.api.radio-browser.info`; these are mirrors listed there over time.
    static let fallbackServers = ["de1.api.radio-browser.info", "de2.api.radio-browser.info",
                                  "fi1.api.radio-browser.info"]
    static let discoveryURL = URL(string: "https://all.api.radio-browser.info/json/servers")!

    static func serverOrder(discovered: [String]) -> [String] {
        serverOrder(discovered: discovered, fallback: fallbackServers)
    }
}
#endif
