import Foundation
import Combine
import LocalAuthentication
import Security
import OSLog
import NIOSSL

private struct ControlOffer: Decodable { let type: String; let id: String; let clientID: String }
private struct PushRequest: Encodable { let clients: [String]; let sound: Bool }
private struct PushToken: Encodable { let token: String; let sandbox: Bool }
private struct SecureHostConnection: Codable { let id: String; let token: String }

@MainActor public final class SecureHostRelay: ObservableObject {
    @Published public private(set) var connected = false
    @Published public private(set) var status = L10n.text("Sin conexión")
    public var onMessage: ((Message) -> Void)?
    public var onDisconnect: (() -> Void)?
    @Published public private(set) var candidate: PairingCandidate?
    public var onPairingEnded: (() -> Void)?
    private var pendingWelcome: SecurePacket?
    private var invitationTimeout: Task<Void, Never>?
    private let api = RelayClient()
    private let controlSession = secureURLSession()
    private var control: URLSessionWebSocketTask?
    public var isConnecting: Bool { control != nil && !connected }
    private var probeDeadline: TimeInterval?
    private var nextProbe: TimeInterval = 0
    private var receiver: Task<Void, Never>?
    private var channels: [String: SecureTransport] = [:]
    private var authorized: Set<String> = []
    private var timeouts: [String: Task<Void, Never>] = [:]
    private var generation = UUID()
    private var base: URL?
    private var credentials: SecureHostConnection?
    private var enrollment: Task<HostIdentity?, Error>?
    /// The invitation waiting for the relay to open; cancelling clears it.
    private var inviting: UUID?
    public private(set) var host: HostIdentity?
    public private(set) var trust: HostTrustStore?
    public init() {}
    /// Everything a paired phone may send; anything else ends its connection. What each phone may actually
    /// do is decided by `HostController`.
    static let phoneRequests: Set<String> = [
        "list", "create", "attach", "viewportNext", "historyPage", "claim", "release", "renew", "input", "resize", "terminate", "closeAndRemove",
        "move", "setMain", "createMain", "saveAgent", "deleteAgent", "runAgent", "draftAgent",
        "saveBot", "deleteBot", "openBot", "runBot", "restartBot", "runAction", "customize", "answerDecision",
    ]
    /// Asks the relay to wake these phones. It carries no text: they read what happened from this Mac.
    /// A relay without push, or an older one, refuses it, and the phones see it when they open AFK.
    public func push(to clients: [String], sound: Bool) {
        guard let base, let credentials, !clients.isEmpty else { return }
        let body = PushRequest(clients: Array(clients.prefix(16)), sound: sound)
        Task { [api] in
            // One more try, for a network that comes right back.
            for delay in [0, 10] {
                try? await Task.sleep(for: .seconds(delay))
                if let status = try? await api.status(base, path: "v2/push", method: "POST", token: credentials.token, body: body), status < 500 { return }
            }
        }
    }
    public func connect(_ url: URL, id: String, token: String, name: String) async throws -> HostIdentity {
        disconnect(); let currentGeneration = generation
        let origin = try canonicalServer(url.absoluteString)
        let trust = try HostTrustStore(account: "host-trust-v2:\(origin):\(id)")
        let h: HostIdentity = try await api.request(url, path: "v2/hosts", body: ["id": id, "token": token, "name": name])
        guard generation == currentGeneration else { throw SecureError.disconnected }
        guard h.id == id else { throw SecureError.unauthorized }
        self.trust = trust; host = h; base = URL(string: origin)!; credentials = SecureHostConnection(id: id, token: token)
        var parts = URLComponents(string: origin + "/v2/control")!; parts.scheme = url.scheme == "https" ? "wss" : "ws"
        var request = URLRequest(url: parts.url!); request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let socket = controlSession.webSocketTask(with: request); socket.maximumMessageSize = 2048
        control = socket; probeDeadline = ProcessInfo.processInfo.systemUptime + 15; socket.resume(); status = L10n.text("Conectando…")
        let current = generation
        receiver = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let data: Data
                    switch try await socket.receive() {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: throw SecureError.protocolViolation
                    }
                    guard let self, self.generation == current else { return }
                    let offer = try JSONDecoder().decode(ControlOffer.self, from: data)
                    if offer.type == "ready" { self.probeDeadline = nil; self.nextProbe = 0; self.connected = true; self.status = L10n.text("Conectado"); self.closeEnrollment() }
                    else if offer.type == "open" { self.open(offer, generation: current) }
                    else { throw SecureError.protocolViolation }
                }
            } catch {
                guard let self, self.generation == current else { return }
                self.disconnect()
            }
        }
        return h
    }
    public func checkConnection(now: TimeInterval = ProcessInfo.processInfo.systemUptime, force: Bool = false) {
        guard let socket = control else { return }
        if let deadline = probeDeadline {
            if now >= deadline { disconnect() }
            return
        }
        guard connected, force || now >= nextProbe else { return }
        nextProbe = now + 30; probeDeadline = now + 10
        let current = generation
        socket.sendPing { [weak self] error in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                if error != nil { self.disconnect() } else { self.probeDeadline = nil }
            }
        }
    }
    public func restoreTrust(_ url: URL, id: String, token: String) throws {
        guard !connected else { return }
        let origin = try canonicalServer(url.absoluteString)
        trust = try HostTrustStore(account: "host-trust-v2:\(origin):\(id)")
        base = URL(string: origin)!; credentials = SecureHostConnection(id: id, token: token)
    }
    /// Tells the relay which phones this Mac trusts and whether it is waiting for a new one. One at a time, so
    /// closing an earlier invitation cannot close the next. The list is read when it is sent.
    private func enroll(open: Bool) -> Task<HostIdentity?, Error>? {
        guard let base, let credentials, let trust else { return nil }
        let task = Task { [api, previous = enrollment] in
            _ = try? await previous?.value
            return try await api.enroll(base, token: credentials.token, clients: trust.state.peers.map(\.id), open: open)
        }
        enrollment = task
        return task
    }
    /// If it does not arrive, the relay stops waiting by itself and the next connection repeats it.
    private func closeEnrollment() { _ = enroll(open: false) }
    public func invitation() async throws -> Pairing {
        guard let base, var host, let trust else { throw SecureError.disconnected }
        try cancelInvitation()
        let request = UUID(); inviting = request
        defer { if inviting == request { inviting = nil } }
        // An older relay has one permanent code.
        if let opened = try await enroll(open: true)?.value { host = opened }
        guard inviting == request, host.id == self.host?.id else { throw SecureError.disconnected }
        self.host = host
        let invite = try trust.invitation(server: base.absoluteString, host: host)
        invitationTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard !Task.isCancelled else { return }
            try? self?.cancelInvitation()
        }
        return try Pairing(secret: invite.encoded(), expiresAt: ISO8601DateFormatter().string(from: invite.expires))
    }
    public var clients: [PairedClient] { trust?.state.peers.map { PairedClient(id: $0.id, name: $0.name) } ?? [] }
    public func revoke(_ id: String) async throws {
        guard let trust else { throw SecureError.disconnected }
        try cancelInvitation()
        do { try trust.revoke(id) } catch { disconnect(); throw error }
        drop(id)
        closeEnrollment()
        if let base, let credentials { try await api.revoke(base, token: credentials.token, clientID: id, version: "v2") }
    }
    public func expireInvitationIfNeeded() throws {
        if let pending = trust?.state.pending, pending.expires <= Date() { try cancelInvitation() }
    }
    public func cancelInvitation() throws {
        let id = candidate?.clientID
        if inviting != nil || trust?.state.pending != nil { closeEnrollment() }
        inviting = nil
        candidate = nil; pendingWelcome = nil; invitationTimeout?.cancel(); invitationTimeout = nil
        onPairingEnded?()
        if let id { drop(id) }
        do { try trust?.cancelInvitation() } catch { disconnect(); throw error }
    }
    public func approvePairing(_ id: UUID) throws {
        guard let candidate, candidate.id == id, let welcome = pendingWelcome,
              let transport = channels[candidate.clientID], let trust else { throw SecureError.unauthorized }
        do { try trust.confirm(id) } catch { try? cancelInvitation(); throw error }
        self.candidate = nil; pendingWelcome = nil; invitationTimeout?.cancel(); invitationTimeout = nil
        onPairingEnded?(); closeEnrollment()
        finishAuthorization(candidate.clientID, welcome: welcome, transport: transport)
    }
    private func finishAuthorization(_ id: String, welcome: SecurePacket, transport: SecureTransport) {
        authorized.insert(id); timeouts.removeValue(forKey: id)?.cancel()
        transport.send(welcome)
        var m = Message("clientConnected"); m.clientID = id; onMessage?(m)
    }
    public func setFullAccess(_ id: String, enabled: Bool) throws {
        guard let trust else { throw SecureError.disconnected }
        do { try trust.setFullAccess(id, enabled: enabled); if !enabled { drop(id) } }
        catch { disconnect(); throw error }
    }
    public func clearFullAccess() throws {
        do { try trust?.clearFullAccess() } catch { disconnect(); throw error }
    }
    public func upgradeIdentity() throws {
        disconnect()
        guard let trust else { throw SecureError.disconnected }
        try trust.upgradeIdentity()
    }
    public func revokeAll() throws {
        disconnect()
        try trust?.revokeAll()
        closeEnrollment()
    }
    private func open(_ offer: ControlOffer, generation current: UUID) {
        guard offer.id.count == 32, offer.id.allSatisfy(\.isHexDigit), UUID(uuidString: offer.clientID) != nil,
              let base, let credentials, let trust, let host else { return }
        if channels[offer.clientID] != nil { return }
        guard channels.count < 8 else { return }
        let transport = SecureTransport(); channels[offer.clientID] = transport
        let helloDeadline = ContinuousClock.now.advanced(by: .seconds(60))
        var certificate: Data?
        transport.onReady = { certificate = $0 }
        transport.onClose = { [weak self, weak transport] in
            guard let self, self.channels[offer.clientID] === transport else { return }; self.drop(offer.clientID)
        }
        transport.onPacket = { [weak self, weak transport] packet in
            guard let self, let transport, self.generation == current, self.channels[offer.clientID] === transport else { return }
            do {
                guard packet.version == 2 else { throw SecureError.protocolViolation }
                if !self.authorized.contains(offer.clientID) {
                    guard ContinuousClock.now < helloDeadline, packet.message == nil, (try JSONEncoder().encode(packet)).count <= 2048,
                          packet.type == "hello", packet.server == base.absoluteString, packet.hostID == host.id,
                          packet.clientID == offer.clientID, let nonce = packet.nonce, nonce.count == 43,
                          let certificate else { throw SecureError.unauthorized }

                    var welcome = SecurePacket(type: "welcome")
                    welcome.server = base.absoluteString; welcome.hostID = host.id; welcome.clientID = offer.clientID
                    welcome.nonce = nonce; welcome.fingerprint = DeviceIdentity.fingerprint(certificate)
                    if trust.state.peers.contains(where: { $0.id == offer.clientID }) {
                        try trust.authorizeExisting(id: offer.clientID, certificate: certificate)
                        self.finishAuthorization(offer.clientID, welcome: welcome, transport: transport)
                    } else {
                        guard packet.ceremony == 3 else { throw SecureError.unauthorized }
                        let reservation = try trust.reserve(id: offer.clientID, name: packet.name ?? "iPhone",
                            certificate: certificate, invitationID: packet.invitationID, secret: packet.secret, biometricIdentity: packet.biometricIdentity == true)
                        let hostNonce = try SecretStore.randomToken()
                        let digest = PairingTranscript.digest(server: base.absoluteString, hostID: host.id,
                            clientID: offer.clientID, invitationID: packet.invitationID!,
                            hostFingerprint: trust.state.identity.fingerprint, clientFingerprint: DeviceIdentity.fingerprint(certificate),
                            clientNonce: nonce, hostNonce: hostNonce)
                        welcome.ceremony = 3; welcome.approvalID = reservation.uuidString
                        self.pendingWelcome = welcome
                        self.candidate = PairingCandidate(id: reservation, clientID: offer.clientID, code: PairingTranscript.code(digest))
                        self.onPairingEnded?()
                        var challenge = welcome; challenge.type = "approvalRequired"; challenge.hostNonce = hostNonce
                        transport.send(challenge)
                        self.timeouts.removeValue(forKey: offer.clientID)?.cancel()
                        let seconds = min(120, trust.state.pending!.expires.timeIntervalSinceNow)
                        self.timeouts[offer.clientID] = Task { [weak self, weak transport] in
                            try? await Task.sleep(for: .seconds(max(0, seconds)))
                            guard !Task.isCancelled, let self, self.channels[offer.clientID] === transport else { return }
                            self.drop(offer.clientID)
                        }
                    }
                } else {
                    guard trust.state.peers.contains(where: { $0.id == offer.clientID && $0.certificate == certificate }),
                          packet.type == "message", var m = packet.message,
                          Self.phoneRequests.contains(m.type) else { throw SecureError.protocolViolation }
                    m.clientID = offer.clientID; self.onMessage?(m)
                }
            } catch {
                if trust.enrollmentDisabled { try? self.cancelInvitation() }
                self.drop(offer.clientID)
            }
        }
        timeouts[offer.clientID] = Task { [weak self, weak transport] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled, let self, self.channels[offer.clientID] === transport else { return }; self.drop(offer.clientID)
        }
        // This TLS admission snapshot only permits a handshake. Authorization is checked
        // again against the live, persistent trust store before any application command.
        let peers = trust.state.peers.map(\.certificate)
        let enrollment = !trust.enrollmentDisabled && (trust.state.pending.map { $0.expires > Date() && $0.attempts < 5 } ?? false)
        Task { [weak self, weak transport] in
            guard let transport else { return }
            do { try await transport.connect(base: base, path: "v2/accept/\(offer.id)", token: credentials.token, identity: trust.state.identity, server: true, accepts: { enrollment || peers.contains($0) }) }
            catch { if let self, self.channels[offer.clientID] === transport { self.drop(offer.clientID) } }
        }
    }
    private func drop(_ id: String) {
        if candidate?.clientID == id {
            closeEnrollment()
            candidate = nil; pendingWelcome = nil
            invitationTimeout?.cancel(); invitationTimeout = nil; onPairingEnded?()
            do { try trust?.cancelInvitation() } catch { disconnect() }
        }
        channels.removeValue(forKey: id)?.close(); timeouts.removeValue(forKey: id)?.cancel()
        if authorized.remove(id) != nil { var m = Message("clientDisconnected"); m.clientID = id; onMessage?(m) }
    }
    public func send(_ m: Message) {
        var p = SecurePacket(type: "message"); p.message = m
        for id in authorized where m.clientID == nil || m.clientID == id { channels[id]?.send(p) }
    }
    public func disconnect() {
        probeDeadline = nil; nextProbe = 0
        invitationTimeout?.cancel(); invitationTimeout = nil
        candidate = nil; pendingWelcome = nil; onPairingEnded?()
        try? trust?.cancelInvitation()
        inviting = nil; generation = UUID(); receiver?.cancel(); receiver = nil; control?.cancel(with: .goingAway, reason: nil); control = nil
        for id in Array(channels.keys) { drop(id) }
        connected = false; status = L10n.text("Sin conexión"); onDisconnect?()
    }
}

