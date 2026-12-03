import SwiftUI
import SwiftTerm

/// The SSH tab: status line, the terminal, and the host-key question.
struct SSHTerminalView: View {
    @EnvironmentObject var settings: Settings
    @ObservedObject var session: SSHSession
    let database: DirectDatabase

    @State private var showCommands = false

    private var target: SSHTarget {
        SSHTarget(host: database.ssh.effectiveHost(dbHost: database.host), port: database.ssh.port,
                  username: database.ssh.username, password: settings.sshPassword(for: database),
                  privateKey: database.ssh.useKey ? settings.sshKey(for: database) : "")
    }

    var body: some View {
        VStack(spacing: 0) {
            switch session.state {
            case .idle, .ended, .failed:
                disconnected
            default:
                terminalArea
            }
        }
        .sheet(isPresented: $showCommands) {
            SSHCommandsView(send: { session.sendText($0) }, close: { showCommands = false })
        }
        .alert("Trust this server?", isPresented: Binding(
            get: { if case .needsTrust = session.state { return true } else { return false } },
            set: { _ in })) {
            Button("Trust and connect") { session.answerTrust(true) }
            Button("Cancel", role: .cancel) { session.answerTrust(false) }
        } message: {
            if case let .needsTrust(fp) = session.state {
                Text(verbatim: "First connection to \(target.host):\(target.port).\nThe server's key fingerprint is\n\(fp)\nOnly continue if it matches the server's own key.")
            }
        }
    }

    private var terminalArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(session.state == .connected ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text("\(target.username)@\(target.host)" + (session.title.isEmpty ? "" : " · \(session.title)"))
                    .font(.caption).lineLimit(1).accessibilityIdentifier("sshStatus")
                Spacer()
                Button { showCommands = true } label: { Label("Commands", systemImage: "text.badge.plus") }.font(.caption).accessibilityIdentifier("sshCommands")
                Button("Disconnect", role: .destructive) { session.disconnect() }.font(.caption).accessibilityIdentifier("sshDisconnect")
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            TerminalHost(session: session)
                .accessibilityIdentifier("sshTerminal")
        }
    }

    private var disconnected: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "terminal").font(.system(size: 44)).foregroundStyle(.secondary)
            Text("Terminal on \(target.host)").font(.headline)
            Text(verbatim: "\(target.username)@\(target.host):\(target.port)").font(.subheadline).foregroundStyle(.secondary)
            switch session.state {
            case let .failed(why): Text(why).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center).padding(.horizontal).accessibilityIdentifier("sshError")
            case let .ended(why): Text(why ?? "The session was closed.").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("sshEnded")
            default: EmptyView()
            }
            Button {
                session.start(target,
                              knownFingerprint: { settings.trustedFingerprint(host: target.host, port: target.port) },
                              remember: { settings.trustHostKey(host: target.host, port: target.port, fingerprint: $0) })
            } label: {
                Label(isRetry ? "Connect again" : "Connect", systemImage: "bolt.horizontal")
            }
            .buttonStyle(.borderedProminent).accessibilityIdentifier("sshConnect")
            if case let .failed(why) = session.state, why.hasPrefix("WARNING") {
                Button("Forget the old key", role: .destructive) { settings.forgetHostKey(host: target.host, port: target.port) }
                    .font(.footnote).accessibilityIdentifier("sshForgetKey")
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var isRetry: Bool { if case .idle = session.state { return false } else { return true } }
}

/// The session's own TerminalView, so the terminal (and its scrollback) survives switching tabs.
private struct TerminalHost: UIViewRepresentable {
    let session: SSHSession

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        let t = session.terminal
        t.removeFromSuperview()
        t.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(t)
        NSLayoutConstraint.activate([
            t.topAnchor.constraint(equalTo: container.topAnchor),
            t.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            t.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            t.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        DispatchQueue.main.async { t.becomeFirstResponder() }
        return container
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
