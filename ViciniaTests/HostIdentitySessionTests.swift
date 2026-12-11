// Vicinia tests — the Mac's address and identity through the real session:
// a non-standard port and an IPv6 address through the normal request path
// (no injected channel), first-use identities saved only once authenticated,
// refusals, an identity saved by someone else while signing in, and a
// connection saved only at its first presented desktop.
// Every identity name here is test-only.
// SPDX-License-Identifier: MIT

import Foundation
import Network
import Testing
@testable import Vicinia

@Suite("Mac address and identity through the session", .serialized)
@MainActor
struct HostIdentitySessionTests {
    private func eventually(_ timeout: Duration = .seconds(8), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    // MARK: the normal request path

    @MainActor private final class Live {
        let controller: SessionController
        let view = DesktopView(frame: .zero)
        let defaults: TestDefaults
        /// What the controller was started with.
        var source: SessionSource?
        init(controller: SessionController, defaults: TestDefaults) { self.controller = controller; self.defaults = defaults }
    }

    /// LiveRequest → controller → session configuration → control channel;
    /// nothing is injected unless a test passes its own channel.
    private func connect(_ endpoint: ConnectionEndpoint, channel: ControlChannel? = nil, slot: LiveSessionSlot = LiveSessionSlot(),
                         profile: ProfileBinding? = nil) -> Live {
        let audioSession = FakeAudioSession()
        let defaults = TestDefaults()
        let live = Live(controller: SessionController(
            channel: channel,
            evidence: EvidenceLog(),
            toolbar: SessionToolbar(defaults: defaults.defaults, assistiveTechnologyRunning: { false }, schedule: ManualSchedule().schedule),
            makeAudio: { AudioPipeline(enabled: $0, session: audioSession, output: .offline) },
            pasteboard: FakePasteboard(), slot: slot),  // parallel suites: not the app's single-session owner
            defaults: defaults)
        live.controller.attach(live.view)
        live.view.onGeometry?(ViewportGeometry(boundsPoints: CGSize(width: 1164, height: 600), displayScale: 2, safeArea: .zero,
                                               drawablePixels: CGSize(width: 2328, height: 1200),
                                               interfaceOrientation: "landscapeRight", maximumFramesPerSecond: 60))
        let source = SessionSource(id: "identity-\(UUID().uuidString)", clipURL: nil,
                                   live: LiveRequest(endpoint: endpoint, username: "tester",
                                                     password: SecretBytes("correct horse"), profile: profile))
        live.source = source
        live.controller.start(source, window: nil)
        return live
    }

    /// Stands in for the renderer: the first complete desktop of the first offer was presented.
    private func presentFirstDesktop(_ controller: SessionController, _ session: HPSSSession) async -> Bool {
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 2328, canvasHeight: 1200,
                                  pictureWidth: 2336, pictureHeight: 304, cropTop: 0, visibleHeight: 304)
        let mailbox = controller.mailbox
        return await eventually {
            mailbox.reset(generation: 11, layout: layout)
            await session.markPresented(DesktopPresentation(generation: 11, offerID: 1, geometry: FakeControlPeer.geometry,
                                                            nanos: DispatchTime.now().uptimeNanoseconds))
            return controller.phase == .streaming
        }
    }

    private static func refusal(_ result: Result<Void, ProfileStore.RepairRefusal>) -> ProfileStore.RepairRefusal? {
        if case .failure(let refusal) = result { refusal } else { nil }
    }

    /// Close, as the app does it; the attempt is revoked at once, before the session hears of it.
    private func close(_ live: Live) async {
        let session = live.controller.session
        live.controller.stop()
        #expect(session?.trustGate.isRevoked != false)
        await session?.awaitTeardown()
        live.defaults.remove()
    }

    private func fakeMac(listenHost: NWEndpoint.Host = "127.0.0.1") async throws -> (FakeHost, UInt16) {
        let host = try FakeHost(behavior: .valid, listenHost: listenHost)
        let peer = FakeControlPeer()
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        return (host, try await host.start())
    }

