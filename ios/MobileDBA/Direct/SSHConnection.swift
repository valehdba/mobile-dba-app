import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

// MARK: - Host keys (trust on first use)

enum SSHHostKeys {
    /// The settings key a host's fingerprint is remembered under.
    static func key(host: String, port: Int) -> String { "\(host.lowercased()):\(port)" }

    /// OpenSSH's display form: `SHA256:` and the unpadded base64 of the SHA-256 of the public key blob.
    static func fingerprint(openSSHPublicKey line: String) -> String? {
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else { return nil }
        let digest = Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:" + digest
    }

    static func fingerprint(_ key: NIOSSHPublicKey) -> String? {
        fingerprint(openSSHPublicKey: String(openSSHPublicKey: key))
    }

    enum Verdict: Equatable {
        case trusted          // the same key as last time
        case firstUse         // never seen: ask the user
        case changed(old: String)   // a different key than the one trusted: refuse
    }

    static func verdict(stored: String?, presented: String) -> Verdict {
        guard let stored else { return .firstUse }
        return stored == presented ? .trusted : .changed(old: stored)
    }
}

// MARK: - Errors

enum SSHError: LocalizedError, Equatable {
    case hostKeyRejected
    case hostKeyChanged(old: String, new: String)
    case authFailed
    case keyRefused
    case connection(String)
    case closed(String)

    var errorDescription: String? {
        switch self {
        case .hostKeyRejected: return "The server's key was not trusted, so nothing was sent."
        case let .hostKeyChanged(old, new):
            return "WARNING: the server's key has changed. This can mean someone is intercepting the connection, or the server was reinstalled. The connection was refused and no password was sent.\nTrusted: \(old)\nNow presented: \(new)"
        case .authFailed: return "The SSH login was refused: wrong user name or password, or password login is switched off on the server."
        case .keyRefused: return "The SSH login was refused: the server does not accept this key. Add the public key shown in the database form to ~/.ssh/authorized_keys of that user on the server."
        case let .connection(why): return "Could not connect over SSH: \(why)"
        case let .closed(why): return why
        }
    }
}

struct SSHTarget: Equatable {
    var host: String
    var port: Int
    var username: String
    var password: String
    var privateKey: String = ""      // an OpenSSH private key (F17); when set it is used instead of the password
}

// MARK: - Engine

/// Shared between NIO threads and the caller.
private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
}

private final class PasswordAuth: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    let username: String
    let password: String
    let key: NIOSSHPrivateKey?                // set: offer this key instead of the password
    let attempted = Box(false)
    let exhausted = Box(false)                // the server refused the password (or does not offer password login)
    let connection = Box<Channel?>(nil)       // closed when the server has refused the password: the library would just wait
    init(username: String, password: String, key: NIOSSHPrivateKey? = nil) { self.username = username; self.password = password; self.key = key }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        let method: NIOSSHAvailableUserAuthenticationMethods = key == nil ? .password : .publicKey
        guard availableMethods.contains(method), !attempted.get() else {
            attempted.set(true)
            exhausted.set(true)
            nextChallengePromise.succeed(nil)        // one attempt only: no retry loop against the server
            connection.get()?.close(promise: nil)
            return
        }
        attempted.set(true)
        if let key {
            nextChallengePromise.succeed(.init(username: username, serviceName: "", offer: .privateKey(.init(privateKey: key))))
        } else {
            nextChallengePromise.succeed(.init(username: username, serviceName: "", offer: .password(.init(password: password))))
        }
    }
}

private final class HostKeyCheck: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let decide: @Sendable (String) async -> Bool
    let failure = Box<SSHError?>(nil)
    init(decide: @escaping @Sendable (String) async -> Bool) { self.decide = decide }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard let fp = SSHHostKeys.fingerprint(hostKey) else {
            failure.set(.connection("the server's key could not be read"))
            validationCompletePromise.fail(SSHError.hostKeyRejected)
            return
        }
        let decide = decide, failure = failure
        validationCompletePromise.completeWithTask {
            if await decide(fp) { return }
            if failure.get() == nil { failure.set(.hostKeyRejected) }
            throw SSHError.hostKeyRejected
        }
    }
    /// The decision closure reports why it refused (changed key) through here.
    func refuse(_ e: SSHError) { failure.set(e) }
}

/// A refused key or login surfaces as an error on the connection: close it right away instead of waiting for the server.
private final class CloseOnError: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }
}

private final class ShellHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    let onOutput: @Sendable ([UInt8]) -> Void
    let onClose: @Sendable (String?) -> Void
    private var closed = false
    init(onOutput: @escaping @Sendable ([UInt8]) -> Void, onClose: @escaping @Sendable (String?) -> Void) {
        self.onOutput = onOutput; self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let msg = unwrapInboundIn(data)
        guard case var .byteBuffer(buf) = msg.data, let bytes = buf.readBytes(length: buf.readableBytes) else { return }
        onOutput(bytes)         // stdout and stderr both: that is what a terminal shows
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let exit = event as? SSHChannelRequestEvent.ExitStatus { finish("The session ended (exit status \(exit.exitStatus)).") }
        else { context.fireUserInboundEventTriggered(event) }
    }
    func channelInactive(context: ChannelHandlerContext) { finish(nil); context.fireChannelInactive() }
    func errorCaught(context: ChannelHandlerContext, error: Error) { finish("\(error)"); context.close(promise: nil) }

    private func finish(_ why: String?) {
        guard !closed else { return }
        closed = true
        onClose(why)
    }
}

