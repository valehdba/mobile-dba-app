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
                            Text(t.kind.label + (t.allowKill ? (t.needsProof ? " · Face ID approval" : " · kill enabled") : " · read-only"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: t.kind.icon) }
                }
            }
            .overlay { if let error { ContentUnavailableView("Cannot load", systemImage: "exclamationmark.triangle", description: Text(error)) } }
            .navigationTitle("Databases")
            .navigationDestination(for: Target.self) { TargetDetailView(target: $0) }
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityIdentifier("settingsButton") }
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
                KillApprovalSection()
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

/// Enroll this iPhone's Secure Enclave key so databases that require it will accept its Face ID-signed kills.
struct KillApprovalSection: View {
    @EnvironmentObject var settings: Settings
    @State private var enrolled = DeviceKey.isEnrolled
    @State private var code = ""
    @State private var busy = false
    @State private var message: String?

    private var client: APIClient { APIClient(baseURL: settings.baseURL, token: settings.token) }

    var body: some View {
        Section {
            if enrolled {
                Label("This iPhone is enrolled", systemImage: "faceid").foregroundStyle(.green)
                if let id = DeviceKey.enrolledKeyId { Text("key \(id)").font(.caption.monospaced()).foregroundStyle(.secondary) }
                Button("Remove this iPhone's key", role: .destructive) {
                    DeviceKey.remove()
                    enrolled = false
                    message = "Removed here. Ask your admin to revoke the key on the gateway too."
                }
            } else {
                TextField("Enrollment code", text: $code)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("enrollCodeField")
                Button("Enroll this iPhone") { Task { await enroll() } }
                    .disabled(code.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                    .accessibilityIdentifier("enrollButton")
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
        } header: {
            Text("Kill approval")
        } footer: {
            Text(DeviceKey.hardwareBacked
                 ? "Databases that require it accept a kill only if this iPhone signs it with a Secure Enclave key, which needs Face ID each time. Get a one-time code from your admin."
                 : "Simulator: the key is an ordinary Keychain key, not hardware-bound.")
        }
    }

    private func enroll() async {
        busy = true
        defer { busy = false }
        do {
            try await DeviceKey.enroll(code: code.trimmingCharacters(in: .whitespaces), label: UIDevice.current.name, client: client)
            enrolled = true
            code = ""
            message = "Enrolled. Real kills on protected databases now need Face ID on this iPhone."
        } catch {
            message = error.localizedDescription
        }
    }
}
