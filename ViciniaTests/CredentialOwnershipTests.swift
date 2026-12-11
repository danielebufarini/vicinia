// Vicinia tests — credential ownership: one owner for the password
// across authentication and teardown.
// SPDX-License-Identifier: MIT
//
// The real HPSSSession against the loopback fake host. Authentication and
// teardown are held at chosen points with gates, so every interleaving below
// is constructed, not won by timing.

import Foundation
import Testing
@testable import Vicinia

@Suite("Credential ownership", .serialized)
struct CredentialOwnershipTests {
    static let salt = [UInt8](repeating: 7, count: 32)
    static let password = "correct horse"

    static func derive(_ secret: SecretBytes) throws -> [UInt8] {
        try SRPClient.derivePrivateKey(salt: salt, iterations: 2, password: secret).padded(64)
    }

    /// True when nothing can be derived from `secret` any more.
    static func isSpent(_ secret: SecretBytes) -> Bool {
        do { _ = try derive(secret); return false } catch { return "\(error)".contains("credentials") }
    }

    private func eventually(_ timeout: Duration = .seconds(8), _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    // MARK: the container

    /// One derivation consumes the password; a second finds nothing.
    @Test func passwordIsConsumedByItsSingleUse() throws {
        let secret = SecretBytes(Self.password)
        #expect(try Self.derive(secret) == Self.derive(SecretBytes(Self.password)))
        #expect(Self.isSpent(secret))
    }

    /// A wiped password (teardown, repeated or not) derives nothing — in
    /// particular not the key of an empty password.
    @Test func wipedPasswordDerivesNothing() {
        let secret = SecretBytes(Self.password)
        secret.wipe()
        secret.wipe()
        #expect(Self.isSpent(secret))
    }

    // MARK: the session

    private struct Rig {
        let host: FakeHost, session: HPSSSession, pipeline: MediaPipeline, secret: SecretBytes
        let phases: Recorder<SessionPhase>, sendGate: SendGate
        let run: Task<Void, Never>, pinHost: String

        func finish() {
            host.stop()
            try? HostKeyPinStore.forget(host: pinHost)
        }
    }

    /// The real session against the fake host. `holdSend` parks the n-th
    /// control send (3 = the identity envelope, before derivation; 4 = the SRP
    /// proof, after derivation).
    private func start(_ behavior: FakeHost.Behavior = .valid, holdSend: Int? = nil) async throws -> Rig {
        let pinHost = "cred-ownership-\(UUID().uuidString)"           // never saved before: always a first use
        let host = try FakeHost(behavior: behavior)
        let peer = FakeControlPeer()
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await host.start()
        let sendGate = SendGate(), sends = Recorder<Int>()
        sendGate.close()
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        await channel.gateSends {
            sends.add(1)
            if sends.all.count == holdSend { await sendGate.pass() }
        }
        let phases = Recorder<SessionPhase>()
        let evidence = EvidenceLog()
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil,
                                     mailbox: DesktopUpdateMailbox(), evidence: evidence)
        // The channel is injected; the configured endpoint names the saved identity (its pin entry).
        let config = SessionConfiguration(host: pinHost, port: ConnectionEndpoint.defaultPort, username: "tester", logicalWidth: 1164,
                                          logicalHeight: 600, hardwareModel: "test", osBuild: "test", osVersion: (27, 2, 1))
        let secret = SecretBytes(Self.password)
        let session = HPSSSession(
            config: config, password: secret, pipeline: pipeline, evidence: evidence, channel: channel,
            onPhase: { phase, _, _ in phases.add(phase) })
        let run = Task { await session.run() }
        return Rig(host: host, session: session, pipeline: pipeline, secret: secret, phases: phases,
                   sendGate: sendGate, run: run, pinHost: pinHost)
    }

    /// Starts `disconnect()` and holds its teardown at the media-queue hop: the
    /// session is finished and has ended the credential's lifetime, while the
    /// control connection is still open. `signal()` lets the teardown complete.
    private func holdTeardownBeforeClose(_ rig: Rig) async -> (task: Task<Void, Never>, hold: DispatchSemaphore) {
        let hold = DispatchSemaphore(value: 0)
        rig.pipeline.queue.async { hold.wait() }
        let session = rig.session
        let task = Task { await session.disconnect() }
        #expect(await eventually { rig.phases.all.contains(.disconnecting) })
        _ = await session.pendingWrites                               // actor round trip: teardown is at its first suspension
        return (task, hold)
    }

    /// The session is closed while authentication waits to send the identity
    /// envelope (before the challenge, hence before derivation); the connection
    /// is still open when authentication resumes. It must not derive anything
    /// from the password teardown has wiped: no proof — in particular none for
    /// an empty password — reaches the host.
    @Test func teardownBeforeDerivationSendsNoProof() async throws {
        let rig = try await start(holdSend: 3)
        #expect(await eventually { rig.sendGate.waiting == 1 })
        let teardown = await holdTeardownBeforeClose(rig)
        rig.sendGate.open()
        await rig.run.value                                           // authentication ended on its own
        #expect(rig.host.proofs.all.isEmpty)
        #expect(Self.isSpent(rig.secret))
        teardown.hold.signal()
        await teardown.task.value
        await rig.session.disconnect()                                // repeated teardown: no effect
        #expect(rig.phases.all == [.connecting, .rfbHandshake, .authenticating, .disconnecting, .idle])
        rig.finish()
    }

