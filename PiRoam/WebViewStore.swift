import Combine
import Foundation
import OSLog
import UIKit
import WebKit

/// Single source of truth for the wrapper's UI state (eliminates overlapping boolean flags).
enum AppState: Equatable {
    case unconfigured
    case loading
    case ready
    case signedOut
    case signingIn
    case failed(String)
}

/// `WKWebView` subclass that reliably reports safe-area and viewport width changes
/// on initial mount, orientation change, and iPad split-view resize.
@MainActor
final class PiHostWebView: WKWebView {
    var onLayoutChanged: ((HostBridge.LayoutValues) -> Void)?

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        emitLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        emitLayout()
    }

    private func emitLayout() {
        guard window != nil, bounds.width > 0 else { return }
        onLayoutChanged?(
            HostBridge.LayoutValues(
                top: Double(safeAreaInsets.top),
                right: Double(safeAreaInsets.right),
                bottom: Double(safeAreaInsets.bottom),
                left: Double(safeAreaInsets.left),
                viewportWidth: Double(bounds.width)
            )
        )
    }
}

/// Owns the single long-lived `WKWebView`, official `piHost` bridge, download handling,
/// timeout/crash recovery, and encrypted last-screen snapshot.
@MainActor
final class WebViewStore: NSObject, ObservableObject {
    @Published private(set) var state: AppState = .unconfigured
    @Published private(set) var launchSnapshot: UIImage?
    @Published var downloadedFileURL: URL?

    let webView: PiHostWebView
    let bridge: HostBridge