    /// Two fake Macs with their own keys on one address, each on its own
    /// non-standard port: each request reaches the Mac on its port, and each
    /// identity is saved under its own name — no mismatch, no merge.
    @Test func customPortsReachTheirMacsThroughTheRequestPathWithSeparateIdentities() async throws {
        let (a, portA) = try await fakeMac()
        let (b, portB) = try await fakeMac()
        let endpoints = [ConnectionEndpoint(host: "127.0.0.1", port: portA), ConnectionEndpoint(host: "127.0.0.1", port: portB)]
        let ids = endpoints.map(HostTrust.identifier(for:))
        for id in ids { try? HostKeyPinStore.forget(host: id) }
        defer { a.stop(); b.stop(); for id in ids { try? HostKeyPinStore.forget(host: id) } }
        #expect(portA != ConnectionEndpoint.defaultPort && portB != ConnectionEndpoint.defaultPort && portA != portB)
        #expect(a.fingerprint != b.fingerprint && ids == ["[127.0.0.1]:\(portA)", "[127.0.0.1]:\(portB)"])
        for (mac, endpoint) in zip([a, b], endpoints) {
            let live = connect(endpoint)
            try #require(await eventually { [.awaitingRandomAccess, .failed].contains(live.controller.phase) })
            #expect(live.controller.phase == .awaitingRandomAccess && live.controller.issue == nil)
            #expect(mac.proofs.all == [true])                                    // this Mac, on this port
            #expect(try HostKeyPinStore.pinned(host: HostTrust.identifier(for: endpoint)) == mac.fingerprint)
            #expect(live.controller.evidence?.value("control.path.family") == "ipv4")
            #expect(live.controller.evidence?.value("media.path.family") == "ipv4")
            await close(live)
        }
        #expect(a.proofs.all.count == 1 && b.proofs.all.count == 1)               // nothing crossed to the other port
    }

    /// An IPv6 literal reaches the Mac over IPv6, and media follows the
    /// address the control connection reached: same family, no IPv4 fallback.
    @Test func anIPv6AddressKeepsControlAndMediaOnIPv6() async throws {
        let (mac, port) = try await fakeMac(listenHost: "::1")
        let endpoint = try ConnectionEndpoint.parse("[::1]:\(port)").get()
        let id = HostTrust.identifier(for: endpoint)
        try? HostKeyPinStore.forget(host: id)
        defer { mac.stop(); try? HostKeyPinStore.forget(host: id) }
        let live = connect(endpoint)
        try #require(await eventually { [.awaitingRandomAccess, .failed].contains(live.controller.phase) })
        #expect(live.controller.phase == .awaitingRandomAccess && live.controller.issue == nil)
        #expect(mac.proofs.all == [true] && id == "[::1]:\(port)")
        #expect(try HostKeyPinStore.pinned(host: id) == mac.fingerprint)
        #expect(live.controller.evidence?.value("control.path.family")?.hasPrefix("ipv6") == true)
        #expect(live.controller.evidence?.value("media.path.family")?.hasPrefix("ipv6") == true)
        await close(live)
    }

    /// A refused sign-in is shown classified — no raw text, no address — and nothing is saved.
    @Test func aRefusedSignInIsShownClassified() async throws {
        let mac = try FakeHost(behavior: .wrongPassword)
        let endpoint = ConnectionEndpoint(host: "127.0.0.1", port: try await mac.start())
        let id = HostTrust.identifier(for: endpoint)
        try? HostKeyPinStore.forget(host: id)
        defer { mac.stop(); try? HostKeyPinStore.forget(host: id) }
        let live = connect(endpoint)
        try #require(await eventually { live.controller.phase == .failed })
        #expect(live.controller.issue == .authenticationFailed && live.controller.terminalTitle != nil)
        #expect(live.controller.status == ConnectionIssue.authenticationFailed.message)
        #expect(!live.controller.status.contains("127.0.0.1") && !live.controller.status.contains("SecurityResult"))
        #expect(try HostKeyPinStore.pinned(host: id) == nil)
        await close(live)
    }

    // MARK: forgetting the identity of a session

