import SwiftUI

struct TargetsView: View {
    @EnvironmentObject var settings: Settings
    @State private var targets: [Target] = []
    @State private var error: String?
    @State private var showSettings = false
    @ObservedObject private var push = PushManager.shared

    private var client: APIClient { APIClient(baseURL: settings.baseURL, token: settings.token) }

    var body: some View {
        NavigationStack {
            List(targets) { t in
                NavigationLink(value: t) {
                    Label {
                        VStack(alignment: .leading) {
                            Text(t.name)
                            Text(t.kind.label + (t.allowKill ? " · kill enabled" : " · read-only"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: t.kind.icon) }
                }
            }
            .overlay { if let error { ContentUnavailableView("Cannot load", systemImage: "exclamationmark.triangle", description: Text(error)) } }
            .navigationTitle("Databases")
            .navigationDestination(for: Target.self) { TargetDetailView(target: $0) }
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") } }
            .sheet(isPresented: $showSettings, onDismiss: { Task { await load() } }) { SettingsView() }
            .refreshable { await load() }
            .task {
                await push.requestAuthorization()
                await load()
            }
            .onChange(of: push.token) { Task { await push.syncRegistration(client: client) } }
            .safeAreaInset(edge: .bottom) {
                if !push.status.isEmpty {
                    Text(push.status).font(.footnote).padding(8).frame(maxWidth: .infinity).background(.thinMaterial)
                }
            }
        }
    }

    private func load() async {
        do {
            targets = try await client.targets()
            error = nil
            await push.syncRegistration(client: client)  // (re)register once the gateway is reachable
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var settings: Settings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Gateway") {
                    TextField("https://dba-gw.example.com", text: $settings.baseURL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField("Your personal API token", text: $settings.token)
                }
                Section { Text("The token is kept in the iOS Keychain. Use HTTPS (e.g. behind a VPN or reverse proxy).").font(.footnote) }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
