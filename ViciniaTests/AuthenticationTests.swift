// Vicinia tests — SRP-6a math reference vectors, type-33 negative paths and
// the host-key check before the account is sent.
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import Vicinia

@Suite("SRP and type-33 authentication", .serialized)
struct AuthenticationTests {
    @Test func groupIsRFC5054Prime() {
        #expect(SRPGroup.N.count == 512)
        #expect(Crypto.sha256(SRPGroup.N).hex == "4ee95187682bcb230ad26a95205f6920e84708f6251b3894329b09ec23919e33")
    }

    /// Verifies native SRP-6a key derivation and proofs against reference vectors.
    @Test func srpMatchesOracle() throws {
        let c = SRPChallenge(N: SRPGroup.N, g: [5], salt: OracleVectors.srpSalt, B: OracleVectors.srpB,
                             iterations: OracleVectors.srpIterations, options: Array("mda=SHA-512".utf8))
        let p = try SRPClient.respond(to: c, password: SecretBytes(OracleVectors.srpPassword), secretA: OracleVectors.srpA)
        #expect(p.A == OracleVectors.srpExpectedA)
        #expect(p.M1 == OracleVectors.srpM1)
        #expect(p.expectedM2 == OracleVectors.srpM2)
        #expect(p.sessionKey == OracleVectors.srpSessionKey)
    }

    /// A server public value with a leading zero byte arrives one byte short, because the Mac
    /// writes integers at minimal length, and still enters u and M1 as 512 bytes, as on the Mac.
    @Test func srpPadsAShortServerPublicValue() throws {
        #expect(OracleVectors.srpShortB.count == 511)
        let c = SRPChallenge(N: SRPGroup.N, g: [5], salt: OracleVectors.srpSalt, B: OracleVectors.srpShortB,
                             iterations: OracleVectors.srpIterations, options: Array("mda=SHA-512".utf8))
        let p = try SRPClient.respond(to: c, password: SecretBytes(OracleVectors.srpPassword), secretA: OracleVectors.srpA)
        #expect(p.A == OracleVectors.srpExpectedA)
        #expect(p.M1 == OracleVectors.srpShortBM1)
        #expect(p.expectedM2 == OracleVectors.srpShortBM2)
        #expect(p.sessionKey == OracleVectors.srpShortBSessionKey)
    }

    @Test func challengeValidation() {
        let ok = SRPChallenge(N: SRPGroup.N, g: [5], salt: [UInt8](repeating: 1, count: 32), B: [1], iterations: 1000,
                              options: Array("mda=SHA-512".utf8))
        var c = ok; c.N[100] ^= 1
        #expect(throws: SRPError.group) { try c.validate() }
        c = ok; c.g = [2]
        #expect(throws: SRPError.generator) { try c.validate() }
        c = ok; c.salt = [1, 2]
        #expect(throws: SRPError.salt) { try c.validate() }
        c = ok; c.B = []
        #expect(throws: SRPError.publicValue) { try c.validate() }
        c = ok; c.iterations = 0
        #expect(throws: SRPError.iterations) { try c.validate() }
        c = ok; c.iterations = 1_000_001
        #expect(throws: SRPError.iterations) { try c.validate() }
        c = ok; c.options = Array("mda=SHA-1".utf8)
        #expect(throws: SRPError.options) { try c.validate() }
        // B ≡ 0 (mod N) is refused before any secret computation.
        c = ok; c.B = SRPGroup.N
        #expect(throws: SRPError.publicValue) { _ = try SRPClient.respond(to: c, password: SecretBytes("x")) }
    }

    // MARK: against the fake host

    private func authenticate(_ behavior: FakeHost.Behavior, pinKey: String = "fake-\(UUID().uuidString)",
                              password: String = "correct horse", host given: FakeHost? = nil)
        async throws -> (outcome: HPSSAuthenticator.Outcome, transcript: AuthTranscript, host: FakeHost) {
        let host = try given ?? FakeHost(behavior: behavior)
        let port = try await host.start()
        defer { host.stop() }
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        try await channel.open(timeout: .seconds(5))
        defer { Task { await channel.close() } }
        let auth = HPSSAuthenticator(channel: channel, trustIdentifier: pinKey)
        var t = AuthTranscript()
        let outcome = try await auth.run(username: "tester", password: SecretBytes(password), transcript: &t)
        return (outcome, t, host)
    }