public struct SecurePhoneConnection: Codable {
    public let server: String
    public let credentials: ClientCredentials
    public let identity: DeviceIdentity
    public let hostFingerprint: String
    var invitation: SecureInvitation?
}

@MainActor public final class SecurePhoneRelay: ObservableObject {
    @Published public private(set) var status = L10n.text("Sin conexión")
    @Published public private(set) var failure: String?
    public private(set) var diagnostic: String?
    public var onMessage: ((Message) -> Void)?
    public var onDisconnect: (() -> Void)?
    private var transport: SecureTransport?
    @Published public private(set) var comparisonCode: String?
    private var authorized = false
    public var isConnected: Bool { authorized }
    public var isConnecting: Bool { transport != nil && !authorized }
    public private(set) var retryable = false
    private var probeDeadline: TimeInterval?
    private var nextProbe: TimeInterval = 0
    private var generation = UUID()
    private var timeout: Task<Void, Never>?
    private let api = RelayClient()
    private let account: String
    private let persist: (SecurePhoneConnection) throws -> Void
    private let makeIdentity: @Sendable (LAContext) throws -> DeviceIdentity
    private var signingContext: LAContext?
    private var connectionError: Error?
    public private(set) var saved: SecurePhoneConnection?
    public init(account: String = "secure-phone-v2") {
        self.account = account; self.persist = { try SecretStore.write($0, account: account) }
        self.makeIdentity = { try DeviceIdentity.createSecureEnclave(requireBiometry: true, context: $0) }
    }
    init(account: String, persist: @escaping (SecurePhoneConnection) throws -> Void, makeIdentity: @escaping @Sendable (LAContext) throws -> DeviceIdentity = { _ in try DeviceIdentity.create() }) {
        self.account = account; self.persist = persist; self.makeIdentity = makeIdentity
    }
    public func restore() throws -> SecurePhoneConnection? { saved = try SecretStore.read(account); return saved }
    public func pair(invitation text: String, name: String = "iPhone") async throws -> SecurePhoneConnection {
        disconnect(); connectionError = nil; let pairingGeneration = generation
        let invite = try SecureInvitation.decode(text)
        let id = UUID().uuidString, token = try SecretStore.randomToken()
        let context = LAContext(); signingContext = context
        defer { if signingContext === context { context.invalidate(); signingContext = nil } }
        let factory = makeIdentity
        let identity: DeviceIdentity
        do {
            identity = try await withTaskCancellationHandler {
                try await Task.detached { try factory(context) }.value
            } onCancel: { context.invalidate() }
            try Task.checkCancellation()
        } catch { context.invalidate(); throw error }
        guard generation == pairingGeneration else { context.invalidate(); throw SecureError.disconnected }
        let host: HostIdentity = try await api.request(URL(string: invite.server)!, path: "v2/clients", body: ["id": id, "token": token, "code": invite.code, "name": name])
        guard generation == pairingGeneration else { throw SecureError.disconnected }
        guard host.id == invite.hostID, host.code == invite.code else { throw SecureError.unauthorized }
        let next = SecurePhoneConnection(server: invite.server, credentials: ClientCredentials(clientID: id, token: token, host: host), identity: identity, hostFingerprint: invite.fingerprint, invitation: invite)
        signingContext = nil
        connect(using: next, context: context); let connectionGeneration = generation
        do {
            for _ in 0..<2800 {
                try Task.checkCancellation()
                guard generation == connectionGeneration else { throw connectionError ?? SecureError.disconnected }
                if authorized { return self.saved! }
                guard transport != nil else { throw SecureError.unauthorized }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw SecureError.disconnected
        } catch {
            if generation == connectionGeneration { disconnect() }
            throw error
        }
    }

    public func connect() {
        guard let saved else { return }
        connect(using: saved)
    }
    private func connect(using saved: SecurePhoneConnection, context: LAContext = LAContext()) {
        disconnect(); connectionError = nil
        signingContext = context
        var approvalID: String?
        let clock = ContinuousClock()
        let invitationDeadline = clock.now.advanced(by: .seconds(max(0, saved.invitation?.expires.timeIntervalSinceNow ?? 60)))
        var phaseDeadline = min(invitationDeadline, clock.now.advanced(by: .seconds(60)))
        let transport = SecureTransport(); self.transport = transport
        status = L10n.text("Conectando…")
        let nonce: String
        do { nonce = try SecretStore.randomToken() } catch { connectionFailed(error); return }
        transport.onReady = { [weak self, weak transport] _ in
            guard let self, let transport, self.transport === transport else { return }
            var hello = SecurePacket(type: "hello"); hello.server = saved.server; hello.hostID = saved.credentials.host.id
            hello.clientID = saved.credentials.clientID; hello.nonce = nonce; hello.name = "iPhone"
            hello.biometricIdentity = saved.identity.isHardwareBacked && saved.identity.requiresBiometry == true
            hello.ceremony = saved.invitation == nil ? nil : 3
            hello.invitationID = saved.invitation?.id; hello.secret = saved.invitation?.secret
            transport.send(hello)
        }
        transport.onPacket = { [weak self, weak transport] packet in
            guard let self, let transport, self.transport === transport else { return }
            do {
                guard packet.version == 2 else { throw SecureError.protocolViolation }
                if !self.authorized {
                    guard clock.now < phaseDeadline else { throw SecureError.unauthorized }
                    guard packet.server == saved.server, packet.hostID == saved.credentials.host.id,
                          packet.clientID == saved.credentials.clientID, packet.nonce == nonce,
                          packet.fingerprint == saved.identity.fingerprint else { throw SecureError.unauthorized }
                    if let invite = saved.invitation {
                        guard packet.ceremony == 3, let identifier = packet.approvalID, UUID(uuidString: identifier) != nil,
                              invite.expires > Date() else { throw SecureError.unauthorized }
                        if packet.type == "approvalRequired" {
                            guard approvalID == nil, let hostNonce = packet.hostNonce, hostNonce.count == 43 else { throw SecureError.protocolViolation }
                            approvalID = identifier
                            phaseDeadline = min(invitationDeadline, clock.now.advanced(by: .seconds(120)))
                            self.comparisonCode = PairingTranscript.code(PairingTranscript.digest(server: saved.server,
                                hostID: saved.credentials.host.id, clientID: saved.credentials.clientID, invitationID: invite.id,
                                hostFingerprint: saved.hostFingerprint, clientFingerprint: saved.identity.fingerprint,
                                clientNonce: nonce, hostNonce: hostNonce))
                            self.timeout?.cancel()
                            self.timeout = Task { [weak self, weak transport] in
                                try? await Task.sleep(for: .seconds(max(0, min(120, invite.expires.timeIntervalSinceNow))))
                                guard !Task.isCancelled, let self, self.transport === transport else { return }; self.connectionFailed(URLError(.timedOut))
                            }
                            return
                        }
                        guard approvalID == identifier else { throw SecureError.unauthorized }
                    }
                    guard packet.type == "welcome" else { throw SecureError.protocolViolation }
                    var next = saved; next.invitation = nil
                    try self.persist(next); self.saved = next
                    self.comparisonCode = nil; self.authorized = true; self.timeout?.cancel(); self.status = L10n.text("Conectado")
                    self.onMessage?(Message("welcome")); self.onMessage?(Message("hostOnline"))
                } else {
                    guard packet.type == "message", let m = packet.message else { throw SecureError.protocolViolation }
                    self.probeDeadline = nil
                    self.onMessage?(m)
                }
            } catch { self.connectionFailed(error) }
        }
        transport.onClose = { [weak self, weak transport] in guard let self, self.transport === transport else { return }; self.connectionFailed(SecureError.disconnected) }
        transport.onError = { [weak self, weak transport] error in
            guard let self, self.transport === transport else { return }
            self.connectionFailed(error)
        }
        // Pairing waits for a person on the Mac. Reconnecting does not: a dead network path after
        // the phone wakes must fail fast and retry instead of looking stuck for a minute.
        let limit: Duration = saved.invitation == nil ? Self.reconnectTimeout : .seconds(60)
        timeout = Task { [weak self, weak transport] in
            try? await Task.sleep(for: limit); guard !Task.isCancelled, let self, self.transport === transport else { return }; self.connectionFailed(URLError(.timedOut))
        }
        Task { [weak self, weak transport] in
            guard let transport else { return }
            do { try await transport.connect(base: URL(string: saved.server)!, path: "v2/connect", token: saved.credentials.token, identity: saved.identity, server: false, authenticationContext: context, accepts: { DeviceIdentity.fingerprint($0) == saved.hostFingerprint }) }
            catch { if let self, self.transport === transport { self.connectionFailed(error) } }
        }
    }
    /// False when the relay does not send notifications.
    public func registerPush(_ token: String, sandbox: Bool) async throws -> Bool {
        guard let saved, let base = URL(string: saved.server) else { throw SecureError.disconnected }
        let status = try await api.status(base, path: "v2/push/token", method: "PUT", token: saved.credentials.token, body: PushToken(token: token, sandbox: sandbox))
        if status == 204 { return true }
        if status == 404 { return false }
        throw URLError(.badServerResponse)
    }
    /// A Mac this phone no longer uses must not keep waking it.
    public func removePush(from old: SecurePhoneConnection) async {
        guard let base = URL(string: old.server) else { return }
        _ = try? await api.status(base, path: "v2/push/token", method: "DELETE", token: old.credentials.token, body: [String: String]())
    }
    public func send(_ m: Message) { guard authorized else { return }; var p = SecurePacket(type: "message"); p.message = m; transport?.send(p) }
    public func checkConnection(now: TimeInterval = ProcessInfo.processInfo.systemUptime, force: Bool = false) {
        guard authorized else { return }
        if let deadline = probeDeadline {
            if now >= deadline { connectionFailed(URLError(.timedOut)) }
            return
        }
        guard force || now >= nextProbe else { return }
        nextProbe = now + 30; probeDeadline = now + 10
        // Existing hosts answer list over the authenticated device channel.
        send(Message("list"))
    }
    nonisolated static let reconnectTimeout: Duration = .seconds(20)
    /// Failures that clear up by themselves, such as Face ID cancelled by the system while the app was
    /// still coming to the front or the keychain still locked, are retried; a person cancelling is not.
    nonisolated static func isRetryable(_ error: Error) -> Bool {
        if let secure = error as? SecureError { return secure == .disconnected }
        if let tls = error as? NIOSSLError { return tls == .uncleanShutdown }
        if let authentication = error as? LAError { return [.systemCancel, .appCancel, .notInteractive].contains(authentication.code) }
        if error is PeerProtocolGate.Failure { return false }
        let status = error as NSError
        if status.domain == NSOSStatusErrorDomain { return status.code == Int(errSecInteractionNotAllowed) }
        return true
    }
    func connectionFailed(_ error: Error) {
        connectionError = error
        let message: String
        let reason: String
        if let secure = error as? SecureError {
            message = secure.localizedDescription
            switch secure {
            case .unauthorized: reason = "identity"
            case .protocolViolation: reason = "protocol"
            case .persistence: reason = "storage"
            case .hardwareUnavailable, .biometryUnavailable: reason = "authentication"
            case .invalidInvitation, .obsoleteInvitation: reason = "invitation"
            case .disconnected: reason = "closed"
            }
        } else if (error as? URLError)?.code == .timedOut {
            reason = "timeout"
            message = L10n.text("La conexión agotó el tiempo de espera. Comprueba que el Mac esté despierto y conectado.")
        } else {
            reason = "connection"
            message = L10n.text("No se pudo establecer la conexión segura. Comprueba la red y el acceso remoto en el Mac.")
        }
        let diagnostic = "AFK connection | \(Date().ISO8601Format()) | \(authorized ? "established" : "handshake") | \(reason)"
        self.diagnostic = diagnostic
        Logger(subsystem: "app.afk", category: "connection").error("\(diagnostic, privacy: .public)")
        disconnect(failure: message)
        retryable = Self.isRetryable(error)
    }
    public func disconnect() { disconnect(failure: nil) }
    private func disconnect(failure: String?) {
        self.failure = failure
        retryable = false; probeDeadline = nil; nextProbe = 0
        signingContext?.invalidate(); signingContext = nil
        generation = UUID(); comparisonCode = nil; let closing = transport; transport = nil; closing?.close(); timeout?.cancel(); timeout = nil; authorized = false
        status = failure ?? L10n.text("Sin conexión"); onDisconnect?()
    }
}