/// An SSH session with a pseudo-terminal and a shell (or one command), over swift-nio-ssh. Password or key login.
final class SSHConnection: @unchecked Sendable {
    private let parent: Channel
    private let child: Channel

    private init(parent: Channel, child: Channel) { self.parent = parent; self.child = child }

    /// - Parameter trust: called with the server's fingerprint before any password is sent; return true to continue.
    ///   To refuse with the "changed key" warning, call `HostKeyPolicy` yourself and throw from `trust`'s owner; see `SSHSession`.
    static func open(_ target: SSHTarget,
                     cols: Int = 80, rows: Int = 24,
                     command: String? = nil,
                     pty: Bool = true,
                     timeout: TimeInterval = 15,
                     trust: @escaping @Sendable (String) async -> SSHHostKeyDecision,
                     onOutput: @escaping @Sendable ([UInt8]) -> Void,
                     onClose: @escaping @Sendable (String?) -> Void) async throws -> SSHConnection {
        var key: NIOSSHPrivateKey?
        if !target.privateKey.isEmpty {
            do { key = try SSHKeys.parse(target.privateKey) }
            catch { throw SSHError.connection(error.localizedDescription) }      // before any network traffic
        }
        let auth = PasswordAuth(username: target.username, password: target.password, key: key)
        let refusal = Box<SSHError?>(nil)
        let hostCheck = HostKeyCheck { fp in
            switch await trust(fp) {
            case .accept: return true
            case .reject: refusal.set(.hostKeyRejected); return false
            case let .changed(old): refusal.set(.hostKeyChanged(old: old, new: fp)); return false
            }
        }
        let config = SSHClientConfiguration(userAuthDelegate: auth, serverAuthDelegate: hostCheck)
        let group = NIOSingletons.posixEventLoopGroup
        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(.seconds(Int64(timeout)))
            .channelInitializer { ch in
                ch.pipeline.addHandlers([
                    NIOSSHHandler(role: .client(config), allocator: ch.allocator, inboundChildChannelInitializer: nil),
                    CloseOnError(),
                ])
            }
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)

        let parent: Channel
        do { parent = try await bootstrap.connect(host: target.host, port: target.port).get() }
        catch { throw SSHError.connection(Self.describe(error)) }
        auth.connection.set(parent)

        do {
            let promise = parent.eventLoop.makePromise(of: Channel.self)
            parent.closeFuture.whenComplete { _ in promise.fail(ConnectionClosed()) }   // refused key or login: the connection is dropped
            let timer = parent.eventLoop.scheduleTask(in: .seconds(Int64(timeout))) { promise.fail(SSHTimeout()) }
            defer { timer.cancel() }
            let handler = try await parent.pipeline.handler(type: NIOSSHHandler.self).get()
            parent.eventLoop.execute {
                handler.createChannel(promise) { channel, kind in
                    guard kind == .session else { return channel.eventLoop.makeFailedFuture(SSHError.connection("unexpected channel")) }
                    return channel.pipeline.addHandler(ShellHandler(onOutput: onOutput, onClose: onClose))
                }
            }
            let child = try await promise.futureResult.get()
            if pty {
                let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                    wantReply: true, term: "xterm-256color",
                    terminalCharacterWidth: cols, terminalRowHeight: rows,
                    terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: SSHTerminalModes([:]))
                try await child.triggerUserOutboundEvent(request).get()
            }
            if let command {
                try await child.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)).get()
            } else {
                try await child.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true)).get()
            }
            return SSHConnection(parent: parent, child: child)
        } catch {
            try? await parent.close().get()
            if let e = refusal.get() { throw e }
            if error is SSHTimeout { throw SSHError.connection("timed out.") }
            if auth.exhausted.get() { throw key == nil ? SSHError.authFailed : SSHError.keyRefused }
            if error is ConnectionClosed { throw SSHError.connection("the server closed the connection.") }
            if let e = error as? SSHError { throw e }
            throw SSHError.connection(Self.describe(error))
        }
    }

    func send(_ bytes: [UInt8]) {
        let child = child
        child.eventLoop.execute {
            var buf = child.allocator.buffer(capacity: bytes.count)
            buf.writeBytes(bytes)
            child.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buf)), promise: nil)
        }
    }

    func resize(cols: Int, rows: Int) {
        let child = child
        child.eventLoop.execute {
            child.triggerUserOutboundEvent(SSHChannelRequestEvent.WindowChangeRequest(
                terminalCharacterWidth: cols, terminalRowHeight: rows, terminalPixelWidth: 0, terminalPixelHeight: 0), promise: nil)
        }
    }

    func close() { parent.close(promise: nil) }

    private static func describe(_ error: Error) -> String {
        if let e = error as? ChannelError, case .connectTimeout = e { return "timed out." }
        if let e = error as? IOError { return e.description }
        return "\(error)"
    }
}

/// What the caller decided about the key the server presented.
enum SSHHostKeyDecision: Sendable {
    case accept
    case reject
    case changed(old: String)
}

private struct ConnectionClosed: Error {}
private struct SSHTimeout: Error {}
