import AppKit
import BreveCore
import BreveSyncAPI
import SwiftUI

/// Breve › Settings… (⌘,).
struct SettingsView: View {
    var body: some View {
        TabView {
            SyncSettingsPane()
                .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
        }
        .frame(width: 520)
    }
}

/// Chooses iCloud, the Breve server or no sync for synced notes, and the server's address and
/// this Mac's token. Changes take effect when Breve relaunches.
struct SyncSettingsPane: View {
    @State private var mode = SyncSettings.load().mode
    @State private var serverAddress = SyncSettings.load().serverURL?.absoluteString ?? ""
    /// A new token; blank keeps the saved one.
    @State private var token = ""
    @State private var testResult: String?
    @State private var testing = false
    @State private var problem: String?
    @State private var confirmingBackToICloud = false
    @State private var offeringRelaunch = false

    private let credentials = KeychainCredentials()

    var body: some View {
        Form {
            Picker("Sync notes with:", selection: $mode) {
                Text("iCloud").tag(SyncMode.iCloud)
                Text("Breve Server").tag(SyncMode.server)
                Text("Off").tag(SyncMode.off)
            }
            .pickerStyle(.radioGroup)

            if mode == .server {
                TextField("Server:", text: $serverAddress, prompt: Text("https://breve.example.com"))
                SecureField(
                    "Device token:", text: $token,
                    prompt: Text(savedToken == nil ? "From “breve-server devices add”" : "Saved — leave blank to keep it")
                )
                HStack {
                    Button("Test Connection") { Task { await testConnection() } }
                        .disabled(testing || url == nil || (token.isEmpty && savedToken == nil))
                    if testing { ProgressView().controlSize(.small) }
                    if let testResult { Text(testResult).foregroundStyle(.secondary).lineLimit(2) }
                }
            }

            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let problem {
                Text(problem).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Apply") { apply() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!hasChanges)
            }
        }
        .padding(20)
        .onChange(of: serverAddress) { testResult = nil }
        .onChange(of: token) { testResult = nil }
        .alert("Go back to iCloud sync?", isPresented: $confirmingBackToICloud) {
            Button("Use iCloud") { save() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("""
                iCloud picks up where it stopped. Changes made while syncing with the Breve server \
                reach iCloud only when those notes are next edited. A backup of your synced notes \
                is made first.
                """)
        }
        .alert("Relaunch Breve?", isPresented: $offeringRelaunch) {
            Button("Relaunch") { relaunch() }
            Button("Later", role: .cancel) {}
        } message: {
            Text("The new sync settings take effect when Breve next opens.")
        }
    }

    // MARK: State

    private var url: URL? {
        let text = serverAddress.trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme), url.host() != nil else { return nil }
        return url
    }

    private var savedToken: String? {
        guard let url else { return nil }
        return try? credentials.token(for: SyncSettings.credentialKey(for: url))
    }

    private var settings: SyncSettings {
        SyncSettings(mode: mode, serverURL: mode == .server ? url : SyncSettings.load().serverURL)
    }

    private var hasChanges: Bool {
        settings != SyncSettings.load() || !token.isEmpty
    }

    private var explanation: String {
        switch mode {
        case .iCloud:
            String(localized: "Synced notes sync through your iCloud account.")
        case .server:
            String(localized: """
                Synced notes sync through your own Breve server. Plain http:// works only on your \
                local network; use https:// for anything else. Breve backs up your synced notes \
                before the first sync.
                """)
        case .off:
            String(localized: "Synced notes stay on this Mac until sync is turned back on.")
        }
    }

    // MARK: Actions

    private func testConnection() async {
        guard let url else { return }
        let token = token.isEmpty ? savedToken ?? "" : token
        testing = true
        defer { testing = false }
        do {
            let info = try await HTTPSyncTransport(baseURL: url, token: token, session: URLSession(configuration: .ephemeral)).info()
            testResult = String(localized: "Connected as “\(info.deviceName)” · server \(info.serverVersion)")
        } catch {
            testResult = ServerSync.describe(error)
        }
    }

    private func apply() {
        problem = nil
        if mode == .server {
            guard url != nil else {
                problem = String(localized: "Enter the server’s address, starting with https:// (or http:// on your local network).")
                return
            }
            guard !token.isEmpty || savedToken != nil else {
                problem = String(localized: "Enter this Mac’s device token.")
                return
            }
        }
        if mode == .iCloud, AppSync.mode == .server {
            confirmingBackToICloud = true
        } else {
            save()
        }
    }

    private func save() {
        if mode == .server, let url, !token.isEmpty {
            do {
                try credentials.setToken(token.trimmingCharacters(in: .whitespacesAndNewlines), for: SyncSettings.credentialKey(for: url))
            } catch {
                problem = String(localized: "Couldn’t save the token in the Keychain: \(error.localizedDescription)")
                return
            }
        }
        settings.save()
        token = ""
        // The running sync was set up at launch from the old settings.
        if settings != AppSync.settings || mode == .server {
            offeringRelaunch = true
        }
    }

    private func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            Task { @MainActor in
                if let error {
                    problem = String(localized: "Couldn’t relaunch: \(error.localizedDescription). Quit and reopen Breve.")
                } else {
                    NSApp.terminate(nil)
                }
            }
        }
    }
}

#Preview {
    SettingsView()
}