    private let config: AppConfig
    private let snapshotURL: URL
    private var snapshotGeneration: Int = 0
    private var loadTimeoutTask: Task<Void, Never>?
    private var pendingSignInURL: URL?
    private var crashTimestamps: [Date] = []
    private var pendingCrashReload = false
    private var isForeground = true
    private var lastResponseWasProxyAuth = false
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]
    #if DEBUG
    private var e2eFlowStarted = false
    #endif

    private static let logger = Logger(subsystem: "com.exedev.PiRoam", category: "WebViewStore")
    private static let loadTimeoutSeconds: UInt64 = 15
    private static let maxCrashReloads = 3
    private static let crashWindowSeconds: TimeInterval = 60

    init(config: AppConfig) {
        self.config = config
        self.bridge = HostBridge()

        let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.snapshotURL = cachesDir.appendingPathComponent("pi-roam-last-frame.jpg")

        let webConfig = WKWebViewConfiguration()
        webConfig.websiteDataStore = .default()
        webConfig.allowsInlineMediaPlayback = true
        webConfig.mediaTypesRequiringUserActionForPlayback = []
        webConfig.defaultWebpagePreferences.allowsContentJavaScript = true

        let contentController = WKUserContentController()
        contentController.add(bridge, name: HostBridge.handlerName)
        webConfig.userContentController = contentController

        let wv = PiHostWebView(frame: .zero, configuration: webConfig)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        // Disable Safari's edge swipe-back so swiping from the left edge opens Pi Roam's chat rail drawer.
        wv.allowsBackForwardNavigationGestures = false
        self.webView = wv

        super.init()

        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.onLayoutChanged = { [weak bridge] values in
            bridge?.updateLayout(values)
        }

        bridge.attach(to: wv)
        bridge.allowedServerURL = { [weak config] in config?.serverURL }
        wireBridgeCallbacks()
        loadSavedSnapshot()

        if config.serverURL != nil {
            state = .loading
        }
    }

    func startIfConfigured() {
        #if DEBUG
        if let debugInvite = UserDefaults.standard.string(forKey: "pi.debug.signInURL"),
           !debugInvite.isEmpty,
           config.serverURL != nil {
            UserDefaults.standard.removeObject(forKey: "pi.debug.signInURL")
            if openSignInLink(debugInvite) {
                return
            }
        }
        #endif
        guard let target = config.startURL else {
            state = .unconfigured
            return
        }
        crashTimestamps.removeAll()
        beginLoading(url: target)
    }

    func reload() {
        guard let target = config.startURL else {
            state = .unconfigured
            return
        }
        crashTimestamps.removeAll()
        beginLoading(url: target)
    }

    /// Loads a validated one-time Pi Roam sign-in link.
    /// Navigates through `about:blank` first so retrying a second link always re-executes the link page script.
    func openSignInLink(_ rawLink: String) -> Bool {
        guard let server = config.serverURL,
              let url = AppConfig.validatedSignInLink(rawLink, server: server) else {
            return false
        }
        cancelTimeout()
        pendingSignInURL = url
        state = .loading
        webView.load(URLRequest(url: URL(string: "about:blank")!))
        return true
    }

    /// Signs out / clears all WebKit storage for this single-Pi wrapper and optionally switches servers.
    func clearOriginDataAndReset(newServer: URL? = nil) {
        cancelTimeout()
        clearSnapshot()

        if let newServer {
            config.serverURL = newServer
            config.lastRoute = "/"
        }

        let dataStore = webView.configuration.websiteDataStore
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        dataStore.removeData(ofTypes: types, modifiedSince: .distantPast) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.config.serverURL != nil {
                    self.reload()
                } else {
                    self.state = .unconfigured
                }
            }
        }
    }

    func handleSceneActive() {
        isForeground = true
        if pendingCrashReload {
            pendingCrashReload = false
            reload()
        } else if case .failed = state {
            reload()
        }
    }

    func handleSceneBackground() {
        isForeground = false
        captureSnapshotInBackground()
    }

    func clearSnapshot() {
        snapshotGeneration += 1
        launchSnapshot = nil
        try? FileManager.default.removeItem(at: snapshotURL)
    }

    // MARK: - Private helpers

    private func beginLoading(url: URL) {
        pendingSignInURL = nil
        state = .loading
        armLoadTimeout()
        webView.load(URLRequest(url: url))
    }

    private func armLoadTimeout() {
        cancelTimeout()
        loadTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.loadTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            if self.state == .loading {
                self.state = .failed("Timed out waiting for Pi Roam to respond.")
            }
        }
    }

    private func cancelTimeout() {
        loadTimeoutTask?.cancel()
        loadTimeoutTask = nil
    }

    private func captureSnapshotInBackground() {
        guard state == .ready, webView.bounds.width > 0, webView.bounds.height > 0 else { return }
        let gen = snapshotGeneration
        let targetURL = snapshotURL
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: "PiRoamSnapshot")

        webView.takeSnapshot(with: WKSnapshotConfiguration()) { [weak self] image, _ in
            guard let self, let image, self.snapshotGeneration == gen else {
                UIApplication.shared.endBackgroundTask(bgTask)
                return
            }
            self.launchSnapshot = image
            Task.detached(priority: .utility) {
                if let jpeg = image.jpegData(compressionQuality: 0.75) {
                    try? jpeg.write(to: targetURL, options: [.atomic, .completeFileProtection])
                }
                await MainActor.run {
                    UIApplication.shared.endBackgroundTask(bgTask)
                }
            }
        }
    }

    private func loadSavedSnapshot() {
        guard let data = try? Data(contentsOf: snapshotURL),
              let image = UIImage(data: data) else {
            return
        }
        launchSnapshot = image
    }

    private func wireBridgeCallbacks() {
        bridge.onCoverRequested = { [weak self] in
            guard let self else { return }
            if self.state == .ready || self.state == .signingIn {
                self.state = .loading
                self.armLoadTimeout()
            }
        }
        bridge.onReady = { [weak self] in
            guard let self else { return }
            self.cancelTimeout()
            self.state = .ready
            #if DEBUG
            self.maybeStartE2EFlow()
            #endif
        }
        bridge.onSignedOut = { [weak self] in
            guard let self else { return }
            self.cancelTimeout()
            self.clearSnapshot()
            self.state = .signedOut
        }
        bridge.onForeignVersion = { [weak self] in
            guard let self else { return }
            self.cancelTimeout()
            self.state = .failed("This app version is incompatible with your Pi Roam server. Please update the app.")
        }
        bridge.onAppearanceChanged = { [weak self] pref in
            self?.config.appearance = pref
        }
        bridge.onRouteChanged = { [weak self] key in
            self?.config.lastRoute = key
        }
    }

    private func isSameOrigin(_ url: URL) -> Bool {
        guard let server = config.serverURL else { return false }
        return AppConfig.isSameOrigin(url, server)
    }

    @discardableResult
    private func presentAlert(_ alert: UIAlertController) -> Bool {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.keyWindow?.rootViewController else {
            return false
        }
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }
        top.present(alert, animated: true)
        return true
    }
}

// MARK: - WKNavigationDelegate

