import Foundation

/// A link to a session for other apps: `herdr-mac://terminal/t7`, or `herdr-mac://terminal/rohan/t7`
/// for another machine's: the terminal's address in herdr-core, which an app talking to the
/// core knows already.
public enum SessionLink {
    public static func url(scheme: String, terminal address: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = "terminal"
        parts.path = "/" + address
        return parts.url
    }

    /// The terminal a link names; nil for anything else.
    public static func terminal(in url: URL, scheme: String) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == scheme, parts.host == "terminal" else { return nil }
        let address = String(parts.path.drop { $0 == "/" })
        return address.isEmpty ? nil : address
    }
}
