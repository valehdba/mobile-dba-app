import Foundation
import SwiftTerm
import UIKit

/// One terminal on one database's server. Owned by the database screen so it stays connected while the tabs change.
@MainActor
final class SSHSession: NSObject, ObservableObject, TerminalViewDelegate {
    enum State: Equatable {
        case idle
        case connecting
        case needsTrust(fingerprint: String)
        case connected
        case ended(String?)          // nil: closed normally
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var title = ""

    let terminal: TerminalView
    private var connection: SSHConnection?
    private var trustAnswer: CheckedContinuation<Bool, Never>?
    private var cols = 80, rows = 24

    override init() {
        terminal = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        super.init()
        terminal.terminalDelegate = self
        terminal.backgroundColor = .black
        terminal.nativeBackgroundColor = .black
        terminal.nativeForegroundColor = UIColor(white: 0.9, alpha: 1)
        terminal.font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    }

    var isLive: Bool { state == .connecting || state == .connected || { if case .needsTrust = state { return true } else { return false } }() }

    /// Face ID first (a shell on the server), then connect. `knownFingerprint` is what the user trusted before, if anything;
    /// `remember` is called when the user trusts a new key.
    func start(_ target: SSHTarget,
               knownFingerprint: @escaping () -> String?,
               remember: @escaping (String) -> Void) {
        guard !isLive else { return }
        state = .connecting
        Task { [weak self] in
            do {
                try await BiometricGate.authenticate(reason: "Open a terminal on \(target.host)")
            } catch {
                self?.state = .failed(error.localizedDescription.replacingOccurrences(of: "Nothing was changed.", with: "No connection was made."))
                return
            }
            await self?.connect(target, knownFingerprint: knownFingerprint, remember: remember)
        }
    }

    private func connect(_ target: SSHTarget, knownFingerprint: @escaping () -> String?, remember: @escaping (String) -> Void) async {
        terminal.getTerminal().resetToInitialState()
        do {
            let conn = try await SSHConnection.open(
                target, cols: cols, rows: rows,
                trust: { [weak self] fp in
                    switch SSHHostKeys.verdict(stored: knownFingerprint(), presented: fp) {
                    case .trusted: return .accept
                    case let .changed(old): return .changed(old: old)
                    case .firstUse:
                        guard let self else { return .reject }
                        let ok = await self.askTrust(fp)
                        if ok { remember(fp) }
                        return ok ? .accept : .reject
                    }
                },
                onOutput: { [weak self] bytes in
                    DispatchQueue.main.async { self?.terminal.feed(byteArray: ArraySlice(bytes)) }   // main queue is FIFO: output stays in order
                },
                onClose: { [weak self] why in
                    DispatchQueue.main.async { self?.remoteClosed(why) }
                })
            connection = conn
            state = .connected
            conn.resize(cols: cols, rows: rows)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func askTrust(_ fingerprint: String) async -> Bool {
        await withCheckedContinuation { cont in
            trustAnswer = cont
            state = .needsTrust(fingerprint: fingerprint)
        }
    }

    /// The user's answer to the host-key question.
    func answerTrust(_ trust: Bool) {
        let c = trustAnswer
        trustAnswer = nil
        if trust { state = .connecting }
        c?.resume(returning: trust)
    }

    private func remoteClosed(_ why: String?) {
        connection = nil
        if case .connected = state { state = .ended(why) }
    }

    func disconnect() {
        if trustAnswer != nil { answerTrust(false) }
        connection?.close()
        connection = nil
        if isLive || state == .connected { state = .ended(nil) }
    }

    func sendText(_ s: String) { connection?.send(Array(s.utf8)) }

    // MARK: TerminalViewDelegate

    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Array(data)
        Task { @MainActor in self.connection?.send(bytes) }
    }
    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        Task { @MainActor in
            self.cols = newCols; self.rows = newRows
            self.connection?.resize(cols: newCols, rows: newRows)
        }
    }
    nonisolated func setTerminalTitle(source: TerminalView, title: String) { Task { @MainActor in self.title = title } }
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func scrolled(source: TerminalView, position: Double) {}
    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        if let s = String(data: content, encoding: .utf8) { Task { @MainActor in UIPasteboard.general.string = s } }
    }
    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
