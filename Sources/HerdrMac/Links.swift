import Foundation
import HerdrCore

/// Session links (`SessionLink`): opening one shows that terminal, as a clicked notification
/// does. ContentView takes them (`onOpenURL`), in the window in front; SwiftUI opens one first
/// when a link launches the app.
@MainActor
enum Links {
    /// Debug builds answer to a scheme of their own, as they have a bundle id of their own.
    #if DEBUG
    static let scheme = "herdr-mac-debug"
    #else
    static let scheme = "herdr-mac"
    #endif

    /// A terminal a link asked for that isn't here yet: on launch the link comes before the
    /// terminals, and one another app just started may not be known yet.
    static var wanted: String?

    static func url(terminal address: String) -> URL? { SessionLink.url(scheme: scheme, terminal: address) }
}
