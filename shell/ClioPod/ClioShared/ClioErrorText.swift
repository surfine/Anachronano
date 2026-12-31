import Foundation

extension Error {
    /// What went wrong with a connection, in words that say what to do. The
    /// system's own text names protocols ("a TLS error…").
    var clioText: String {
        guard (self as NSError).domain == NSURLErrorDomain else { return localizedDescription }
        switch (self as NSError).code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
            return String(localized: "You're offline. Connect to the internet and try again.")
        default:
            return String(localized: "Couldn't connect. Try again in a moment.")
        }
    }
}