    /// The session is closed after the derivation, with the proof about to be
    /// sent; the host then accepts it. The password was used intact, and the
    /// late success must not continue the finished session.
    @Test func authenticationFinishingAfterTeardownIsDiscarded() async throws {
        let rig = try await start(holdSend: 4)
        #expect(await eventually { rig.sendGate.waiting == 1 })       // derived; the proof is not yet on the wire
        let teardown = await holdTeardownBeforeClose(rig)
        rig.sendGate.open()
        await rig.run.value
        #expect(rig.host.proofs.all == [true])                        // the host verified the proof and answered
        #expect(rig.phases.all.last == .disconnecting)                // nothing of the session ran on that answer
        #expect(try HostKeyPinStore.pinned(host: rig.pinHost) == nil) // and no identity was saved from it
        #expect(Self.isSpent(rig.secret))
        teardown.hold.signal()
        await teardown.task.value
        #expect(rig.phases.all == [.connecting, .rfbHandshake, .authenticating, .disconnecting, .idle])
        rig.finish()
    }

    /// The session is closed while a step of the handshake after the sign-in
    /// is being sent (8 = the last request before the display is announced,
    /// 9 = the switch to encrypted control), and the send then completes over
    /// the connection still open. A session that is ending only ends: it
    /// reports no progress from that step.
    @Test(arguments: [8, 9])
    func aHandshakeStepFinishingAfterTheCloseReportsNoProgress(_ send: Int) async throws {
        let rig = try await start(holdSend: send)
        #expect(await eventually { rig.sendGate.waiting == 1 })
        let reached = rig.phases.all
        #expect(reached == [.connecting, .rfbHandshake, .authenticating] + (send == 9 ? [.virtualDisplayReady] : []))
        let teardown = await holdTeardownBeforeClose(rig)
        rig.sendGate.open()
        await rig.run.value                                           // the handshake ended on its own
        teardown.hold.signal()
        await teardown.task.value
        #expect(rig.phases.all == reached + [.disconnecting, .idle])
        rig.finish()
    }

    /// Close is signalled the way the controller does it, at once (the trust
    /// gate is revoked), while the proof is held; the session itself has not
    /// heard of the close when the host accepts. Authenticated and M2-verified
    /// as it is, the attempt saves no identity, and it ends as a close.
    @Test func closeSignalledDuringAuthenticationSavesNoIdentity() async throws {
        let rig = try await start(holdSend: 4)
        #expect(await eventually { rig.sendGate.waiting == 1 })
        rig.session.trustGate.revoke()
        rig.sendGate.open()
        await rig.run.value
        #expect(rig.host.proofs.all == [true])
        #expect(try HostKeyPinStore.pinned(host: rig.pinHost) == nil)
        #expect(!rig.phases.all.contains(.failed) && rig.phases.all.last == .idle)
        #expect(!rig.phases.all.contains(.virtualDisplayReady))
        rig.finish()
    }

    /// A refused authentication (here: before any derivation) ends the
    /// credential's lifetime as well.
    @Test func failedAuthenticationEndsTheCredentialLifetime() async throws {
        let rig = try await start(.wrongGroup)
        await rig.run.value
        #expect(rig.phases.all.last == .failed)
        #expect(rig.host.proofs.all.isEmpty)
        #expect(Self.isSpent(rig.secret))
        await rig.session.disconnect()
        rig.finish()
    }

    /// A completed login has consumed the password; closing afterwards is clean.
    @Test func successfulAuthenticationConsumesThePassword() async throws {
        let rig = try await start()
        #expect(await eventually { rig.phases.all.contains(.virtualDisplayReady) || rig.phases.all.contains(.failed) })
        #expect(!rig.phases.all.contains(.failed))
        #expect(rig.host.proofs.all == [true])
        #expect(Self.isSpent(rig.secret))
        #expect(try HostKeyPinStore.pinned(host: rig.pinHost) == rig.host.fingerprint)   // first use, saved once authenticated
        await rig.session.disconnect()
        await rig.run.value
        #expect(rig.phases.all.last == .idle)
        rig.finish()
    }
}

/// A teardown wipe and a derivation use the same password concurrently: each
/// waits in its own task at one gate, and both are released together, so
/// either can reach the password first. Whatever the order, the derivation
/// yields the key of the intact password or is refused because the password
/// is gone, and the password is spent afterwards. Which of the two happens is
/// not asserted. (Also the Thread Sanitizer case.)
@Suite("Credential race")
struct CredentialRaceTests {
    @Test(.timeLimit(.minutes(1))) func wipeRacingDerivationYieldsTheRightKeyOrNothing() async throws {
        let expected = try CredentialOwnershipTests.derive(SecretBytes(CredentialOwnershipTests.password))
        for _ in 0..<200 {
            let secret = SecretBytes(CredentialOwnershipTests.password)
            let gate = SendGate()
            gate.close()
            let derivation = Task.detached { () -> Result<[UInt8], any Error> in
                await gate.pass()
                return Result { try CredentialOwnershipTests.derive(secret) }
            }
            let wipe = Task.detached {
                await gate.pass()
                secret.wipe()
            }
            while gate.waiting < 2 { await Task.yield() }                 // both wait at the gate
            gate.open()
            await wipe.value
            switch await derivation.value {
            case .success(let key): #expect(key == expected)
            case .failure(let error): #expect(error as? SRPError == .credentials)
            }
            #expect(CredentialOwnershipTests.isSpent(secret))
        }
    }
}