extension WebViewStore: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .cancel }

        // Allow subframe navigations (e.g., sandboxed HTML widget iframes).
        if let target = navigationAction.targetFrame, !target.isMainFrame {
            return .allow
        }

        // Allow `about:blank` used to reset the sign-in link page between retries.
        if url.absoluteString == "about:blank" {
            return .allow
        }

        if navigationAction.shouldPerformDownload {
            return .download
        }

        if isSameOrigin(url) {
            return .allow
        }

        // Only open user-clicked external links in Safari; allow non-link redirects (e.g. SSO proxies like exe.dev / Cloudflare Access)
        // to complete inside the WebView so the user can sign into their proxy and return to Pi Roam.
        let scheme = url.scheme?.lowercased()
        if navigationAction.navigationType == .linkActivated {
            if scheme == "https" || scheme == "http" || scheme == "mailto" || scheme == "tel" {
                await UIApplication.shared.open(url)
            }
            return .cancel
        }
        if scheme == "https" {
            return .allow
        }
        return .cancel
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse
    ) async -> WKNavigationResponsePolicy {
        guard navigationResponse.isForMainFrame else { return .allow }
        lastResponseWasProxyAuth = false
        if let http = navigationResponse.response as? HTTPURLResponse, http.statusCode >= 400 {
            // Allow HTML 401 responses (e.g. SSO reverse proxies like exe.dev / Cloudflare Access)
            // so the user can sign into their proxy inside the app.
            let isHTML = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/html")
            if http.statusCode == 401 && isHTML {
                lastResponseWasProxyAuth = true
                return .allow
            }
            cancelTimeout()
            state = .failed("Server returned HTTP \(http.statusCode).")
            return .cancel
        }
        if !navigationResponse.canShowMIMEType {
            return .download
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let url = webView.url, url.absoluteString != "about:blank" else { return }
        if isSameOrigin(url) && !AppConfig.isSignInPath(url) && !lastResponseWasProxyAuth {
            bridge.handleDocumentCommit()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url else { return }
        Self.logger.info("didFinish: \(url.host ?? "none", privacy: .public)\(url.path, privacy: .public)")
        if url.absoluteString == "about:blank", let nextSignIn = pendingSignInURL {
            pendingSignInURL = nil
            armLoadTimeout()
            webView.load(URLRequest(url: nextSignIn))
            return
        }
        // Sign-in link pages, HTML 401 proxy auth pages (e.g. exe.dev), or external SSO login pages
        // do not speak `piHost` — uncover so the user can sign in.
        if lastResponseWasProxyAuth
            || (isSameOrigin(url) && AppConfig.isSignInPath(url))
            || (!isSameOrigin(url) && url.scheme?.lowercased() == "https") {
            cancelTimeout()
            state = .signingIn
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "pi.debug.autoRedeemInvite"),
               isSameOrigin(url),
               url.path.hasPrefix("/_pi-roam/invite") {
                UserDefaults.standard.removeObject(forKey: "pi.debug.autoRedeemInvite")
                let js = """
                setTimeout(() => {
                  const input = document.querySelector('input[type="text"], input:not([type])');
                  if (input && !input.value) { input.value = 'CI Simulator'; input.dispatchEvent(new Event('input', { bubbles: true })); }
                  const btn = document.querySelector('button[type="submit"], button');
                  if (btn) btn.click();
                }, 600);
                """
                webView.evaluateJavaScript(js, completionHandler: nil)
            }
            #endif
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        cancelTimeout()
        guard isForeground else {
            pendingCrashReload = true
            state = .loading
            return
        }
        let now = Date()
        crashTimestamps = crashTimestamps.filter { now.timeIntervalSince($0) <= Self.crashWindowSeconds }
        crashTimestamps.append(now)
        if crashTimestamps.count <= Self.maxCrashReloads {
            beginLoading(url: config.startURL ?? webView.url ?? URL(string: "about:blank")!)
        } else {
            state = .failed("Web content stopped unexpectedly. Tap Retry to reload.")
        }
    }

    private func handleNavigationError(_ error: Error) {
        let nsError = error as NSError
        // Ignore cancelled navigations and policy-cancelled loads (WebKitErrorFrameLoadInterruptedByPolicyChange = 102).
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        cancelTimeout()
        state = .failed(error.localizedDescription)
    }
}

// MARK: - WKUIDelegate (popups + JS dialogs for sandboxed widgets)

extension WebViewStore: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            if isSameOrigin(url) {
                webView.load(navigationAction.request)
            } else if url.scheme?.lowercased() == "https" || url.scheme?.lowercased() == "http" {
                UIApplication.shared.open(url)
            }
        }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async {
        await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                continuation.resume()
            })
            if !presentAlert(alert) {
                continuation.resume()
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                continuation.resume(returning: false)
            })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                continuation.resume(returning: true)
            })
            if !presentAlert(alert) {
                continuation.resume(returning: false)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        await withCheckedContinuation { continuation in
            let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                continuation.resume(returning: nil)
            })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in
                continuation.resume(returning: alert.textFields?.first?.text)
            })
            if !presentAlert(alert) {
                continuation.resume(returning: nil)
            }
        }
    }
}

// MARK: - WKDownloadDelegate