    /// A session owns its endpoint's identity in every state until its teardown
    /// has completed: signing in for the first time, signed in before the first
    /// desktop, showing the desktop, and closing. Only then can the identity be
    /// forgotten, and only as it is saved and used now; nothing reconnects and
    /// another saved identity is untouched.
    @Test func aSessionsIdentityIsForgottenOnlyAfterItsTeardownCompleted() async throws {
        let (mac, port) = try await fakeMac()
        let endpoint = ConnectionEndpoint(host: "forget-test-\(UUID().uuidString).invalid", port: ConnectionEndpoint.defaultPort)
        let trustID = HostTrust.identifier(for: endpoint), unrelated = "forget-unrelated-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appending(path: "vicinia-forget-\(UUID().uuidString)")
        try HostKeyPinStore.pin(host: unrelated, fingerprint: "aa")
        defer {
            mac.stop()
            for id in [trustID, unrelated] { try? HostKeyPinStore.forget(host: id) }
            try? FileManager.default.removeItem(at: directory)
        }
        let slot = LiveSessionSlot()
        let store = ProfileStore(directory: directory, legacyDefaults: nil, inUse: { slot.isInUse($0) }, ownsTrust: { slot.ownsTrust($0) })
        // The channel is injected, so the configured endpoint only names this test's identity.
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        let proof = SendGate(), sends = Recorder<Int>()
        proof.close()
        await channel.gateSends {
            sends.add(1)
            if sends.all.count == 4 { await proof.pass() }                       // the SRP proof
        }
        // What a confirmation shown before this session would hold for this Mac.
        let earlier = ProfileStore.IdentityRepair(endpoint: endpoint, trustIdentifier: trustID, profiles: [], fingerprint: mac.fingerprint)
        let live = connect(endpoint, channel: channel, slot: slot,
                           profile: store.binding(host: endpoint.host, port: endpoint.port, username: "tester"))

        // Signing in for the first time.
        try #require(await eventually { proof.waiting == 1 })
        #expect(store.identityRepair(for: endpoint) == .failure(.inUse))
        #expect(Self.refusal(store.forget(earlier)) == .inUse)
        proof.open()
        // Signed in, before the first desktop: the session saved the identity.
        try #require(await eventually { [.awaitingRandomAccess, .failed].contains(live.controller.phase) })
        #expect(live.controller.phase == .awaitingRandomAccess)
        #expect(try HostKeyPinStore.pinned(host: trustID) == mac.fingerprint)
        #expect(Self.refusal(store.forget(earlier)) == .inUse)
        // Showing the desktop; its connection is saved at the first one.
        let session = try #require(live.controller.session)
        try #require(await presentFirstDesktop(live.controller, session))
        #expect(Self.refusal(store.forget(earlier)) == .inUse)
        let saved = store.document.profiles.map(\.id)
        #expect(saved.count == 1)
        // Closing: still owned, in the same turn as the close and until teardown completed.
        live.controller.stop()
        #expect(slot.isTearingDown)
        #expect(Self.refusal(store.forget(earlier)) == .inUse)
        await session.awaitTeardown()
        try #require(await eventually { !slot.ownsTrust(trustID) })
        // The earlier confirmation is stale: a saved connection now uses the identity.
        #expect(Self.refusal(store.forget(earlier)) == .changed)
        #expect(try HostKeyPinStore.pinned(host: trustID) == mac.fingerprint)
        // A current confirmation names it; exactly this identity is forgotten, nothing reconnects.
        let current = try store.identityRepair(for: endpoint).get()
        #expect(current.profiles == Set(saved) && current.fingerprint == mac.fingerprint)
        #expect(Self.refusal(store.forget(current)) == nil)
        #expect(try HostKeyPinStore.pinned(host: trustID) == nil)
        #expect(try HostKeyPinStore.pinned(host: unrelated) == "aa")
        #expect(store.profile(saved[0])?.hostTrustIdentifier == nil)
        #expect(live.controller.session == nil && mac.proofs.all == [true] && !slot.isLive)
        live.defaults.remove()
        await store.flush()
    }

