#if os(macOS)
import XCTest
import Security
@testable import AFKCore
@testable import AFKHost

@MainActor final class SecureIntegrationTests: XCTestCase {
    func testSecurePairingRealPTYReconnectAndRevocation() async throws {
        guard let server = ProcessInfo.processInfo.environment["AFK_E2EE_TEST_URL"] else { throw XCTSkip("requires the local v2 relay and PostgreSQL") }
        let historyRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: historyRoot) }
        let host = HostController(preferences: UserDefaults(suiteName: "AFK-secure-tests")!, historyDirectory: historyRoot)
        let credentials = try HostSecret(id: ProcessInfo.processInfo.environment["AFK_E2EE_HOST_ID"] ?? UUID().uuidString, token: SecretStore.randomToken())
        let account = "secure-test-\(UUID().uuidString)"
        let phone = SecurePhoneRelay(account: account, persist: { try SecretStore.write($0, account: account) }, makeIdentity: { _ in try DeviceIdentity.createSecureEnclave() })
        var testAccounts = [account, "host-trust-v2:\(try canonicalServer(server)):\(credentials.id)"]
        defer {
            phone.disconnect(); host.shutdown()
            for account in testAccounts {
                SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.jesuspaz.afk.poc", kSecAttrAccount as String: account] as CFDictionary)
            }
        }
        await host.connect(server: server, credentials: credentials)
        XCTAssertNil(host.error)
        try await until { host.relay.status == L10n.text("Conectado") }
        await host.makePairing()
        let invite = try XCTUnwrap(host.pairing)
        let invitation = try SecureInvitation.decode(invite.secret)
        try await rejectedBeforeAuthorization(host: host, invitation: invitation, wrongContext: true)
        try await rejectedBeforeAuthorization(host: host, invitation: invitation, wrongContext: false)
        try await rejectedBeforeAuthorization(host: host, invitation: invitation, wrongContext: false, legacy: true)
        var received: [Message] = []
        phone.onMessage = { received.append($0) }
        let saved = try await approvedPair(phone, invitation: invite.secret, host: host, waitPastHandshakeTimeout: true)
        try await until { received.contains { $0.type == "welcome" } }
        XCTAssertEqual(host.relay.clients.count, 1)
        // The terminal is a real PTY; only the authenticated phone can take its lease.
        let session = try XCTUnwrap(host.create(name: "Secure integration"))
        phone.send(Message("attach", sessionID: session.id))
        try await until { received.contains { $0.type == "error" } }
        XCTAssertFalse(received.contains { $0.sessionID == session.id && ["snapshot", "output"].contains($0.type) })
        XCTAssertFalse(received.contains { $0.sessions?.contains { $0.id == session.id } == true })
        host.setAccess(client: saved.credentials.clientID, session: session.id, level: .readOnly)
        try await until { received.contains { $0.sessions?.contains { $0.id == session.id && $0.canControl == false } == true } }
        received = []
        phone.send(Message("claim", sessionID: session.id))
        try await until { received.contains { $0.type == "error" } }
        XCTAssertEqual(session.lease.owner, "local")
        received = []
        phone.send(Message("create", sessionID: UUID().uuidString))
        try await until { received.contains { $0.type == "error" } }
        XCTAssertEqual(host.sessions.count, 1)
        received = []
        phone.send(Message("terminate", sessionID: session.id))
        try await until { received.contains { $0.type == "error" } }
        XCTAssertTrue(session.running)
        host.setAccess(client: saved.credentials.clientID, session: session.id, level: .control)
        phone.send(Message("claim", sessionID: session.id))
        try await until { session.lease.owner == saved.credentials.clientID }
        var input = Message("input", sessionID: session.id)
        input.epoch = session.lease.epoch; input.sequence = 1
        input.data = Data("stty echo; printf 'AFK_SECURE_%s\\n' OK\n".utf8).base64EncodedString()
        phone.send(input)
        try await until {
            let output = received.filter { $0.type == "output" }.compactMap { $0.data.flatMap { Data(base64Encoded: $0) } }.reduce(Data(), +)
            return String(decoding: output, as: UTF8.self).contains("AFK_SECURE_OK")
        }
        // Stream partial dictation and repeated synchronous UIKit-style corrections
        // through the real encrypted relay and PTY, before submitting the command.
        received = []
        var dictationSequence: UInt64 = 1
        var dictationPackets = 0
        var dropNextInput = false
        var dropNextAcknowledgement = false
        let dictation = TerminalInputBuffer(send: { bytes, retry in
            if retry == nil { dictationSequence += 1 }; dictationPackets += 1
            var edit = Message("input", sessionID: session.id)
            edit.epoch = session.lease.epoch; edit.sequence = retry ?? dictationSequence
            edit.data = bytes.base64EncodedString()
            if dropNextInput { dropNextInput = false } else { phone.send(edit) }
            return edit.sequence
        }, failed: { XCTFail("Dictation delivery timed out") })
        phone.onMessage = { message in
            received.append(message)
            if message.type == "inputAck", let sequence = message.sequence {
                if dropNextAcknowledgement { dropNextAcknowledgement = false }
                else { dictation.acknowledge(sequence) }
            }
        }
        defer { dictation.cancel() }
        func output() -> String {
            String(decoding: received.filter { $0.type == "output" }
                .compactMap { $0.data.flatMap { Data(base64Encoded: $0) } }.reduce(Data(), +), as: UTF8.self)
        }
        let hypothesis = String(repeating: "x", count: 64)
        XCTAssertTrue(dictation.append(Data(("printf 'AFK_DICTATION_%s\\n' " + hypothesis).utf8)))
        try await until { output().contains(String(repeating: "x", count: 8)) }
        for round in 0..<20 {
            for _ in 0..<64 { XCTAssertTrue(dictation.append(Data([0x7f]))) }
            XCTAssertTrue(dictation.append(Data(String(repeating: round % 2 == 0 ? "y" : "x", count: 64).utf8)))
            try await Task.sleep(for: .milliseconds(16))
        }
        for _ in 0..<64 { XCTAssertTrue(dictation.append(Data([0x7f]))) }
        XCTAssertTrue(dictation.append(Data("OK\n".utf8)))
        do { try await until { output().contains("AFK_DICTATION_OK") } }
        catch {
            print("Dictation diagnostic: packets=\(dictationPackets), connected=\(phone.status == L10n.text("Conectado")), running=\(session.running), owned=\(session.lease.owner == saved.credentials.clientID), messages=\(Dictionary(grouping: received, by: \.type).mapValues { $0.count })")
            throw error
        }
        XCTAssertLessThanOrEqual(dictationPackets, 22)
        XCTAssertEqual(session.lease.owner, saved.credentials.clientID)
        XCTAssertTrue(session.running)
        try await until { !dictation.hasPendingInput }
        received = []; dropNextAcknowledgement = true
        let beforeLostAck = dictationPackets
        dictation.append(Data("printf 'AFK_ONCE_%s\\n' OK\n".utf8))
        try await until { dictationPackets == beforeLostAck + 2 && !dictation.hasPendingInput }
        XCTAssertEqual(output().components(separatedBy: "AFK_ONCE_OK").count - 1, 1,
                       "Lost ACK must not execute the command twice")
        received = []; dropNextInput = true
        let beforeLostInput = dictationPackets
        dictation.append(Data("printf 'AFK_RETRY_%s\\n' OK\n".utf8))
        try await until { output().contains("AFK_RETRY_OK") && !dictation.hasPendingInput }
        XCTAssertEqual(dictationPackets, beforeLostInput + 2)
        // A second device cannot reuse the consumed invitation.
        let intruderAccount = "secure-test-\(UUID().uuidString)"; testAccounts.append(intruderAccount)
        let intruder = SecurePhoneRelay(account: intruderAccount, persist: { try SecretStore.write($0, account: intruderAccount) })
        defer { intruder.disconnect() }
        var intruderAuthorized = false
        intruder.onMessage = { if $0.type == "welcome" { intruderAuthorized = true } }
        do { _ = try await intruder.pair(invitation: invite.secret); XCTFail("Consumed invitation accepted") } catch { XCTAssertFalse(intruderAuthorized) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(intruderAuthorized); XCTAssertEqual(host.relay.clients.count, 1)
        await host.makePairing()
        let secondAccount = "secure-test-\(UUID().uuidString)"; testAccounts.append(secondAccount)
        let second = SecurePhoneRelay(account: secondAccount, persist: { try SecretStore.write($0, account: secondAccount) })
        defer { second.disconnect() }
        var secondMessages: [Message] = []
        second.onMessage = { secondMessages.append($0) }
        let secondSaved = try await approvedPair(second, invitation: XCTUnwrap(host.pairing).secret, host: host)
        try await until { secondMessages.contains { $0.type == "welcome" } }
        XCTAssertFalse(secondMessages.contains { $0.sessions?.contains { $0.id == session.id } == true })
        host.setAccess(client: secondSaved.credentials.clientID, session: session.id, level: .control)
        second.send(Message("attach", sessionID: session.id))
        try await until { secondMessages.contains { $0.type == "snapshot" } }
        second.send(Message("claim", sessionID: session.id))
        try await until { session.lease.owner == secondSaved.credentials.clientID }
        // Old owner input is rejected even though that device remains authenticated.
        input.sequence = 2; input.data = Data("printf FORBIDDEN_STALE_OWNER\n".utf8).base64EncodedString()
        phone.send(input)
        var resize = Message("resize", sessionID: session.id)
        resize.epoch = session.lease.epoch; resize.sequence = 1; resize.columns = 91; resize.rows = 31
        second.send(resize)
        try await until { session.feed.size.columns == 91 }
        XCTAssertFalse(secondMessages.contains { $0.data.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self).contains("FORBIDDEN_STALE_OWNER") } ?? false })
        // Opening a long session transfers only its current state, not its full recording.
        let block = Data(repeating: 65, count: 32 * 1024)
        for _ in 0..<40 { session.feed.sequence += 1; session.feed.append(block) }
        XCTAssertNil(session.feed.snapshot)
        let transferID = UUID().uuidString
        var frameData = Data(), frameSequence: UInt64?, snapshots: [TerminalViewport] = []
        var pages: [Message] = []
        phone.onMessage = { message in
            received.append(message)
            if message.type == "historyPage" { pages.append(message) }
            guard message.type == "viewport", message.viewportID == transferID else { return }
            if frameSequence != message.sequence { frameSequence = message.sequence; frameData = Data() }
            frameData.append(Data(base64Encoded: message.data ?? "") ?? Data())
            if message.historyComplete == true, let view = try? JSONDecoder().decode(TerminalViewport.self, from: frameData) {
                snapshots.append(view)
            }
            var next = Message("viewportNext", sessionID: session.id)
            next.viewportID = transferID; next.historyOffset = message.historyOffset; next.sequence = message.sequence
            phone.send(next)
        }
        var attach = Message("attach", sessionID: session.id); attach.viewportID = transferID
        phone.send(attach)
        try await until { !snapshots.isEmpty }
        XCTAssertLessThan(frameData.count, 16 * 1024)
        XCTAssertTrue(pages.isEmpty, "Opening must not eagerly fetch history")
        let view = try XCTUnwrap(snapshots.last)
        XCTAssertGreaterThan(view.historyCount, 10_000)
        var pageRequest = Message("historyPage", sessionID: session.id)
        pageRequest.viewportID = transferID; pageRequest.requestID = UUID().uuidString
        pageRequest.historyBefore = view.historyCount
        phone.send(pageRequest)
        try await until { !pages.isEmpty }
        let firstPage = try XCTUnwrap(pages.last)
        XCTAssertLessThanOrEqual(firstPage.historyRows?.count ?? 0, 64)
        XCTAssertEqual(firstPage.historyBefore, view.historyCount)
        // Denied writes must not discard a still-authorized read-only viewport.
        host.setAccess(client: saved.credentials.clientID, session: session.id, level: .readOnly)
        received = []
        phone.send(Message("claim", sessionID: session.id))
        try await until { received.contains { $0.type == "error" } }
        let snapshotCount = snapshots.count
        var continuingInput = Message("input", sessionID: session.id)
        continuingInput.epoch = session.lease.epoch; continuingInput.sequence = 2
        continuingInput.data = Data("printf 'AFK_AFTER_DENIAL_%s\\n' OK\n".utf8).base64EncodedString()
        second.send(continuingInput)
        try await until { snapshots.suffix(from: snapshotCount).contains { $0.rows.contains { $0.ansi.contains("AFK_AFTER_DENIAL_OK") } } }
        XCTAssertTrue(snapshots.suffix(from: snapshotCount).contains { $0.rows.contains { $0.ansi.contains("AFK_AFTER_DENIAL") } })
        // Removing read access immediately stops future output and further history pages.
        received = []
        host.setAccess(client: saved.credentials.clientID, session: session.id, level: .none)
        try await until { received.contains { $0.type == "sessions" && $0.sessions?.isEmpty == true } }
        // Earlier frames can already be in flight; the ordered permission update is the boundary.
        received = []
        var forbiddenPage = Message("historyPage", sessionID: session.id)
        forbiddenPage.viewportID = transferID; forbiddenPage.requestID = UUID().uuidString
        forbiddenPage.historyBefore = firstPage.historyStart
        phone.send(forbiddenPage)
        try await until { received.contains { $0.type == "error" } }
        XCTAssertFalse(received.contains { $0.type == "historyPage" })
        var afterRemoval = Message("input", sessionID: session.id)
        afterRemoval.epoch = session.lease.epoch; afterRemoval.sequence = 3
        afterRemoval.data = Data("printf POST_REMOVAL_MARKER\n".utf8).base64EncodedString()
        second.send(afterRemoval)
        try await until { secondMessages.contains { $0.data.flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self).contains("POST_REMOVAL_MARKER") } ?? false } }
        XCTAssertFalse(received.contains { $0.sessionID == session.id && ["output", "snapshot", "resized", "control"].contains($0.type) })
        host.setAccess(client: saved.credentials.clientID, session: session.id, level: .control)
        // A peer cannot forge lifecycle events reserved for the authenticated transport.
        second.send(Message("clientConnected"))
        try await until { !host.connectedClients.contains(secondSaved.credentials.clientID) }
        second.connect()
        try await until { host.connectedClients.contains(secondSaved.credentials.clientID) }
        await host.revoke(secondSaved.credentials.clientID)
        phone.disconnect(); received = []
        try await until { !host.connectedClients.contains(saved.credentials.clientID) }
        // A pinned certificate without its exact enclave key cannot authenticate.
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved.identity)) as? [String: Any])
        let otherKey = try DeviceIdentity.createSecureEnclave()
        let otherFields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(otherKey)) as? [String: Any])
        fields["enclaveKey"] = otherFields["enclaveKey"]
        let substituted = try JSONDecoder().decode(DeviceIdentity.self, from: JSONSerialization.data(withJSONObject: fields))
        let impostor = SecureTransport()
        var impostorAuthorized = false, impostorClosed = false
        let impostorNonce = try SecretStore.randomToken()
        impostor.onReady = { _ in
            // The client can finish verifying the server before the server rejects its proof.
            var hello = SecurePacket(type: "hello")
            hello.server = saved.server; hello.hostID = saved.credentials.host.id
            hello.clientID = saved.credentials.clientID; hello.nonce = impostorNonce
            impostor.send(hello)
        }
        impostor.onPacket = { if $0.type == "welcome" { impostorAuthorized = true } }
        impostor.onClose = { impostorClosed = true }
        do {
            try await impostor.connect(base: URL(string: server)!, path: "v2/connect", token: saved.credentials.token,
                identity: substituted, server: false, accepts: { DeviceIdentity.fingerprint($0) == saved.hostFingerprint })
        } catch { impostorClosed = true }
        try await until { impostorClosed }
        XCTAssertFalse(impostorAuthorized)
        XCTAssertFalse(host.connectedClients.contains(saved.credentials.clientID))
        impostor.close()
        _ = try phone.restore(); phone.connect()
        try await until { received.contains { $0.type == "welcome" } }
        await host.revoke(saved.credentials.clientID)
        XCTAssertTrue(host.relay.clients.isEmpty)
        received = []; phone.connect()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(received.contains { $0.type == "welcome" })
        // Nor can it register again as another phone with the code it kept.
        do {
            let _: HostIdentity = try await RelayClient().request(URL(string: server)!, path: "v2/clients",
                body: ["id": UUID().uuidString, "token": SecretStore.randomToken(), "code": saved.credentials.host.code, "name": "Revoked"])
            XCTFail("A revoked phone registered again")
        } catch {}
        XCTAssertNotEqual(session.lease.owner, saved.credentials.clientID)

    }
    func testConnectionHealthRecoveryPreservesSessions() async throws {
        try await withTestHost { host, accounts in
            let account = "secure-test-" + UUID().uuidString
            accounts.append(account)
            let phone = SecurePhoneRelay(account: account, persist: { try SecretStore.write($0, account: account) })
            defer { phone.disconnect() }
            var received: [Message] = []
            phone.onMessage = { received.append($0) }
            await host.makePairing()
            let saved = try await approvedPair(phone, invitation: XCTUnwrap(host.pairing).secret, host: host)
            let session = try XCTUnwrap(host.create())
            host.setAccess(client: saved.credentials.clientID, session: session.id, level: .control)
            phone.send(Message("claim", sessionID: session.id))
            try await until { session.lease.owner == saved.credentials.clientID }
            // A silent endpoint fails its health deadline; recovery keeps the same host and shell.
            let hostID = host.host?.id
            let hostProbe = ProcessInfo.processInfo.systemUptime
            host.relay.checkConnection(now: hostProbe, force: true)
            host.relay.checkConnection(now: hostProbe + 16)
            XCTAssertFalse(host.relay.connected)
            host.checkConnection()
            try await until { host.relay.connected }
            XCTAssertEqual(host.host?.id, hostID)
            XCTAssertTrue(session.running)
            received = []; phone.connect()
            try await until { received.contains { $0.type == "welcome" } }
            received = []
            phone.checkConnection(force: true)
            try await until { received.contains { $0.type == "sessions" } }
            XCTAssertTrue(phone.isConnected)
            XCTAssertNotEqual(session.lease.owner, saved.credentials.clientID)
            let phoneProbe = ProcessInfo.processInfo.systemUptime
            phone.checkConnection(now: phoneProbe, force: true)
            phone.checkConnection(now: phoneProbe + 11)
            XCTAssertFalse(phone.isConnected)
            XCTAssertTrue(phone.retryable)
            phone.connect()
            try await until { phone.isConnected }
            host.pause()
            host.checkConnection(force: true)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(host.relay.connected)
            XCTAssertFalse(host.connecting)
        }
    }
    func testATrustedPhoneAnswersAndEveryRequestKeepsTheConnection() async throws {
        try await withTestHost { host, accounts in
            let account = "secure-test-" + UUID().uuidString; accounts.append(account)
            let phone = SecurePhoneRelay(account: account, persist: { try SecretStore.write($0, account: account) })
            defer { phone.disconnect() }
            var received: [Message] = []
            phone.onMessage = { received.append($0) }
            await host.makePairing()
            let id = try await approvedPair(phone, invitation: XCTUnwrap(host.pairing).secret, host: host).credentials.clientID
            @MainActor func ask(_ title: String) throws {
                let request = try XCTUnwrap(DecisionRequest(data: Data("{\"title\":\"\(title)\"}".utf8)))
                XCTAssertNil(host.decisions.add(request, call: .init(verb: "ask", id: UUID().uuidString, session: nil), source: "Bot", sessionID: nil, botID: nil))
            }
            try ask("Private?")
            // Without trust every request is refused, and the phone stays connected.
            for type in SecureHostRelay.phoneRequests.sorted() where !["list", "viewportNext", "historyPage"].contains(type) {
                received = []
                var m = Message(type, sessionID: UUID().uuidString); m.decisionID = host.decisions.pending.first?.id; m.answer = ["yes"]
                phone.send(m)
                do { try await until { received.contains { $0.type == "error" } } } catch { XCTFail("\(type) was not answered"); throw error }
            }
            XCTAssertTrue(phone.isConnected); XCTAssertEqual(host.decisions.pending.count, 1)
            XCTAssertFalse(received.contains { $0.decisions != nil })
            host.access.setTrustedClients([id]); received = []
            try ask("Deploy?")
            try await until { received.contains { $0.type == "decisionAlert" && $0.decisions?.map(\.title) == ["Deploy?"] && $0.sound == true } }
            var m = Message("answerDecision"); m.decisionID = host.decisions.pending.last?.id; m.answer = ["yes"]; phone.send(m)
            try await until { received.contains { $0.type == "recentDecisions" && $0.decisions?.first?.answer == ["yes"] } }
            XCTAssertTrue(phone.isConnected)
            // The Go side of this test counts what reaches its fake Apple server: this question, once.
            let accepted = try await phone.registerPush(String(repeating: "ab", count: 32), sandbox: false)
            XCTAssertTrue(accepted)
            try ask("Wake me?")
            try await Task.sleep(for: .seconds(1))
            // Neither a phone that lost its trust nor any after revoking all is woken again,
            // although the relay still knows them.
            var pushed: [[String]] = []
            host.push = { clients, _ in pushed.append(clients) }
            try ask("Told?"); XCTAssertEqual(pushed, [[id]]); pushed = []
            await host.setTrustedAccess(id, enabled: false)
            try ask("Untrusted?"); XCTAssertTrue(pushed.isEmpty)
            host.access.setTrustedClients([id]); host.revokeAllDevices()
            try ask("Revoked?"); XCTAssertTrue(pushed.isEmpty); XCTAssertTrue(host.access.trustedClients.isEmpty); XCTAssertTrue(host.relay.clients.isEmpty)
        }
    }
    func testConsentCancellationConcurrencyAndPhonePersistence() async throws {
        try await withTestHost { host, accounts in
            try await pendingRejectionAndPersistenceFailure(host: host, accounts: &accounts)
        }
    }
    func testAllSessionCommandsRejectedWhilePending() async throws {
        try await withTestHost { host, _ in try await rejectedPendingCommands(host: host) }
    }
    func testHistoryRequestRejectedWhilePending() async throws {
        try await withTestHost { host, _ in
            try await rejectedPendingCommands(host: host, commands: ["viewportNext", "historyPage"])
        }
    }
    private func withTestHost(_ operation: (HostController, inout [String]) async throws -> Void) async throws {
        guard let server = ProcessInfo.processInfo.environment["AFK_E2EE_TEST_URL"] else { throw XCTSkip("requires the local v2 relay and PostgreSQL") }
        let preferences = UserDefaults(suiteName: "AFK-secure-tests")!
        // A pause from an earlier run would otherwise keep this host offline.
        preferences.removeObject(forKey: "remoteAccessPaused")
        let host = HostController(preferences: preferences)
        let credentials = try HostSecret(id: ProcessInfo.processInfo.environment["AFK_E2EE_HOST_ID"] ?? UUID().uuidString, token: SecretStore.randomToken())
        var accounts = ["host-trust-v2:\(try canonicalServer(server)):\(credentials.id)"]
        defer {
            host.shutdown(); preferences.removeObject(forKey: "remoteAccessPaused")
            for account in accounts {
                SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.jesuspaz.afk.poc", kSecAttrAccount as String: account] as CFDictionary)
            }
        }
        await host.connect(server: server, credentials: credentials)
        XCTAssertNil(host.error)
        try await until { host.relay.connected }
        try await operation(host, &accounts)
    }
    private func pendingRejectionAndPersistenceFailure(host: HostController, accounts: inout [String]) async throws {
        let account = "secure-test-\(UUID().uuidString)"; accounts.append(account)
        var failSave = false
        let phone = SecurePhoneRelay(account: account, persist: {
            if failSave { throw SecureError.persistence }
            try SecretStore.write($0, account: account)
        })
        defer { phone.disconnect() }
        await host.makePairing()
        let first = try await approvedPair(phone, invitation: XCTUnwrap(host.pairing).secret, host: host)
        phone.disconnect()
        await host.makePairing()
        let invitation = try XCTUnwrap(host.pairing).secret
        let task = Task { try await phone.pair(invitation: invitation) }
        try await until { phone.comparisonCode != nil }
        let candidate = try XCTUnwrap(host.relay.candidate)
        XCTAssertEqual(phone.saved?.credentials.clientID, first.credentials.clientID)
        let otherAccount = "secure-test-\(UUID().uuidString)"; accounts.append(otherAccount)
        let other = SecurePhoneRelay(account: otherAccount, persist: { try SecretStore.write($0, account: otherAccount) })
        defer { other.disconnect() }
        do { _ = try await other.pair(invitation: invitation); XCTFail("Second candidate replaced first") } catch {}
        XCTAssertEqual(host.relay.candidate?.id, candidate.id)
        XCTAssertEqual(host.relay.candidate?.code, phone.comparisonCode)
        try host.relay.cancelInvitation()
        do { _ = try await task.value; XCTFail("Rejected candidate accepted") } catch {}
        XCTAssertThrowsError(try host.relay.approvePairing(candidate.id))
        XCTAssertEqual(host.relay.clients.count, 1)
        XCTAssertEqual(phone.saved?.credentials.clientID, first.credentials.clientID)
        do { _ = try await phone.pair(invitation: invitation); XCTFail("Cancelled invitation reused") } catch {}
        await host.makePairing()
        let replacement = try XCTUnwrap(host.pairing).secret
        failSave = true
        do { _ = try await approvedPair(phone, invitation: replacement, host: host); XCTFail("Failed phone save reported success") } catch {}
        XCTAssertEqual(phone.saved?.credentials.clientID, first.credentials.clientID)
        let disk: SecurePhoneConnection = try XCTUnwrap(SecretStore.read(account))
        XCTAssertEqual(disk.credentials.clientID, first.credentials.clientID)
        XCTAssertEqual(host.relay.clients.count, 2) // Mac committed: orphan remains revocable.
        for client in host.relay.clients { try await host.relay.revoke(client.id) }
    }
    private func approvedPair(_ phone: SecurePhoneRelay, invitation: String, host: HostController, waitPastHandshakeTimeout: Bool = false) async throws -> SecurePhoneConnection {
        let previousCount = host.relay.clients.count
        var result: Result<SecurePhoneConnection, Error>?
        let task = Task {
            do { let saved = try await phone.pair(invitation: invitation); result = .success(saved); return saved }
            catch { result = .failure(error); throw error }
        }
        defer { task.cancel() }
        try await until { (host.relay.candidate != nil && phone.comparisonCode != nil) || result != nil }
        if let result { return try result.get() }
        let candidate = try XCTUnwrap(host.relay.candidate)
        XCTAssertEqual(candidate.code, phone.comparisonCode)
        XCTAssertEqual(host.relay.clients.count, previousCount)
        XCTAssertFalse(host.connectedClients.contains(candidate.clientID))
        if waitPastHandshakeTimeout {
            try await Task.sleep(for: .seconds(16))
            XCTAssertEqual(host.relay.candidate?.id, candidate.id)
            XCTAssertEqual(phone.comparisonCode, candidate.code)
            XCTAssertEqual(host.relay.clients.count, previousCount)
        }
        try host.relay.approvePairing(candidate.id)
        return try await task.value
    }
    private func rejectedPendingCommands(host: HostController, commands: [String] = ["list", "create", "attach", "input", "resize", "claim", "release", "renew", "terminate"]) async throws {
        for command in commands {
            await host.makePairing()
            let invitation = try SecureInvitation.decode(XCTUnwrap(host.pairing).secret)
            let id = UUID().uuidString, token = try SecretStore.randomToken(), identity = try DeviceIdentity.create()
            let _: HostIdentity = try await RelayClient().request(URL(string: invitation.server)!, path: "v2/clients",
                body: ["id": id, "token": token, "code": invitation.code, "name": "Pending test"])
            let wire = SecureTransport()
            var closed = false, leaked = false
            wire.onClose = { closed = true }
            wire.onReady = { _ in
                var hello = SecurePacket(type: "hello"); hello.server = invitation.server; hello.hostID = invitation.hostID
                hello.clientID = id; hello.nonce = token; hello.invitationID = invitation.id; hello.secret = invitation.secret
                hello.ceremony = 3
                wire.send(hello)
            }
            wire.onPacket = { packet in
                if packet.type == "approvalRequired" {
                    var message = SecurePacket(type: "message"); message.message = Message(command, sessionID: UUID().uuidString)
                    wire.send(message)
                } else { leaked = true }
            }
            try await wire.connect(base: URL(string: invitation.server)!, path: "v2/connect", token: token,
                identity: identity, server: false, accepts: { DeviceIdentity.fingerprint($0) == invitation.fingerprint })
            try await until { closed }
            wire.close()
            XCTAssertFalse(leaked, command); XCTAssertTrue(host.relay.clients.isEmpty, command)
            XCTAssertNil(host.relay.candidate); XCTAssertTrue(host.sessions.isEmpty)
        }
    }
    private func rejectedBeforeAuthorization(host: HostController, invitation: SecureInvitation, wrongContext: Bool, legacy: Bool = false) async throws {
        let token = try SecretStore.randomToken(), id = UUID().uuidString
        let api = RelayClient(), identity = try DeviceIdentity.create()
        let _: HostIdentity = try await api.request(URL(string: invitation.server)!, path: "v2/clients", body: ["id": id, "token": token, "code": invitation.code, "name": "Rejected test"])
        let wire = SecureTransport(); defer { wire.close() }
        var closed = false, accepted = false
        wire.onClose = { closed = true }
        wire.onPacket = { if $0.type == "welcome" { accepted = true } }
        wire.onReady = { _ in
            if wrongContext || legacy {
                var packet = SecurePacket(type: "hello")
                packet.server = legacy ? invitation.server : "https://different-origin.invalid"; packet.hostID = invitation.hostID
                packet.clientID = id; packet.nonce = token; packet.invitationID = invitation.id; packet.secret = invitation.secret
                wire.send(packet)
            } else {
                var packet = SecurePacket(type: "message"); packet.message = Message("create", sessionID: UUID().uuidString)
                wire.send(packet)
            }
        }
        try await wire.connect(base: URL(string: invitation.server)!, path: "v2/connect", token: token, identity: identity, server: false, accepts: { DeviceIdentity.fingerprint($0) == invitation.fingerprint })
        try await until { closed }
        XCTAssertFalse(accepted); XCTAssertTrue(host.relay.clients.isEmpty); XCTAssertTrue(host.sessions.isEmpty)
    }
    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 {
            if condition() { return }; try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Secure integration condition timed out", file: file, line: line)
        throw SecureError.disconnected
    }
}
#endif
