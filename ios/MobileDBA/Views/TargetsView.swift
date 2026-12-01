import SwiftUI

struct TargetsView: View {
    @EnvironmentObject var settings: Settings
    @State private var gatewayTargets: [Target] = []
    @State private var gatewayError: String?
    @State private var showSettings = false
    @ObservedObject private var push = PushManager.shared

    private var client: APIClient { APIClient(baseURL: settings.baseURL, token: settings.token) }

    var body: some View {
        NavigationStack {
            List {
                if !settings.databases.isEmpty {
                    Section("My databases") {
                        ForEach(settings.databases) { db in
                            row(db.asTarget, subtitle: db.summary + (db.allowKill ? " · kill enabled" : " · read-only"))
                        }
                    }
                }
                if settings.gatewayConfigured {
                    Section("Gateway") {
                        ForEach(gatewayTargets) { t in
                            row(t, subtitle: t.kind.label + (t.allowKill ? (t.needsProof ? " · Face ID approval" : " · kill enabled") : " · read-only"))
                        }
                        if let gatewayError {
                            Label(gatewayError, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.red)
                        }
                    }
                }
            }
            .overlay {
                if settings.databases.isEmpty && !settings.gatewayConfigured {
                    ContentUnavailableView {
                        Label("No databases yet", systemImage: "externaldrive.badge.plus")
                    } description: {
                        Text("Add a database in Settings: its address, port, name, user and password. This phone connects to it directly.")
                    } actions: {
                        Button("Add a database") { showSettings = true }.buttonStyle(.borderedProminent).accessibilityIdentifier("emptyAddButton")
                    }
                }
            }
            .navigationTitle("Databases")
            .navigationDestination(for: Target.self) { TargetDetailView(target: $0) }
            .toolbar { Button { showSettings = true } label: { Image(systemName: "gearshape") }.accessibilityIdentifier("settingsButton") }
            .sheet(isPresented: $showSettings, onDismiss: { Task { await loadGateway() } }) { SettingsView() }
            .refreshable { await loadGateway() }
            .task { await loadGateway() }
            .onChange(of: push.token) { Task { if settings.gatewayConfigured { await push.syncRegistration(client: client) } } }
            .safeAreaInset(edge: .bottom) {
                if settings.gatewayConfigured && !push.status.isEmpty {
                    Text(push.status).font(.footnote).padding(8).frame(maxWidth: .infinity).background(.thinMaterial)
                }
            }
        }
    }

    private func row(_ t: Target, subtitle: String) -> some View {
        NavigationLink(value: t) {
            Label {
                VStack(alignment: .leading) {
                    Text(t.name)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            } icon: { Image(systemName: t.kind.icon) }
        }
    }

    /// The gateway is optional: with only direct databases there is nothing to load (and no notification prompt).
    private func loadGateway() async {
        guard settings.gatewayConfigured else {
            gatewayTargets = []
            gatewayError = nil
            return
        }
        await push.requestAuthorization()
        do {
            gatewayTargets = try await client.targets()
            gatewayError = nil
            await push.syncRegistration(client: client)  // (re)register once the gateway is reachable
        } catch {
            gatewayError = error.localizedDescription
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var settings: Settings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                DatabasesSection()
                Section {
                    TextField("https://dba-gw.example.com", text: $settings.baseURL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    SecureField("Your personal API token", text: $settings.token)
                        .textContentType(DatabaseFormView.noAutofill)  // keep iOS from offering to save the token in iCloud Keychain
                } header: {
                    Text("Gateway (optional)")
                } footer: {
                    Text("Only needed if you use a gateway server, which adds push alerts, an audit log and kill approval enforced by the server. Not needed to connect to databases directly. The token is kept in the iOS Keychain; use HTTPS.")
                }
                if settings.gatewayConfigured { KillApprovalSection() }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() }.accessibilityIdentifier("settingsDoneButton") }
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