    /// The Mac's own pointer and display choices, else the settings for every
    /// Mac, else the features' defaults, apply as its session starts.
    /// Only the first presented desktop of the session saves the connection:
    /// a refused sign-in, Cancel while connecting or after signing in, and a
    /// Mac that drops the session before its desktop add no Mac and record no
    /// connection. A new Mac is then saved at its presented desktop.
    @Test func onlyThePresentedDesktopSavesTheConnection() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vicinia-save-\(UUID().uuidString)")
        let store = ProfileStore(directory: directory, legacyDefaults: nil)
        let refusing = try FakeHost(behavior: .wrongPassword)
        let dropping = try FakeHost(behavior: .valid)
        dropping.afterAuthentication = { channel, _ in await channel.close() }
        let (mac, port) = try await fakeMac()
        let refusingEndpoint = ConnectionEndpoint(host: "127.0.0.1", port: try await refusing.start())
        let droppingEndpoint = ConnectionEndpoint(host: "127.0.0.1", port: try await dropping.start())
        let endpoint = ConnectionEndpoint(host: "127.0.0.1", port: port)
        let ids = [refusingEndpoint, droppingEndpoint, endpoint].map(HostTrust.identifier(for:))
        for id in ids { try? HostKeyPinStore.forget(host: id) }
        defer {
            for host in [refusing, dropping, mac] { host.stop() }
            for id in ids { try? HostKeyPinStore.forget(host: id) }
            try? FileManager.default.removeItem(at: directory)
        }
        /// A Mac not saved yet (this address and account are not in the store).
        func newMac(_ endpoint: ConnectionEndpoint) -> ProfileBinding {
            store.binding(host: endpoint.host, port: endpoint.port, username: "new", name: "New Mac")
        }
        let saved = try store.create(endpoint: endpoint, username: "tester").get()
        let savedBinding: ProfileBinding = try #require(store.binding(for: saved))
        // Refused sign-in.
        let refused = connect(refusingEndpoint, profile: newMac(refusingEndpoint))
        try #require(await eventually { refused.controller.phase == .failed })
        #expect(refused.controller.issue == .authenticationFailed)
        await close(refused)
        // Cancel while connecting, for the saved Mac.
        let connecting = connect(endpoint, profile: savedBinding)
        await close(connecting)
        // Cancel after signing in, before the first desktop.
        let signedIn = connect(endpoint, profile: newMac(endpoint))
        try #require(await eventually { [.awaitingRandomAccess, .failed].contains(signedIn.controller.phase) })
        #expect(signedIn.controller.phase == .awaitingRandomAccess)
        await close(signedIn)
        // The Mac drops the session after sign-in, before its desktop.
        let dropped = connect(droppingEndpoint, profile: newMac(droppingEndpoint))
        try #require(await eventually { dropped.controller.phase == .failed })
        #expect(!dropped.controller.hasPresentedDesktop)
        await close(dropped)
        await store.flush()
        #expect(store.document.profiles.map(\.id) == [saved] && store.profile(saved)?.lastSuccessfulConnection == nil)
        #expect(ProfileStore(directory: directory, legacyDefaults: nil).document.profiles.map(\.id) == [saved])
        // The presented desktop saves the new Mac, with its name and account.
        let presented = connect(endpoint, profile: newMac(endpoint))
        try #require(await eventually { [.awaitingRandomAccess, .failed].contains(presented.controller.phase) })
        let session = try #require(presented.controller.session)
        try #require(await presentFirstDesktop(presented.controller, session))
        let added = store.document.profiles.filter { $0.id != saved }
        #expect(added.count == 1 && added.first?.name == "New Mac" && added.first?.username == "new")
        #expect(added.first?.lastSuccessfulConnection != nil)
        await close(presented)
        await store.flush()
    }

    @Test func savedPointerAndDisplayChoicesApplyAtSessionStart() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vicinia-start-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory, legacyDefaults: nil)
        let endpoint = ConnectionEndpoint(host: "start-test-\(UUID().uuidString).invalid", port: ConnectionEndpoint.defaultPort)
        let id = try store.create(endpoint: endpoint, username: "tester").get()
        let unchangedBinding: ProfileBinding = try #require(store.binding(for: id))
        let unchanged = connect(endpoint, profile: unchangedBinding)
        #expect(unchanged.controller.trackpad && unchanged.controller.profile == .retina)
        await close(unchanged)
        _ = store.setDefaults(ProfilePreferences(pointer: PointerPreference(mode: .direct)))
        _ = store.setPreferences(id, ProfilePreferences(display: DisplayPreference(profile: .moreSpace)))
        let chosenBinding: ProfileBinding = try #require(store.binding(for: id))
        let chosen = connect(endpoint, profile: chosenBinding)
        #expect(!chosen.controller.trackpad && chosen.controller.profile == .moreSpace)
        await close(chosen)
        _ = store.setPreferences(id, ProfilePreferences(pointer: PointerPreference(mode: .trackpad)))
        let ownBinding: ProfileBinding = try #require(store.binding(for: id))
        let own = connect(endpoint, profile: ownBinding)
        #expect(own.controller.trackpad && own.controller.profile == .retina)  // its own choice; display back to Default
        await close(own)
        #expect(store.profile(id)?.preferences == ProfilePreferences(pointer: PointerPreference(mode: .trackpad)))
        await store.flush()
    }

    // MARK: the session's identity step

    private struct Rig {
        let host: FakeHost, session: HPSSSession, gate: SendGate, trustID: String
        let phases: Recorder<SessionPhase>, issues: Recorder<ConnectionIssue>, run: Task<Void, Never>

        func finish() async {
            gate.open()
            await session.disconnect()
            await run.value
            host.stop()
            try? HostKeyPinStore.forget(host: trustID)
        }
    }

    /// The real session against the fake host; the channel is injected and
    /// the configured endpoint names a test-only identity. `holdSend` parks
    /// the n-th control send (4 = the SRP proof, after the identity check).
    private func session(_ behavior: FakeHost.Behavior, trustID: String = "identity-test-\(UUID().uuidString)",
                         holdSend: Int? = nil) async throws -> Rig {
        let host = try FakeHost(behavior: behavior)
        let peer = FakeControlPeer()
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await host.start()
        let gate = SendGate(), sends = Recorder<Int>()
        gate.close()
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        await channel.gateSends {
            sends.add(1)
            if sends.all.count == holdSend { await gate.pass() }
        }
        let phases = Recorder<SessionPhase>(), issues = Recorder<ConnectionIssue>()
        let evidence = EvidenceLog()
        let config = SessionConfiguration(host: trustID, port: ConnectionEndpoint.defaultPort, username: "tester",
                                          logicalWidth: 1164, logicalHeight: 600, hardwareModel: "test", osBuild: "test",
                                          osVersion: (27, 2, 1))
        let session = HPSSSession(
            config: config, password: SecretBytes("correct horse"),
            pipeline: MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: DesktopUpdateMailbox(), evidence: evidence),
            evidence: evidence, channel: channel,
            onPhase: { phase, _, issue in
                phases.add(phase)
                if let issue { issues.add(issue) }
            })
        let run = Task { await session.run() }
        return Rig(host: host, session: session, gate: gate, trustID: trustID, phases: phases, issues: issues, run: run)
    }

    /// Every refused sign-in ends the session classified, and the endpoint's
    /// identity stays unsaved: a wrong password, a failed SecurityResult, an
    /// invalid server proof, an SRP group other than the expected one, a
    /// malformed authentication envelope, and a Mac that does not offer type 33.
    @Test(arguments: [(FakeHost.Behavior.wrongPassword, ConnectionIssue.authenticationFailed),
                      (.securityResultFailure, .authenticationFailed), (.corruptM2, .verificationFailed),
                      (.wrongGroup, .verificationFailed), (.badEnvelope, .verificationFailed), (.noType33, .unsupportedHost)])
    func noIdentityIsSavedWhenAuthenticationFails(_ behavior: FakeHost.Behavior, _ expected: ConnectionIssue) async throws {
        let rig = try await session(behavior)
        await rig.run.value
        #expect(rig.phases.all.last == .failed && rig.issues.all == [expected])
        #expect(try HostKeyPinStore.pinned(host: rig.trustID) == nil)
        await rig.finish()
    }

    @Test func aChangedIdentityIsRefusedBeforeSignInAndTheSavedOneIsKept() async throws {
        let trustID = "identity-test-\(UUID().uuidString)", saved = String(repeating: "ab", count: 32)
        try HostKeyPinStore.pin(host: trustID, fingerprint: saved)
        let rig = try await session(.valid, trustID: trustID)
        await rig.run.value
        #expect(rig.issues.all == [.identityMismatch(beforeSignIn: true)])
        #expect(rig.host.identityEnvelopes.all.isEmpty && rig.host.proofs.all.isEmpty)   // no account, no proof sent
        #expect(try HostKeyPinStore.pinned(host: trustID) == saved)
        #expect(rig.session.mismatchedIdentity.fingerprint == rig.host.fingerprint)      // for the person's review only
        await rig.finish()
    }

    /// Review after a real mismatch, through the normal request path: the
    /// session stopped before signing in; Review revokes it in the same turn
    /// and hands the window this endpoint with the identity this Mac
    /// presented, once. The saved identity stays, and nothing reconnects.
    @Test func reviewHandsTheWindowTheIdentityTheMacPresented() async throws {
        let (mac, port) = try await fakeMac()
        let endpoint = ConnectionEndpoint(host: "127.0.0.1", port: port), trustID = HostTrust.identifier(for: endpoint)
        let saved = String(repeating: "ab", count: 32)
        try? HostKeyPinStore.forget(host: trustID)
        try HostKeyPinStore.pin(host: trustID, fingerprint: saved)
        defer { mac.stop(); try? HostKeyPinStore.forget(host: trustID) }
        let live = connect(endpoint)
        try #require(await eventually { live.controller.phase == .failed })
        #expect(live.controller.issue == .identityMismatch(beforeSignIn: true))
        #expect(mac.identityEnvelopes.all.isEmpty && mac.proofs.all.isEmpty)          // no account, no proof sent
        let session = try #require(live.controller.session)
        #expect(mac.fingerprint != saved && live.controller.mismatchedIdentity == mac.fingerprint)
        var exits: [SessionExit] = [], closes = 0
        let view = SessionView(source: try #require(live.source), controller: live.controller,
                               onClose: { closes += 1 }, onExit: { exits.append($0) })
        view.reviewIdentity()
        #expect(exits == [.reviewIdentity(endpoint, presented: mac.fingerprint)] && closes == 1)
        #expect(session.trustGate.isRevoked && live.controller.session == nil)        // revoked and released at once
        await session.awaitTeardown()
        #expect(try HostKeyPinStore.pinned(host: trustID) == saved)
        #expect(mac.connections.all.count == 1)                                        // nothing reconnected
        live.defaults.remove()
    }

    /// Another identity is saved for the endpoint while this session signs in:
    /// the session authenticates, then fails closed at the save; the other
    /// identity is not overwritten and no session state follows.
    @Test func anotherIdentitySavedDuringSignInFailsClosedWithoutOverwrite() async throws {
        let rig = try await session(.valid, holdSend: 4)
        #expect(await eventually { rig.gate.waiting == 1 })
        let other = String(repeating: "cd", count: 32)
        try HostKeyPinStore.pin(host: rig.trustID, fingerprint: other)
        rig.gate.open()
        await rig.run.value
        #expect(rig.host.proofs.all == [true])
        #expect(rig.issues.all == [.identityMismatch(beforeSignIn: false)])
        #expect(try HostKeyPinStore.pinned(host: rig.trustID) == other)
        #expect(rig.session.mismatchedIdentity.fingerprint == nil)
        #expect(!rig.phases.all.contains(.virtualDisplayReady))
        await rig.finish()
    }

    /// The same identity saved meanwhile (another attempt finished first): equal, so the session proceeds.
    @Test func theSameIdentitySavedDuringSignInIsAccepted() async throws {
        let rig = try await session(.valid, holdSend: 4)
        #expect(await eventually { rig.gate.waiting == 1 })
        try HostKeyPinStore.pin(host: rig.trustID, fingerprint: rig.host.fingerprint)
        rig.gate.open()
        #expect(await eventually { rig.phases.all.contains(.virtualDisplayReady) || rig.phases.all.contains(.failed) })
        #expect(!rig.phases.all.contains(.failed) && rig.issues.all.isEmpty)
        #expect(try HostKeyPinStore.pinned(host: rig.trustID) == rig.host.fingerprint)
        await rig.finish()
    }
}