    /// The authenticator only reports a first-use key; the session saves it
    /// once authenticated (see the host identity session tests).
    @Test func validLoginVerifiesM2AndSavesNoIdentity() async throws {
        let pinKey = "fake-\(UUID().uuidString)"
        defer { try? HostKeyPinStore.forget(host: pinKey) }
        let r = try await authenticate(.valid, pinKey: pinKey)
        #expect(r.transcript.m2Verified)
        #expect(r.outcome.wrapKey == r.host.serverSessionKey)
        #expect(r.outcome.hostKey == .firstUse(fingerprint: r.host.fingerprint))
        #expect(try HostKeyPinStore.pinned(host: pinKey) == nil)
    }

    @Test func aSavedIdentityIsVerifiedAndLeftUnchanged() async throws {
        let pinKey = "fake-\(UUID().uuidString)"
        defer { try? HostKeyPinStore.forget(host: pinKey) }
        let host = try FakeHost(behavior: .valid)
        try HostKeyPinStore.pin(host: pinKey, fingerprint: host.fingerprint)
        let r = try await authenticate(.valid, pinKey: pinKey, host: host)
        #expect(r.outcome.hostKey == .matchesPin && r.transcript.m2Verified)
        #expect(try HostKeyPinStore.pinned(host: pinKey) == host.fingerprint)
    }

    @Test func aFailedSecurityResultIsRejectedDespiteAValidProof() async {
        await #expect(throws: AuthFailure.rejected("SecurityResult 1")) { _ = try await authenticate(.securityResultFailure) }
    }

    @Test func invalidM2IsRefused() async {
        await #expect(throws: AuthFailure.invalidServerProof) { _ = try await authenticate(.corruptM2) }
    }

    @Test func wrongGroupIsRefused() async {
        await #expect(throws: AuthFailure.srp(.group)) { _ = try await authenticate(.wrongGroup) }
    }

    @Test(arguments: [UInt64(0), 1_000_001, 50_000_000])
    func unsupportedCostIsRefused(_ iterations: UInt64) async {
        await #expect(throws: AuthFailure.srp(.iterations)) { _ = try await authenticate(.iterations(iterations)) }
    }

    @Test func malformedEnvelopeIsRefused() async {
        await #expect { _ = try await authenticate(.badEnvelope) } throws: { error in
            if case AuthFailure.protocolViolation(let w) = error { return w.contains("envelope framing") }
            return false
        }
    }

    @Test func wrongPasswordIsRejectedByHost() async {
        await #expect { _ = try await authenticate(.wrongPassword) } throws: { error in
            if case AuthFailure.rejected(let detail) = error { return detail.contains("empty proof envelope: step=2 x=0") }
            return false
        }
    }

    @Test func noTypeThirtyThreeNoDowngrade() async {
        await #expect(throws: AuthFailure.typeNotOffered([30, 36])) { _ = try await authenticate(.noType33) }
    }

    /// Refused before the identity envelope (the account name) or any proof is sent; the pin is unchanged.
    @Test func changedHostKeyIsRefusedBeforeTheAccountIsSent() async throws {
        let pinKey = "fake-\(UUID().uuidString)"
        let saved = String(repeating: "ab", count: 32)
        try HostKeyPinStore.pin(host: pinKey, fingerprint: saved)
        defer { try? HostKeyPinStore.forget(host: pinKey) }
        let host = try FakeHost(behavior: .valid)
        await #expect { _ = try await authenticate(.valid, pinKey: pinKey, host: host) } throws: { error in
            if case AuthFailure.hostKey(.changed) = error { return true }
            return false
        }
        #expect(host.identityEnvelopes.all.isEmpty && host.proofs.all.isEmpty)
        #expect(try HostKeyPinStore.pinned(host: pinKey) == saved)
    }

    /// Insert only: the same fingerprint again is success, another one is a
    /// conflict, and the saved one is never overwritten.
    @Test func pinsAreInsertOnly() throws {
        let pinKey = "fake-\(UUID().uuidString)"
        defer { try? HostKeyPinStore.forget(host: pinKey) }
        try HostKeyPinStore.pin(host: pinKey, fingerprint: "aa")
        try HostKeyPinStore.pin(host: pinKey, fingerprint: "aa")
        #expect(throws: HostKeyError.conflictAtCommit) { try HostKeyPinStore.pin(host: pinKey, fingerprint: "bb") }
        #expect(try HostKeyPinStore.pinned(host: pinKey) == "aa")
    }
}
