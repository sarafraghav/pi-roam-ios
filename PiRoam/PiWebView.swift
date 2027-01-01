import SwiftUI
import WebKit

/// Thin SwiftUI bridge around the single long-lived `PiHostWebView` owned by `WebViewStore`.
/// Safe-area and viewport changes are pushed directly from `PiHostWebView`'s UIKit overrides.
struct PiWebView: UIViewRepresentable {
    let store: WebViewStore

    func makeUIView(context: Context) -> PiHostWebView {
        store.webView
    }

    func updateUIView(_ uiView: PiHostWebView, context: Context) {}
}
