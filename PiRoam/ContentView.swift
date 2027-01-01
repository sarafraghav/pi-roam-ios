import SwiftUI
import UIKit

struct ContentView: View {
    @ObservedObject var config: AppConfig
    @ObservedObject var store: WebViewStore

    @State private var showServerSheet = false
    @State private var serverInput = ""
    @State private var signInLinkInput = ""
    @State private var inputError: String?

    var body: some View {
        ZStack {
            if config.serverURL != nil {
                PiWebView(store: store)
                    .ignoresSafeArea()

                switch store.state {
                case .unconfigured:
                    setupView
                case .loading:
                    launchCover
                        .transition(.opacity.animation(.easeOut(duration: 0.18)))
                case .ready:
                    EmptyView()
                case .signedOut:
                    signedOutOverlay
                case .signingIn:
                    signingInBar
                case .failed(let message):
                    errorOverlay(message: message)
                }
            } else {
                setupView
            }
        }
        .preferredColorScheme(config.appearance.colorScheme)
        .sheet(isPresented: $showServerSheet) {
            serverSettingsSheet
        }
        .sheet(
            isPresented: Binding(
                get: { store.downloadedFileURL != nil },
                set: { if !$0 { store.downloadedFileURL = nil } }
            )
        ) {
            if let fileURL = store.downloadedFileURL {
                ShareSheet(items: [fileURL])
            }
        }
        // Shake device (or Simulator: Device -> Shake) to open Server / Sign-out settings without interfering with WebKit touches.
        .onReceive(NotificationCenter.default.publisher(for: .piDeviceDidShake)) { _ in
            serverInput = config.serverURL?.absoluteString ?? ""
            inputError = nil
            showServerSheet = true
        }
    }

    // MARK: - Instant launch cover

    private var launchCover: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            if let snapshot = store.launchSnapshot {
                Image(uiImage: snapshot)
                    .resizable()
                    .scaledToFill()
                    .ignoresSafeArea()
                    .overlay(Color(.systemBackground).opacity(0.15).ignoresSafeArea())
            }
            VStack(spacing: 12) {
                ProgressView()
                Text("Connecting to Pi…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    // MARK: - Signing-in recovery bar (for expired/failed sign-in links)

    private var signingInBar: some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                Button("Try another link") {
                    store.clearSnapshot()
                    signInLinkInput = ""
                    inputError = nil
                    store.reload()
                }
                .buttonStyle(.borderedProminent)

                Button("Change server") {
                    serverInput = config.serverURL?.absoluteString ?? ""
                    showServerSheet = true
                }
                .buttonStyle(.bordered)
            }
            .padding(14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding(.bottom, 24)
        }
    }

    // MARK: - First-run server setup

    private var setupView: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://your-pi.example.com", text: $serverInput)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Pi Roam Server")
                } footer: {
                    Text("Enter your Pi’s HTTPS address. All plugins and themes load directly from your server.")
                }

                if let inputError {
                    Section {
                        Text(inputError)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }

                Section {
                    Button("Connect") {
                        connectServer()
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(serverInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .navigationTitle("Pi Roam")
        }
    }

    // MARK: - Signed-out overlay

    private var signedOutOverlay: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Paste one-time device sign-in link", text: $signInLinkInput)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Sign in to Pi Roam")
                } footer: {
                    Text("In Safari on your Pi, open Your settings → Sign-ins and security → Sign in another device, then paste the link here.")
                }

                if let inputError {
                    Section {
                        Text(inputError)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }

                Section {
                    Button("Sign in") {
                        if store.openSignInLink(signInLinkInput) {
                            signInLinkInput = ""
                            inputError = nil
                        } else {
                            inputError = "Paste a valid /_pi-roam/sign-in/link/#… URL for \(config.serverURL?.host ?? "your Pi")."
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .disabled(signInLinkInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Button("Change server") {
                        serverInput = config.serverURL?.absoluteString ?? ""
                        inputError = nil
                        showServerSheet = true
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Sign in")
        }
    }

    // MARK: - Error overlay

    private func errorOverlay(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Couldn’t reach your Pi")
                .font(.headline)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            HStack(spacing: 12) {
                Button("Retry") {
                    store.reload()
                }
                .buttonStyle(.borderedProminent)

                Button("Change server") {
                    serverInput = config.serverURL?.absoluteString ?? ""
                    inputError = nil
                    showServerSheet = true
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    // MARK: - Server & sign-out sheet

    private var serverSettingsSheet: some View {
        NavigationStack {
            Form {
                Section("Pi Roam Server URL") {
                    TextField("https://your-pi.example.com", text: $serverInput)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let inputError {
                    Text(inputError).foregroundStyle(.red).font(.footnote)
                }
                if config.serverURL != nil {
                    Section {
                        Button("Sign out & clear local session", role: .destructive) {
                            store.clearOriginDataAndReset()
                            showServerSheet = false
                        }
                    }
                }
            }
            .navigationTitle("Server")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showServerSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if connectServer() {
                            showServerSheet = false
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    private func connectServer() -> Bool {
        guard let url = AppConfig.normalizeServerURL(serverInput) else {
            inputError = "Enter a valid https:// address."
            return false
        }
        inputError = nil
        if let current = config.serverURL, AppConfig.isSameOrigin(current, url) {
            return true
        }
        store.clearOriginDataAndReset(newServer: url)
        return true
    }
}

/// Minimal `UIActivityViewController` wrapper for sharing downloaded files from Pi Roam.
private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

extension Notification.Name {
    static let piDeviceDidShake = Notification.Name("pi.wrapper.deviceDidShake")
}

extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        if motion == .motionShake {
            NotificationCenter.default.post(name: .piDeviceDidShake, object: nil)
        }
    }
}
