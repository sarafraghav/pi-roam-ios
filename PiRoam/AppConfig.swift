import Foundation
import SwiftUI

/// Appearance preference reported by Pi Roam's host bridge (`"system" | "light" | "dark"`).
enum PiAppearance: String {
    case system
    case light
    case dark

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Persisted configuration for which Pi Roam server this wrapper opens and its last route.
@MainActor
final class AppConfig: ObservableObject {
    private enum Keys {
        static let serverURL = "pi.wrapper.serverURL"
        static let lastRoute = "pi.wrapper.lastRoute"
        static let appearance = "pi.wrapper.appearance"
    }

    private let defaults: UserDefaults

    @Published var serverURL: URL? {
        didSet {
            defaults.set(serverURL?.absoluteString, forKey: Keys.serverURL)
        }
    }

    @Published var lastRoute: String {
        didSet {
            defaults.set(lastRoute, forKey: Keys.lastRoute)
        }
    }

    @Published var appearance: PiAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: Keys.appearance)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Keys.serverURL), let url = Self.normalizeServerURL(raw) {
            self.serverURL = url
        } else {
            self.serverURL = nil
        }
        let savedRoute = defaults.string(forKey: Keys.lastRoute) ?? "/"
        self.lastRoute = Self.isValidRouteKey(savedRoute) ? savedRoute : "/"
        self.appearance = PiAppearance(rawValue: defaults.string(forKey: Keys.appearance) ?? "") ?? .system
    }

    /// The initial URL to load on cold start (server origin + last valid route, verified same-origin).
    var startURL: URL? {
        guard let base = serverURL else { return nil }
        guard Self.isValidRouteKey(lastRoute),
              let candidate = URL(string: lastRoute, relativeTo: base)?.absoluteURL,
              Self.isSameOrigin(candidate, base) else {
            return base
        }
        return candidate
    }

    /// Normalizes a user-entered Pi Roam URL to its clean `https://host[:port]` origin (stripping default port 443).
    static func normalizeServerURL(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard var components = URLComponents(string: withScheme),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }

        components.scheme = "https"
        components.host = host
        if components.port == 443 {
            components.port = nil
        }
        components.user = nil
        components.password = nil
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Compares two URLs by scheme, lowercased host, and effective port (`443` for https, `80` for http).
    static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
        guard let schemeA = a.scheme?.lowercased(),
              let schemeB = b.scheme?.lowercased(),
              schemeA == schemeB,
              let hostA = a.host?.lowercased(),
              let hostB = b.host?.lowercased(),
              hostA == hostB else {
            return false
        }
        let defaultPort = (schemeA == "https") ? 443 : (schemeA == "http" ? 80 : nil)
        return (a.port ?? defaultPort) == (b.port ?? defaultPort)
    }

    /// Validates a Pi Roam `route` key per `plugins/host-bridge/spec/schemas.ts`:
    /// operates on Unicode scalars (not grapheme clusters) so combining characters cannot bypass checks.
    static func isValidRouteKey(_ key: String) -> Bool {
        let scalars = Array(key.unicodeScalars)
        guard !scalars.isEmpty,
              scalars.count <= 2_048,
              scalars[0] == "/" else {
            return false
        }
        if scalars.count >= 2 && scalars[1] == "/" {
            return false
        }
        for scalar in scalars {
            let v = scalar.value
            if v <= 0x1F || v == 0x7F || scalar == "\\" || scalar == "#" {
                return false
            }
        }
        let queryIdx = scalars.firstIndex(of: "?") ?? scalars.endIndex
        let pathScalars = scalars[..<queryIdx]
        for segment in pathScalars.split(separator: "/", omittingEmptySubsequences: false) {
            let segmentStr = String(String.UnicodeScalarView(segment))
            guard let decoded = segmentStr.removingPercentEncoding else { return false }
            if decoded == "." || decoded == ".." || decoded.unicodeScalars.contains("\\") {
                return false
            }
        }
        return true
    }

    /// Validates a pasted one-time Pi Roam sign-in link: same origin as server,
    /// path is `/_pi-roam/sign-in/link/` or `/_pi-roam/sign-in/owner/`, and non-empty fragment.
    static func validatedSignInLink(_ raw: String, server: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              isSameOrigin(url, server),
              let fragment = url.fragment,
              !fragment.isEmpty else {
            return nil
        }
        let path = url.path
        let allowedPaths: Set<String> = [
            "/_pi-roam/sign-in/link/",
            "/_pi-roam/sign-in/link",
            "/_pi-roam/sign-in/owner/",
            "/_pi-roam/sign-in/owner",
            "/_pi-roam/invite/",
            "/_pi-roam/invite",
        ]
        guard allowedPaths.contains(path) else { return nil }
        return url
    }

    /// Whether `url` is one of Pi Roam's sign-in or invite link pages (which do not run the `piHost` handshake on error).
    static func isSignInPath(_ url: URL) -> Bool {
        let path = url.path
        return path.hasPrefix("/_pi-roam/sign-in/link")
            || path.hasPrefix("/_pi-roam/sign-in/owner")
            || path.hasPrefix("/_pi-roam/invite")
    }
}
