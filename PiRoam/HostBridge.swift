import CoreFoundation
import Foundation
import OSLog
import WebKit

/// Implements Pi Roam's official `piHost` v1 native bridge (`plugins/host-bridge/spec/README.md`).
///
/// Transport:
/// - Page -> Host: `window.webkit.messageHandlers.piHost.postMessage(message)`
/// - Host -> Page: `window.dispatchEvent(new CustomEvent("pi-host", { detail: message }))`
@MainActor
final class HostBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "piHost"
    static let eventName = "pi-host"
    static let protocolVersion = 1

    private static let logger = Logger(subsystem: "com.exedev.PiRoam", category: "HostBridge")

    struct LayoutValues: Equatable {
        var top: Double = 0
        var right: Double = 0
        var bottom: Double = 0
        var left: Double = 0
        var viewportWidth: Double = 0

        static let zero = LayoutValues()
    }

    var allowedServerURL: (() -> URL?)?
    var onCoverRequested: (() -> Void)?
    var onReady: (() -> Void)?
    var onSignedOut: (() -> Void)?
    var onForeignVersion: (() -> Void)?
    var onAppearanceChanged: ((PiAppearance) -> Void)?
    var onRouteChanged: ((String) -> Void)?

    private weak var webView: WKWebView?
    private var sequence: Int = 0
    private var latestHelloSequence: Int = 0
    private var visitActive = false
    private var visitSignedOut = false
    private var currentLayout: LayoutValues = .zero

    func attach(to webView: WKWebView) {
        self.webView = webView
    }

    /// Spec: at each commit of a new document, cover the page and send a numbered `hello`.
    func handleDocumentCommit() {
        visitActive = true
        onCoverRequested?()
        sendHello()
    }

    /// Pushes updated safe-area insets and viewport width to the page when layout changes.
    func updateLayout(_ raw: LayoutValues) {
        let clamped = LayoutValues(
            top: clampLength(raw.top),
            right: clampLength(raw.right),
            bottom: clampLength(raw.bottom),
            left: clampLength(raw.left),
            viewportWidth: clampLength(raw.viewportWidth)
        )
        guard clamped != currentLayout else { return }
        currentLayout = clamped
        guard visitActive else { return }

        sequence += 1
        send([
            "version": Self.protocolVersion,
            "kind": "values",
            "sequence": sequence,
            "values": valuesPayload(clamped),
        ])
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.handlerName else { return }
        // Only the main frame on the configured Pi origin may speak to the native bridge.
        guard message.frameInfo.isMainFrame else { return }
        guard isAllowedOrigin(message.frameInfo.securityOrigin) else { return }
        handleIncoming(body: message.body)
    }

    // MARK: - Incoming message validation (closed objects per schemas.ts)

    private func handleIncoming(body: Any) {
        guard let dict = body as? [String: Any],
              let version = strictInt(dict["version"]),
              let kind = dict["kind"] as? String else {
            return
        }

        // Foreign protocol version on `hello`: end visit and notify host.
        if version != Self.protocolVersion {
            if kind == "hello" {
                visitActive = false
                onForeignVersion?()
            }
            return
        }

        switch kind {
        case "hello":
            guard Set(dict.keys) == Set(["version", "kind", "appearance"]),
                  let raw = dict["appearance"] as? String,
                  let pref = PiAppearance(rawValue: raw) else {
                Self.logger.warning("Ignored malformed piHost hello message")
                return
            }
            onAppearanceChanged?(pref)
            visitActive = true
            onCoverRequested?()
            sendHello()

        case "ready":
            guard visitActive,
                  !visitSignedOut,
                  Set(dict.keys) == Set(["version", "kind", "sequence"]),
                  let seq = strictInt(dict["sequence"]),
                  seq >= latestHelloSequence else {
                return
            }
            onReady?()

        case "signedOut":
            guard visitActive,
                  Set(dict.keys) == Set(["version", "kind", "sequence"]),
                  let seq = strictInt(dict["sequence"]),
                  seq >= latestHelloSequence else {
                return
            }
            visitSignedOut = true
            onSignedOut?()

        case "appearance":
            guard visitActive,
                  Set(dict.keys) == Set(["version", "kind", "preference"]),
                  let raw = dict["preference"] as? String,
                  let pref = PiAppearance(rawValue: raw) else {
                Self.logger.warning("Ignored malformed piHost appearance message")
                return
            }
            onAppearanceChanged?(pref)

        case "route":
            guard visitActive,
                  Set(dict.keys) == Set(["version", "kind", "key", "title", "entry"]),
                  let key = dict["key"] as? String,
                  AppConfig.isValidRouteKey(key),
                  let title = dict["title"] as? String,
                  title.unicodeScalars.count <= 256,
                  let entry = dict["entry"] as? String,
                  entry == "push" || entry == "replace" else {
                Self.logger.warning("Ignored malformed piHost route message")
                return
            }
            onRouteChanged?(key)

        case "bye":
            guard Set(dict.keys) == Set(["version", "kind"]) else { return }
            visitActive = false
            visitSignedOut = false
            onCoverRequested?()

        default:
            // Unknown message kinds are ignored quietly per the host-bridge v1 spec.
            break
        }
    }

    // MARK: - Outgoing messages

    private func sendHello() {
        visitSignedOut = false
        sequence += 1
        latestHelloSequence = sequence
        send([
            "version": Self.protocolVersion,
            "kind": "hello",
            "sequence": sequence,
            "values": valuesPayload(currentLayout),
            "capabilities": ["route", "signIn"],
        ])
    }

    /// Computes Pi Roam's `Values` payload:
    /// - `titlebarArea.y` = top safe-area inset (keeps top bar below Dynamic Island / notch)
    /// - `titlebarArea.width` = usable width between horizontal safe areas (height 48 on phone, 44 on iPad/desktop)
    /// - `titlebarAreaInsetRight` = right safe-area inset
    private func valuesPayload(_ layout: LayoutValues) -> [String: Any] {
        let usableWidth = max(0, layout.viewportWidth - layout.left - layout.right)
        let barHeight: Double = layout.viewportWidth >= 768 ? 44 : 48
        return [
            "insets": [
                "top": layout.top,
                "right": layout.right,
                "bottom": layout.bottom,
                "left": layout.left,
            ],
            "titlebarArea": [
                "x": layout.left,
                "y": layout.top,
                "width": usableWidth,
                "height": barHeight,
            ],
            "titlebarAreaInsetRight": layout.right,
            "regions": [] as [[String: Any]],
        ]
    }

    private func send(_ payload: [String: Any]) {
        guard let webView else { return }
        let body = "window.dispatchEvent(new CustomEvent(name, { detail: msg }));"
        webView.callAsyncJavaScript(
            body,
            arguments: ["name": Self.eventName, "msg": payload],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    // MARK: - Helpers

    private func isAllowedOrigin(_ origin: WKSecurityOrigin) -> Bool {
        guard let server = allowedServerURL?(),
              let serverScheme = server.scheme?.lowercased(),
              let serverHost = server.host?.lowercased() else {
            return false
        }
        guard origin.protocol.lowercased() == serverScheme,
              origin.host.lowercased() == serverHost else {
            return false
        }
        let defaultPort = (serverScheme == "https") ? 443 : 80
        let serverPort = server.port ?? defaultPort
        let originPort = origin.port == 0 ? defaultPort : origin.port
        return originPort == serverPort
    }

    /// Rejects booleans bridged as `NSNumber` (so `version: true` is never accepted as `1`).
    private func strictInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        let dbl = num.doubleValue
        guard dbl.isFinite, dbl.rounded() == dbl else { return nil }
        return Int(exactly: dbl)
    }

    private func clampLength(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 100_000)
    }
}