extension WebViewStore: WKDownloadDelegate {
    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String
    ) async -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pi-downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeName = (suggestedFilename as NSString).lastPathComponent
        let dest = dir.appendingPathComponent("\(UUID().uuidString)-\(safeName.isEmpty ? "file" : safeName)")
        downloadDestinations[ObjectIdentifier(download)] = dest
        return dest
    }

    func downloadDidFinish(_ download: WKDownload) {
        if let url = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) {
            downloadedFileURL = url
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        if let url = downloadDestinations.removeValue(forKey: ObjectIdentifier(download)) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

#if DEBUG
extension WebViewStore {
    /// Debug-only automated E2E driver triggered only when `-pi.debug.e2eFlow YES` is passed in CI Simulator runs.
    private func maybeStartE2EFlow() {
        guard !e2eFlowStarted, UserDefaults.standard.bool(forKey: "pi.debug.e2eFlow") else { return }
        e2eFlowStarted = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
            func markAndWaitAck(_ name: String) async {
                let readyURL = dir.appendingPathComponent("\(name).ready")
                let ackURL = dir.appendingPathComponent("\(name).ack")
                try? "ok".write(to: readyURL, atomically: true, encoding: .utf8)
                for _ in 0..<120 {
                    if FileManager.default.fileExists(atPath: ackURL.path) { return }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            func eval(_ js: String) async -> String {
                do {
                    let res = try await self.webView.evaluateJavaScript(js)
                    return String(describing: res ?? "nil")
                } catch {
                    return "ERR: \(error.localizedDescription)"
                }
            }

            var report: [String] = []

            // Step 1: Clean Portrait Chat Session (wait for transcript to hydrate)
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            let p1 = await eval("location.pathname")
            report.append("step1_chat=\(p1)")
            await markAndWaitAck("e2e-01-chat")

            // Step 2: Type text in Composer (Portrait)
            let typed = await eval("""
            (() => {
              const ta = document.querySelector('textarea');
              if (!ta) return 'no-textarea';
              ta.focus();
              const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')?.set;
              setter?.call(ta, 'Hello from Pi Roam iOS 26.2!');
              ta.dispatchEvent(new Event('input', { bubbles: true }));
              return 'typed:' + ta.value;
            })()
            """)
            report.append("step2_composer=\(typed)")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await markAndWaitAck("e2e-02-composer")

            // Clear composer before next steps
            _ = await eval("""
            (() => {
              const ta = document.querySelector('textarea');
              if (!ta) return;
              const setter = Object.getOwnPropertyDescriptor(HTMLTextAreaElement.prototype, 'value')?.set;
              setter?.call(ta, '');
              ta.dispatchEvent(new Event('input', { bubbles: true }));
              ta.blur();
            })()
            """)
            try? await Task.sleep(nanoseconds: 600_000_000)

            // Step 3: Open Sidebar Rail (hamburger button in top-left title bar)
            let rail = await eval("""
            (() => {
              const btns = [...document.querySelectorAll('header button, [role="banner"] button, button')];
              // Pick the top-leftmost button (hamburger menu)
              const visible = btns.filter(b => {
                const r = b.getBoundingClientRect();
                return r.width > 0 && r.height > 0 && r.top < 120 && r.left < 80;
              }).sort((a, b) => a.getBoundingClientRect().left - b.getBoundingClientRect().left);
              const btn = visible[0];
              if (btn) { btn.click(); return 'clicked:' + (btn.getAttribute('aria-label') || btn.textContent || 'top-left').trim(); }
              return 'no-rail-btn';
            })()
            """)
            report.append("step3_rail=\(rail)")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await markAndWaitAck("e2e-03-rail")

            // Close rail via Escape / backdrop click
            _ = await eval("""
            (() => {
              document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
              const backdrop = document.querySelector('[data-backdrop], [class*="backdrop" i]');
              if (backdrop) backdrop.click();
            })()
            """)
            try? await Task.sleep(nanoseconds: 1_000_000_000)

            // Step 4: Open Add-View Bottom Drawer (+ button in session strip)
            let drawer = await eval("""
            (() => {
              const btns = [...document.querySelectorAll('button')];
              const add = btns.find(b => /add a view/i.test(b.getAttribute('aria-label') || ''));
              if (add) { add.click(); return 'clicked:add-view'; }
              return 'no-add-view';
            })()
            """)
            report.append("step4_drawer=\(drawer)")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await markAndWaitAck("e2e-04-drawer")

            // Close drawer before landscape shot
            _ = await eval("document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }))")
            try? await Task.sleep(nanoseconds: 800_000_000)

            // Step 5: Rotate to Landscape (clean Chat view)
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let dims = await eval("JSON.stringify({ w: innerWidth, h: innerHeight })")
            report.append("step5_landscape=\(dims)")
            await markAndWaitAck("e2e-05-landscape")

            try? report.joined(separator: "\n").write(
                to: dir.appendingPathComponent("e2e-done.txt"),
                atomically: true,
                encoding: .utf8
            )
        }
    }
}
#endif
