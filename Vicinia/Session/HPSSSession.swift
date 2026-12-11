// Vicinia — native HPSS Adaptive session: one serialized owner for the
// state machine, authentication, encrypted control, display/media negotiation
// and teardown.
// SPDX-License-Identifier: MIT
//
// Ordering, verified on the macOS 27.2.1 host: plaintext ViewerInfo +
// 0x12, 0x1d, SetEncodings (without 1010) → plaintext FBU carrying the 1103
// rekey → 0x12 toggle → encrypted SetEncodings → media-init message 1 →
// one 0x1c + FBU request → answer (message 2) or error (message 3).
// Own viewer identity, exact-length plaintext reads, fail-closed records,
// one offer and at most one fresh-key retry.

import Foundation
import Network
import Synchronization

enum SessionPhase: String, Sendable {
    case idle, connecting, rfbHandshake, authenticating, encryptedControl, virtualDisplayReady
    case awaitingMediaInit, mediaNegotiating, awaitingRandomAccess, streaming, disconnecting, failed
    case resizing, hostReconfiguring
}

enum SessionFailure: Error, CustomStringConvertible {
    case otherConsoleUser
    case noMediaInit
    case offerRefused(String)
    case noAnswer
    case adaptiveUnavailable(String)
    case protocolViolation(String)
    case mediaLost(String)
    /// The address the control connection reached is unknown, so media has no destination.
    case mediaPathUnavailable

    var description: String {
        switch self {
        case .otherConsoleUser: "another user is logged in at the Mac (SessionSelect); not supported"
        case .noMediaInit: "Adaptive unavailable: no media-init message 1"
        case .offerRefused(let w): "Adaptive offer refused by the Mac: \(w)"
        case .noAnswer: "Adaptive unavailable: no answer to the media offer"
        case .adaptiveUnavailable(let w): "Adaptive unavailable: \(w)"
        case .protocolViolation(let w): "control protocol violation: \(w)"
        case .mediaLost(let w): "video from the Mac stopped (\(w)); close and reconnect"
        case .mediaPathUnavailable: "media path unavailable: the control connection's address is unknown"
        }
    }
}

struct SessionConfiguration: Sendable {
    var host: String
    var port: UInt16 = 5900
    var username: String
    var logicalWidth: Int
    var logicalHeight: Int
    var hidpiScale: Double = 2
    var clientName = "Vicinia 0.1"
    var hardwareModel: String
    var osBuild: String
    var osVersion: (Int, Int, Int)
    /// What the audio description asks the host for (field 4 of the offer).
    var audio: AudioRequest = .suppressed
    /// How this Mac is reached: the video stream every offer of the session asks for.
    var mode: ConnectionMode = .localNetwork
    /// How long the control connection may take to open (shorter for an
    /// automatic reconnection, within what remains of its budget).
    var openTimeout: Duration = .seconds(45)
}

// MARK: shared accessory write boundary

/// Local authorization of one accessory write: the session generation and the
/// operation number of the grant in force. Never sent to the Mac.
struct AccessoryToken: Hashable, Sendable {
    let generation: UInt64
    let operation: UInt64
}

/// One accessory producer; each may have one message queued or in flight.
struct AccessoryProducer: Hashable, Sendable {
    let name: String
    static let clipboard = AccessoryProducer(name: "clipboard")
    static let files = AccessoryProducer(name: "files")
}

/// Result of one accessory write. Three stages are kept apart: sealing (the
/// record exists, under the gate), network handoff (Network.framework
/// processed the bytes) and remote execution, which this protocol never
/// confirms: there is no acknowledgement, so no outcome means "applied".
/// Admission refusals are never a session failure.
enum AccessoryOutcome: Equatable, Sendable {
    /// Sealed and handed to the network stack: possibly delivered, never
    /// recalled, never confirmed as applied by the Mac.
    case submitted
    /// Revoked, or the session ended, before it was sealed: never sent.
    case cancelled
    /// Sealing or the network handoff failed: delivery is unknown, and the
    /// session takes its normal failure path (terminal, like any control write).
    case failed
    /// Larger than one accessory message may be (explicit size limitation).
    case tooLarge(limit: Int)
    /// The accessory budget or this producer's single slot is occupied: not queued.
    case busy
    /// No authorized, established session: not queued.
    case unavailable
}

/// The one place a first-use host key is saved. Closing the session revokes
/// the attempt synchronously; the save and the revocation take one lock, so
/// they are ordered: a save that takes the lock first has completed before the
/// close takes effect, and after `revoke()` returns nothing is saved.
final class TrustCommitGate: Sendable {
    private let revoked = Mutex(false)
    func revoke() { revoked.withLock { $0 = true } }
    var isRevoked: Bool { revoked.withLock { $0 } }
    /// Runs `save` only while the attempt is not revoked, holding the lock throughout.
    func commit(_ save: () throws -> Void) throws {
        try revoked.withLock { revoked throws in
            guard !revoked else { throw CancellationError() }
            try save()
        }
    }
}

/// The identity a Mac presented when it did not match the one saved for its
/// address: kept only for the person's review of that mismatch, never logged.
final class PresentedIdentity: Sendable {
    private let value = Mutex<String?>(nil)
    func record(_ fingerprint: String) { value.withLock { $0 = fingerprint } }
    var fingerprint: String? { value.withLock { $0 } }
}

/// The accessory authorization that the serialized drain checks before
/// sealing. A revocation waits for a seal already in progress; no accessory
/// write is sealed after `revoke()` returns.
final class AccessoryGate: Sendable {
    private let current = Mutex<AccessoryToken?>(nil)
    func grant(_ token: AccessoryToken) { current.withLock { $0 = token } }
    func revoke() { current.withLock { $0 = nil } }
    /// The grant in force now (nil while revoked).
    var token: AccessoryToken? { current.withLock { $0 } }
    func isValid(_ token: AccessoryToken) -> Bool { current.withLock { $0 == token } }
    /// Seals only while `token` is current, holding the gate meanwhile; nil when it is not.
    func sealing(_ token: AccessoryToken, _ seal: () throws -> [UInt8]) throws -> [UInt8]? {
        try current.withLock { current throws -> [UInt8]? in current == token ? try seal() : nil }
    }
}

private struct AccessoryRevoked: Error {}

/// What the control reader hands to the clipboard owner (never logged).
enum ClipboardEvent: Sendable {
    /// MiscStatus command 2: the Mac pasteboard changed.
    case remoteChanged
    /// One complete 0x1f message, still compressed.
    case content([UInt8])
    /// A 0x1f message beyond the inbound bound, discarded unread.
    case oversize(compressed: Int)
}

/// What the control reader hands to the file transfer owner (never logged).
enum FileEvent: Sendable {
    /// One 0x22 message: the reader waits until the owner has taken it, so
    /// received file data is written at the pace it is read, never buffered whole.
    case copy(FileCopyWire.Message)
    /// One complete 0x20 message (the Mac's drag), still compressed.
    case drag([UInt8])
    /// A 0x20 message beyond the inbound bound, discarded unread.
    case dragOversize(compressed: Int)
    /// 0x1e: where a drag started by this client was dropped (raw path, nil if overlong).
    case dropDestination(drag: UInt32, path: [UInt8]?)
}

actor HPSSSession {
    private let config: SessionConfiguration
    private var password: SecretBytes?
    private let channel: ControlChannel
    nonisolated let pipeline: MediaPipeline
    private let audio: AudioPipeline?
    private let evidence: EvidenceLog
    private let onPhase: @Sendable (SessionPhase, String, ConnectionIssue?) -> Void
    /// The Keychain account of this endpoint's identity.
    private let trustIdentifier: String
    /// The address the control connection reached (family and IPv6 zone
    /// included), sampled once it was ready; media is sent there.
    private var controlPeer: NWEndpoint.Host?
    private var records: RecordLayer?
    private var transport: MediaTransport?
    /// The stream description of the latest video answer (stripe count, LTRP flag), paired with the offer it answers.
    private var answerVideo: (offer: UInt64, value: MediaOffer.VideoAnswer)?
    private var pending: [UInt8] = []
    private(set) var phase: SessionPhase = .idle
    private var layout: DisplayLayout?
    private var desired: DisplayRequest
    private var lastRequested: DisplayRequest
    private var mediaInitSerial = 0
    private var consumedMediaInit = 0
    private var boundPorts: (audio: UInt16, video: UInt16)?
    private var offerSerial: UInt64 = 0
    private var currentOffer: UInt64 = 0
    private var offeredGeometry: DesktopGeometry?
    private var resizeSerial = 0
    private var resizing: (id: Int, request: DisplayRequest, sent: UInt64)?
    private var transitionTimeout: Task<Void, Never>?
    private var hasPresentedDesktop = false
    /// The first accepted Internet answer starts one budget, even if the
    /// host replaces the offer before a desktop can be shown.
    private var firstPictureDeadline: ContinuousClock.Instant?
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    private var resizeTimes: [Double] = []
    #endif
    private var mediaPorts: (audio: UInt16, video: UInt16)?
    private var stats: [String: Int] = [:]
    private var finished = false
    private var tearingDown = false
    private var teardownComplete = false
    private var teardownWaiters: [CheckedContinuation<Void, Never>] = []
    private var input = InputState()
    /// Client messages this connection's host declared in ServerInit.
    private(set) var hostCommands: HostCommands?
    private var cursors = CursorCache()
    var onInputEpoch: (@Sendable (UInt64, Bool) -> Void)?
    var onCursor: (@Sendable (CursorImage?, Bool) -> Void)?
    /// Seconds without media while streaming (nil: media is flowing again).
    var onMediaStall: (@Sendable (Double?) -> Void)?
    func bindMediaStall(_ handler: @escaping @Sendable (Double?) -> Void) { onMediaStall = handler }
    private var onClipboard: (@Sendable (ClipboardEvent) -> Void)?
    func bindClipboard(_ handler: @escaping @Sendable (ClipboardEvent) -> Void) { onClipboard = handler }
    private var onFiles: (@Sendable (FileEvent) async -> Void)?
    func bindFiles(_ handler: @escaping @Sendable (FileEvent) async -> Void) { onFiles = handler }
    /// Bytes of an oversize clipboard or drag payload still to be skipped as records arrive.
    private var discardRemaining = 0

    // MARK: media recovery: bounded, no automatic reconnect

    private func mediaLiveness(_ event: MediaLiveness) async {
        guard !finished, phase == .streaming else { return }
        switch event {
        case .stalled(let seconds):
            stats["mediaStallReports", default: 0] += 1
            onMediaStall?(seconds)
        case .resumed:
            onMediaStall?(nil)
        case .lost(let seconds):
            await failMedia(String(format: "no media for %.0f s", seconds))
        case .unshown(let seconds):
            await failMedia(String(format: "pictures kept arriving for %.0f s but none could be shown", seconds))
        }
    }

    /// Media cannot be recovered. The control channel is still trusted, so held
    /// input is released before the session ends with a readable failure.
    private func failMedia(_ reason: String, offer: UInt64? = nil) async {
        guard !finished, !tearingDown else { return }
        if let offer {
            guard offer == currentOffer, [.streaming, .awaitingRandomAccess].contains(phase) else { return }
        }
        enterFailed(SessionFailure.mediaLost(reason))
        await teardown()
    }

    func bindInput(epoch: @escaping @Sendable (UInt64, Bool) -> Void,
                   cursor: @escaping @Sendable (CursorImage?, Bool) -> Void) {
        onInputEpoch = epoch; onCursor = cursor
    }

    func dispatchInput(_ event: RemoteInput, epoch: UInt64) async {
        guard input.accepts(epoch: epoch) else { return }
        do {
            try await sendWrite(.input(event, epoch: epoch))
            stats["inputDispatches", default: 0] += 1
        } catch { await fail(error) }
    }

    /// Non-terminal release of dispatched presses. Completion has the existing
    /// writer/network-stack acceptance meaning; it is not a remote receipt ack.
    /// Keep the epoch intact, and reject transitions on both sides of the await.
    func releaseInputForOverflow(epoch: UInt64) async -> Bool {
        guard input.accepts(epoch: epoch), phase == .streaming,
              !finished, !tearingDown, records != nil else { return false }
        do {
            try await sendWrite(.release) // an empty ledger still awaits the serialized barrier
            return input.accepts(epoch: epoch) && phase == .streaming
                && !finished && !tearingDown && records != nil
        } catch {
            await fail(error)
            return false
        }
    }

    private func suspendInput() async throws {
        input.invalidate() // close gate BEFORE the first suspension
        stats["inputInvalidations", default: 0] += 1
        onInputEpoch?(input.epoch, false)
        // Always await the drain, including when an up is already in flight.
        try await sendWrite(.release)
    }

    func pollCursor() async {
        guard !finished, phase == .streaming else { return }
        do { try await sendSealed(RFB.framebufferUpdateRequest(incremental: true, w: 1, h: 1)) }
        catch { await fail(error) }
    }

    private func enableInput(_ geometry: DesktopGeometry) {
        input.activate(geometry)
        onInputEpoch?(input.epoch, true)
    }

    /// `channel`: tests inject their own; the app always uses the default.
    init(config: SessionConfiguration, password: SecretBytes, pipeline: MediaPipeline, evidence: EvidenceLog,
         channel: ControlChannel? = nil, audio: AudioPipeline? = nil,
         onPhase: @escaping @Sendable (SessionPhase, String, ConnectionIssue?) -> Void) {
        self.config = config
        self.password = password
        self.channel = channel ?? ControlChannel(host: config.host, port: config.port)
        self.pipeline = pipeline
        self.audio = audio
        self.evidence = evidence
        self.trustIdentifier = HostTrust.identifier(for: ConnectionEndpoint(host: config.host, port: config.port))
        self.onPhase = onPhase
        let initial = DisplayRequest(viewportPixels: CGSize(width: Double(config.logicalWidth) * config.hidpiScale,
                                                            height: Double(config.logicalHeight) * config.hidpiScale),
                                     profile: config.hidpiScale == 2 ? .retina : .moreSpace)
        desired = initial
        lastRequested = initial
    }

    /// A session that is ending only ends: a step that was still in flight
    /// when the teardown began reports no progress afterwards.
    private func enter(_ p: SessionPhase, _ detail: String = "", issue: ConnectionIssue? = nil) {
        if tearingDown, ![.disconnecting, .idle, .failed].contains(p) { return }
        phase = p
        evidence.set("session.phase.\(p.rawValue)", ISO8601DateFormatter().string(from: Date()) + (detail.isEmpty ? "" : " \(detail)"))
        onPhase(p, detail, issue)
    }

    /// The address family only, never the address (diagnostics).
    private static func family(_ host: NWEndpoint.Host?) -> String {
        switch host {
        case .ipv4?: "ipv4"
        case .ipv6(let address)?: address.interface == nil ? "ipv6" : "ipv6 with zone"
        default: "unknown"
        }
    }

    /// The failure as shown and logged: its classification only.
    private func enterFailed(_ error: any Error) {
        let issue = ConnectionIssue(classifying: error)
        if let auth = error as? AuthFailure, case .hostKey(.changed(_, let presented)) = auth {
            mismatchedIdentity.record(presented)
        } else if case .changed(_, let presented)? = error as? HostKeyError {
            mismatchedIdentity.record(presented)
        }
        evidence.set("session.failure", "\(phase.rawValue): \(error)")
        enter(.failed, issue.code, issue: issue)
    }

    // MARK: lifecycle

    /// Runs the session until failure or `disconnect()`.
    func run() async {
        guard !finished else { return }             // disconnected before it started: never connect
        do {
            try await negotiate()
            try await controlLoop()
        } catch {
            if !finished {
                if error is CancellationError, trustGate.isRevoked {
                    await disconnect()                  // closed by the person: not a failure
                } else {
                    enterFailed(error)
                    await teardown(releasingInput: false)
                }
            }
        }
    }

    /// A coherent, completely initialized desktop was actually presented.
    /// An old drawable callback cannot complete a newer resize/offer.
    func markPresented(_ p: DesktopPresentation) async {
        guard !finished, !tearingDown, phase == .awaitingRandomAccess, p.offerID == currentOffer,
              p.geometry == offeredGeometry, pipeline.isCurrent(generation: p.generation) else { return }
        if let firstPictureDeadline, ContinuousClock.now >= firstPictureDeadline {
            await failMedia("first desktop picture timed out")
            return
        }
        hasPresentedDesktop = true
        firstPictureDeadline = nil
        transitionTimeout?.cancel(); transitionTimeout = nil
        evidence.set("media.presented.offer\(p.offerID)", "generation \(p.generation) \(p.geometry.summary) nanos \(p.nanos)")
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        if let r = resizing {
            let elapsed = Double(p.nanos - r.sent) / 1e6
            resizeTimes.append(elapsed)
            evidence.set("resize.result.\(r.id)", "\(p.geometry.summary); offer \(p.offerID) gen \(p.generation); first coherent presentation \(ms(elapsed)) ms")
            evidence.set("resize.timesMs", resizeTimes.map { ms($0) }.joined(separator: ","))
            evidence.set("resize.distributionMs", distribution(resizeTimes))
        }
        #endif
        resizing = nil
        enableInput(p.geometry)
        enter(.streaming)
        do { try await sendResizeIfReady() } catch { await fail(error) }
    }

    /// Latest viewport/profile wins; at most one request remains in flight.
    func requestResize(_ request: DisplayRequest) async {
        guard !finished else { return }
        desired = request
        do { try await sendResizeIfReady() } catch { await fail(error) }
    }

    private func sendResizeIfReady() async throws {
        guard phase == .streaming, input.enabled, resizing == nil, desired != lastRequested else { return }
        try await suspendInput()
        resizeSerial += 1
        let request = desired
        lastRequested = request
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        let sent = DispatchTime.now().uptimeNanoseconds
        #else
        let sent: UInt64 = 0                    // read only by the resize latency evidence
        #endif
        resizing = (resizeSerial, request, sent)
        currentOffer = 0
        enter(.resizing, request.summary)
        armTransitionTimeout()
        if let transport { await onMediaQueue { transport.suspend() } }
        guard !finished else { return }
        evidence.set("resize.request.\(resizeSerial)", "\(request.summary); nanos \(resizing!.sent)")
        try await sendSealed(request.message)
    }

    private func armTransitionTimeout(until requested: ContinuousClock.Instant = ContinuousClock.now + .seconds(4)) {
        guard !tearingDown else { return }              // no transition is under way any more
        transitionTimeout?.cancel()
        let deadline = min(requested, firstPictureDeadline ?? requested)
        transitionTimeout = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.transitionExpired()
        }
    }

    /// The ordinary limit still applies to silence. Only recovery of the
    /// current offer can use the rest of the first picture's budget.
    private func initialRecoveryStarted(offer: UInt64) {
        guard phase == .awaitingRandomAccess, offer == currentOffer, let firstPictureDeadline else { return }
        armTransitionTimeout(until: firstPictureDeadline)
    }

    private func transitionExpired() async {
        guard !Task.isCancelled, !finished, !tearingDown, phase != .streaming else { return }
        if let deadline = firstPictureDeadline, phase == .awaitingRandomAccess || ContinuousClock.now >= deadline {
            await failMedia("first desktop picture timed out")
            return
        }
        if let r = resizing { evidence.set("resize.result.\(r.id)", "FAIL: timed out in \(phase.rawValue)") }
        await fail(SessionFailure.adaptiveUnavailable("display transition timed out in \(phase.rawValue); reconnect manually"))
    }

    private func fail(_ error: Error) async {
        guard !finished else { return }
        enterFailed(error)
        await teardown(releasingInput: false)
    }

    /// Returns once a teardown that has begun is complete (fixed media ports
    /// are free again). Called after `run()` returned or after `disconnect()`.
    func awaitTeardown() async {
        guard !teardownComplete else { return }
        await withCheckedContinuation { teardownWaiters.append($0) }
    }

    func disconnect() async {
        if tearingDown {
            if !teardownComplete { await withCheckedContinuation { teardownWaiters.append($0) } }
            return
        }
        guard !finished else { return }
        enter(.disconnecting)
        await teardown()
        enter(.idle)
    }

    /// The control connection is cancelled at once, from any context, without
    /// waiting for this actor (background time ran out): nothing more reaches
    /// the Mac, release or otherwise.
    nonisolated func cancelControlImmediately() {
        channel.cancelImmediately()
    }

    /// Ends a teardown that could not finish in time, fail closed: a queued
    /// release is abandoned (never sent over a connection being cut), input
    /// discarded and writes abandoned; the media and audio cleanup of the
    /// teardown under way still completes before it reports completion.
    func forceAbortTeardown() async {
        await teardown(releasingInput: false)
    }

    private func teardown(releasingInput: Bool = true) async {
        if tearingDown {
            if !releasingInput, !finished {
                // A control failure may arrive while normal teardown awaits
                // the mandatory-release barrier. Abort that queued release too.
                input.discard()
                onInputEpoch?(input.epoch, false)
                finished = true
                abandonWrites()
                await channel.close()
            }
            return
        }
        tearingDown = true
        trustGate.revoke()
        defer {
            teardownComplete = true
            for waiter in teardownWaiters { waiter.resume() }
            teardownWaiters.removeAll()
        }
        audio?.terminate()                       // revoke audio before awaiting input release
        if releasingInput, records != nil { try? await suspendInput() }
        else {
            // Preserve fail-closed behavior: never emit release records
            // after control authentication/framing failed.
            input.discard()
            onInputEpoch?(input.epoch, false)
        }
        // After the barrier, which may close an open precision gesture.
        hostCommands = nil; input.precisionScroll = false
        finished = true
        abandonWrites()
        if !releasingInput { await channel.close() }
        cursors = CursorCache()
        onCursor?(nil, false)
        transitionTimeout?.cancel(); transitionTimeout = nil
        password?.wipe(); password = nil
        let transport = self.transport, pipeline = self.pipeline
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            pipeline.queue.async {
                transport?.stop()
                pipeline.resetStream()
                #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                pipeline.publishEvidence()
                #endif
                c.resume()
            }
        }
        self.transport = nil
        await channel.close()
        await audio?.stopAndDrain()
        stats["scroll.precisionEvents"] = input.precisionSteps
        stats["scroll.momentumEvents"] = input.momentumSteps
        stats["scroll.wheelPulses"] = input.wheelPulses
        if input.droppedPulses > 0 { stats["scroll.droppedPulses"] = input.droppedPulses }
        evidence.set("control.counters", stats.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        evidence.set("session.teardown", ISO8601DateFormatter().string(from: Date()))
    }

    // MARK: negotiation

    private func negotiate() async throws {
        enter(.connecting)
        try await channel.open(timeout: config.openTimeout)
        let reached = await channel.remoteHost
        controlPeer = reached
        evidence.set("control.path.family", Self.family(reached))
        enter(.rfbHandshake)
        guard let password else { throw SessionFailure.protocolViolation("credentials consumed") }
        var transcript = AuthTranscript()
        let authenticator = HPSSAuthenticator(channel: channel, trustIdentifier: trustIdentifier)
        enter(.authenticating)
        let outcome: HPSSAuthenticator.Outcome
        do {
            outcome = try await authenticator.run(username: config.username, password: password, transcript: &transcript)
        } catch {
            recordAuth(transcript, outcome: "\(error)")
            throw error
        }
        self.password = nil
        // Authentication runs off this actor, so teardown may have begun
        // meanwhile. Its result is then void: nothing more is sent and no
        // session state is created from it.
        guard !finished else {
            recordAuth(transcript, outcome: "M2 verified; discarded: session closed during authentication")
            throw CancellationError()
        }
        // First use: the identity is saved only now, after SecurityResult 0
        // and M2, while this attempt is still current (no await since the
        // check above; the gate orders the save against a close).
        if case .firstUse(let fingerprint) = outcome.hostKey {
            let trustIdentifier = self.trustIdentifier
            do {
                try trustGate.commit { try HostKeyPinStore.pin(host: trustIdentifier, fingerprint: fingerprint) }
            } catch {
                recordAuth(transcript, outcome: "M2 verified; identity not saved")
                throw error
            }
        } else if trustGate.isRevoked {
            // The saved identity matched, but a Close revoked this attempt
            // before its result was accepted: the late result starts nothing.
            recordAuth(transcript, outcome: "M2 verified; discarded: session closed during authentication")
            throw CancellationError()
        }
        recordAuth(transcript, outcome: "accepted; M2 verified")
        let wrapKey = outcome.wrapKey

        // ClientInit / ServerInit.
        try await channel.send([0xC1])
        var si = ByteReader(try await channel.read(24, timeout: .seconds(10), "ServerInit"))
        let sw = try si.u16(), sh = try si.u16()
        try si.skip(16)
        let nameLength = Int(try si.u32())
        guard nameLength <= 4096 else { throw SessionFailure.protocolViolation("ServerInit name length") }
        let name = try await channel.read(nameLength, timeout: .seconds(5), "ServerInit name")
        // Accepted client messages are declared per connection: only this
        // session's input encoder may use them.
        hostCommands = HostCommands(serverName: name)
        input.precisionScroll = hostCommands?.accepts(HostCommands.precisionScroll) == true
        evidence.set("rfb.serverInit", "\(sw)x\(sh)")
        evidence.set("rfb.hostCommands", hostCommands?.summary ?? "none declared")
        if let peek = try await channel.peek(4, timeout: .milliseconds(500)), peek == [0x00, 0x4A, 0x00, 0x01] {
            throw SessionFailure.otherConsoleUser
        }

        // Cleartext prelude + display + opening SetEncodings.
        let os = config.osVersion
        let identity = RFB.ViewerIdentity(osVersion: (UInt32(os.0), UInt32(os.1), UInt32(os.2)))
        try await channel.send(RFB.viewerInfo(identity) + RFB.setEncryptionStart)
        evidence.set("rfb.viewerIdentity", "viewer_app=0x\(String(identity.viewerApp, radix: 16)) app=0.1.0 os=\(os.0).\(os.1).\(os.2) (Vicinia; capability bitmap kept)")
        try await Task.sleep(for: .milliseconds(100))
        try await channel.send(lastRequested.message)
        try await channel.send(RFB.setEncodings(RFB.openingEncodings))
        enter(.virtualDisplayReady, "requested \(config.logicalWidth)x\(config.logicalHeight) @\(config.hidpiScale)")

        // Plaintext reply carrying the 1103 rekey (+ possibly media message 1).
        var sawMessage1 = false
        while records == nil {
            let type = try await channel.read(1, timeout: .seconds(10), "plaintext reply")[0]
            switch type {
            case 0x14:
                let head = try await channel.read(3, timeout: .seconds(5), "misc status")
                _ = try await channel.read(Int(head[1]) << 8 | Int(head[2]), timeout: .seconds(5), "misc status body")
            case 0x00:
                let head = try await channel.read(3, timeout: .seconds(5), "update header")
                for _ in 0 ..< (Int(head[1]) << 8 | Int(head[2])) {
                    var rh = ByteReader(try await channel.read(12, timeout: .seconds(5), "rect header"))
                    try rh.skip(8)
                    let enc = try rh.i32()
                    switch enc {
                    case 1103:
                        let rekey = try await channel.read(36, timeout: .seconds(5), "rekey")
                        records = try RecordLayer(rekey: rekey, wrapKey: wrapKey)
                    case 1010, 1011:
                        let n = try await channel.read(2, timeout: .seconds(5), "media size")
                        let body = try await channel.read(Int(n[0]) << 8 | Int(n[1]), timeout: .seconds(5), "media body")
                        if enc == 1010, let m = MediaStreamMessage(body) { if try await noteMedia(m) { sawMessage1 = true } }
                    default:
                        throw SessionFailure.protocolViolation("unexpected plaintext encoding \(enc)")
                    }
                }
            default:
                throw SessionFailure.protocolViolation(String(format: "unexpected plaintext message 0x%02x", type))
            }
        }
        try await channel.send(RFB.setEncryptionToggle)
        enter(.encryptedControl)
        try await sendSealed(RFB.setEncodings(RFB.hpEncodings))

        // Media-init message 1 (ports) must precede the offer.
        enter(.awaitingMediaInit)
        let deadline = ContinuousClock.now + .seconds(3)
        while !sawMessage1 && mediaPorts == nil {
            let left = deadline - ContinuousClock.now
            guard left > .zero, try await channel.awaitData(timeout: left) else { throw SessionFailure.noMediaInit }
            for m in try await readMessages() { if case .media(let mm) = m, mm.kind == 1 { sawMessage1 = true } }
        }
        try await negotiateMedia()
    }

    /// Only called by the control reader, after an actual, unconsumed message 1.
    private func negotiateMedia() async throws {
        guard !finished, let ports = mediaPorts, mediaInitSerial > consumedMediaInit else { throw SessionFailure.noMediaInit }
        consumedMediaInit = mediaInitSerial
        let transport: MediaTransport
        if let existing = self.transport, let boundPorts, boundPorts == ports {
            transport = existing
        } else {
            // Media goes to the address the control connection reached, in its
            // family and zone; without one there is no destination (no fallback).
            guard let remote = controlPeer else { throw SessionFailure.mediaPathUnavailable }
            if case .name = remote { throw SessionFailure.mediaPathUnavailable }
            if let existing = self.transport { await onMediaQueue { existing.stop() } }
            // Stopping the predecessor suspended this negotiation: if teardown
            // began meanwhile, nothing new is published or bound.
            guard !tearingDown, !finished else { throw CancellationError() }
            transport = MediaTransport(pipeline: pipeline, evidence: evidence, tiles: config.mode.tilesPerFrame,
                                       decodingOrderNumbers: config.mode.decodingOrderNumbers, audio: audio)
            self.transport = transport
            evidence.set("media.path.family", Self.family(remote))
            // Queued in the same actor turn as the publication: a teardown that
            // captures this transport queues its stop after this bind, and a
            // transport that is already stopped refuses the bind and with it
            // the callbacks below.
            try await onMediaQueueThrowing { [weak self] in
                try transport.bind(remote: remote, audioPort: ports.audio, videoPort: ports.video)
                transport.onLiveness = { event in Task { await self?.mediaLiveness(event) } }
            }
            boundPorts = ports
        }
        try await suspendInput()
        enter(.mediaNegotiating)
        armTransitionTimeout()
        var canvas: (Int, Int)?
        for attempt in 1...2 {
            guard !finished else { return }
            offerSerial += 1
            currentOffer = offerSerial
            let offer = try MediaOffer.make(clientName: config.clientName, hardwareModel: config.hardwareModel,
                                            osBuild: config.osBuild, audio: config.audio, mode: config.mode)
            let offerID = currentOffer
            try await onMediaQueueThrowing {
                try transport.configure(keys: offer.keys, videoSSRC: offer.videoSSRC, audioSSRC: offer.audioSSRC, offerID: offerID)
            }
            try await sendSealed(offer.message)
            try await sendSealed(RFB.framebufferUpdateRequest(incremental: false))
            evidence.set("media.offer.\(currentOffer)", "message1 \(consumedMediaInit), attempt \(attempt); 0x1c \(offer.message.count) B, mode \(config.mode.negotiatorMode), flags 0x\(String(config.mode.configFlags, radix: 16)), tiles \(config.mode.tilesPerFrame), HEVC bank, audio f4=\(config.audio.preferredBitRate); fresh SRTP contexts")
            canvas = try await awaitAnswer(timeout: .milliseconds(1200))
            if canvas != nil { break }
        }
        guard !finished else { return }
        guard let answered = canvas else { throw SessionFailure.noAnswer }
        // The desktop is the display's backing size. The answered canvas must be
        // that desktop; the stream's own parameter sets must then still fit it.
        guard let geometry = layout?.geometry,
              case let (cw, ch) = (Int(geometry.backing.width), Int(geometry.backing.height)),
              config.mode.canvasFits(answered, desktop: (cw, ch)) else {
            throw SessionFailure.adaptiveUnavailable("media canvas disagrees with authoritative single-display layout")
        }
        let offerID = currentOffer
        // The answer must confirm the offered stream structure, or name none:
        // a stream of any other picture count is not received as the offered one.
        let video = answerVideo.flatMap { $0.offer == offerID ? $0.value : nil }
        let offeredTiles = config.mode.tilesPerFrame
        let answeredTiles = video?.tiles.map { "\($0)" } ?? "none"
        guard MediaOffer.answerConfirms(tiles: video?.tiles, offered: offeredTiles) else {
            evidence.set("media.tiles.offer\(offerID)", "offered \(offeredTiles) answered \(answeredTiles) rejected")
            throw SessionFailure.adaptiveUnavailable(
                "the Mac answered \(answeredTiles) stripe pictures per update to an offer of \(offeredTiles)")
        }
        evidence.set("media.tiles.offer\(offerID)", "offered \(offeredTiles) answered \(answeredTiles)")
        offeredGeometry = geometry
        if config.mode == .internet, !hasPresentedDesktop, firstPictureDeadline == nil {
            // Allow the six-second media recovery plus trigger and presentation time.
            firstPictureDeadline = ContinuousClock.now + .seconds(7)
        }
        enter(.awaitingRandomAccess, "canvas \(cw)x\(ch)")
        let ltrp = video?.ltrp ?? .absent("no answer for this offer")
        let starting = firstPictureDeadline != nil
        await onMediaQueue { [weak self, pipeline] in
            pipeline.onFailure = { reason in Task { await self?.failMedia(reason, offer: offerID) } }
            if starting {
                pipeline.onInitialRecovery = { Task { await self?.initialRecoveryStarted(offer: offerID) } }
            }
            // The video leg carries HEVC only: MediaTransport drops every other payload type.
            transport.referenceAcknowledgments(answer: ltrp, codec: .hevc, offerID: offerID)
            transport.canvasKnown(width: cw, height: ch, geometry: geometry, offerID: offerID)
            transport.startFeedback()
        }
    }

    private func recordAuth(_ t: AuthTranscript, outcome: String) {
        evidence.set([
            "auth.securityTypes": "\(t.securityTypes)", "auth.hostKeyFingerprint": t.hostKeyFingerprint,
            "auth.pin": t.pinStatus, "auth.iterations": "\(t.iterations)", "auth.options": t.options,
            "auth.challengeFraming": t.challengeFraming, "auth.proofFraming": t.proofFraming,
            "auth.m2Verified": "\(t.m2Verified)", "auth.outcome": outcome, "auth.rejectionWire": t.rejectionWire,
        ])
    }

    private func awaitAnswer(timeout: Duration) async throws -> (Int, Int)? {
        let deadline = ContinuousClock.now + timeout
        while true {
            let left = deadline - ContinuousClock.now
            guard left > .zero, try await channel.awaitData(timeout: left) else { return nil }
            var answered = false, answerCanvas: (Int, Int)?
            for m in try await readMessages() {
                guard case .media(let mm) = m else { continue }
                if mm.kind == 3 { throw SessionFailure.offerRefused(mm.summary) }
                if mm.kind == 2 {
                    answered = true
                    if let c = MediaOffer.canvas(inAnswer: mm.body) { answerCanvas = (c.0, c.1) }
                    evidence.set("media.answer", "\(mm.summary) canvas=\(answerCanvas.map { "\($0.0)x\($0.1)" } ?? "absent")")
                    let video = MediaOffer.videoAnswer(mm.body)              // video blob only, by the answer's lengths
                    answerVideo = (currentOffer, video)
                    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
                    evidence.set("media.answer.ltrp", video.ltrp.description)
                    #endif
                }
            }
            if answered {
                if let answerCanvas { return answerCanvas }
                if let layout {
                    evidence.set("media.canvasSource", "authoritative display layout (answer carried no canvas; SPS must confirm)")
                    return (layout.backingWidth, layout.backingHeight)
                }
                throw SessionFailure.adaptiveUnavailable("answer without canvas and no display layout")
            }
        }
    }

    // MARK: encrypted control

    private enum Handled { case media(MediaStreamMessage), other }

    // Actor reentrancy permits input, release and negotiation to overlap while
    // Network.framework completes a send. Queue events/messages in call order;
    // one drain preserves both RFB transitions and encrypted record sequence.
    // Seal only at dispatch so obsolete input can be dropped without CBC gaps.
    private var outbound: [(ControlWrite, CheckedContinuation<Void, Error>)] = []
    private var outboundBytes = 0
    private var sending = false
    /// Writes queued behind the one being sent (read-only; used by session tests).
    var pendingWrites: Int { outbound.count }
    /// Accessory writes among them (read-only; used by session tests).
    var queuedAccessories: Int { outbound.filter { if case .accessory = $0.0 { true } else { false } }.count }
    /// Queued-byte guard of the shared writer: reaching it is terminal for every writer.
    static let controlBacklogLimit = 1 << 20
    /// Accessory writes are admitted only while the whole queue stays within
    /// this budget, keeping a quarter of the guard for input, release,
    /// transition and cursor writes. It is also the largest accessory message:
    /// a 0x1f message is one indivisible RFB message, so it cannot be chunked.
    static let accessoryBudget = 768 << 10
    nonisolated let accessoryGate = AccessoryGate()
    /// Revoked by teardown and, synchronously, by the controller's Close.
    nonisolated let trustGate = TrustCommitGate()
    /// Set when the Mac presented another identity than the saved one.
    nonisolated let mismatchedIdentity = PresentedIdentity()
    /// Producers with one accessory message queued or in flight.
    private var accessoryProducers: Set<AccessoryProducer> = []
    /// The accessory write taken from the queue and being sealed or sent: no
    /// longer in `outboundBytes`, still part of the accessory budget.
    private var accessoryInFlightBytes = 0

    /// Non-terminal admission: an accessory write that does not fit is refused
    /// here, before the shared writer, and can never reach the session fail path.
    /// One message per producer; the caller awaits it before the next.
    func sendAccessory(_ message: [UInt8], token: AccessoryToken, producer: AccessoryProducer) async -> AccessoryOutcome {
        guard message.count <= Self.accessoryBudget else {
            stats["accessory.tooLarge", default: 0] += 1
            return .tooLarge(limit: Self.accessoryBudget)
        }
        guard !finished, !tearingDown, records != nil, accessoryGate.isValid(token) else { return .unavailable }
        guard !accessoryProducers.contains(producer),
              outboundBytes + accessoryInFlightBytes + message.count <= Self.accessoryBudget else {
            stats["accessory.busy", default: 0] += 1
            return .busy
        }
        accessoryProducers.insert(producer)
        defer { accessoryProducers.remove(producer) }
        do {
            try await sendWrite(.accessory(message, token))
            stats["accessory.submitted", default: 0] += 1
            return .submitted
        } catch is AccessoryRevoked {
            return .cancelled
        } catch let error as ChannelError where error == .closed("session ended") {
            return .cancelled                       // abandoned in the queue by teardown: never sealed
        } catch {
            stats["accessory.failed", default: 0] += 1
            await fail(error)                       // a transport or record failure is terminal, as for input
            return .failed
        }
    }

    /// The Mac declared native file copy (0x22) for this connection and does
    /// not restrict it to observing (server flag bit 0).
    var acceptsFileCopy: Bool {
        guard !finished, !tearingDown, let hostCommands else { return false }
        return hostCommands.accepts(FileCopyWire.messageType) && hostCommands.flags & 1 == 0
    }

    /// Stops one file transfer this client opened. Like the input release it
    /// ends a remote effect and carries no content, so it is an ordinary
    /// ordered control write, also sent after a revocation; the Mac answers
    /// nothing. Never terminal for the session.
    func stopFileCopy(transfer: UInt32) async {
        guard transfer != 0, !finished, !tearingDown, records != nil else { return }
        stats["files.stop", default: 0] += 1
        try? await sendSealed(FileCopyWire.stop(transfer: transfer))
    }

    /// After a revocation: drops queued accessory writes whose token is no
    /// longer current; their callers learn they were never sent. The write
    /// being sent, if any, is not recalled.
    func purgeAccessories() {
        var kept: [(ControlWrite, CheckedContinuation<Void, Error>)] = []
        for entry in outbound {
            if case .accessory(_, let token) = entry.0, !accessoryGate.isValid(token) {
                outboundBytes -= entry.0.queuedByteCount
                stats["accessory.purged", default: 0] += 1
                entry.1.resume(throwing: AccessoryRevoked())
            } else {
                kept.append(entry)
            }
        }
        outbound = kept
    }

    private func sendSealed(_ message: [UInt8]) async throws {
        try await sendWrite(.message(message))
    }
    private func sendWrite(_ write: ControlWrite) async throws {
        guard !finished, records != nil else { throw SessionFailure.protocolViolation("record layer inactive") }
        guard outboundBytes + write.queuedByteCount <= Self.controlBacklogLimit else {
            throw SessionFailure.protocolViolation("control send backlog")
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            outbound.append((write, c)); outboundBytes += write.queuedByteCount
            if !sending {
                sending = true
                Task { await drainOutbound() }
            }
        }
    }
    private func abandonWrites() {
        let abandoned = outbound; outbound.removeAll(); outboundBytes = 0
        for (_, c) in abandoned { c.resume(throwing: ChannelError.closed("session ended")) }
    }
    private func drainOutbound() async {
        while !finished, !outbound.isEmpty {
            let (write, continuation) = outbound.removeFirst()
            outboundBytes -= write.queuedByteCount
            if case .accessory = write { accessoryInFlightBytes = write.queuedByteCount }
            defer { accessoryInFlightBytes = 0 }    // every iteration, including continue and break
            do {
                guard let records else { throw ChannelError.closed("record layer inactive") }
                let buttons = input.buttons, keys = input.keys.count
                // No suspension between epoch validation, ledger mutation and
                // submission: a reentrant transition includes this in-flight send.
                let bytes: [UInt8]?
                if case .accessory(let message, let token) = write {
                    // Same rule for accessory writes: the token is checked
                    // under the gate immediately before sealing. A revoked one
                    // is dropped, unsent, and never delays what follows.
                    guard let sealed = try accessoryGate.sealing(token, { try records.seal(message) }) else {
                        stats["accessory.droppedAtDrain", default: 0] += 1
                        continuation.resume(throwing: AccessoryRevoked())
                        continue
                    }
                    bytes = sealed
                } else {
                    bytes = try write.seal(records: records, input: &input)
                }
                if case .release = write {
                    evidence.set("input.release", "epoch \(input.epoch) releasedButtons \(buttons) releasedKeys \(keys) recordBytes \(bytes?.count ?? 0) heldButtons \(input.buttons) heldKeys \(input.keys.count)")
                }
                if let bytes { try await channel.send(bytes) }
                else if case .input = write { stats["obsoleteInputDropped", default: 0] += 1 }
                continuation.resume()
            }
            catch {
                continuation.resume(throwing: error)
                let rest = outbound; outbound.removeAll(); outboundBytes = 0
                for (_, c) in rest { c.resume(throwing: error) }
                break
            }
        }
        sending = false
    }

    /// Reads one record (blocking until it is complete) and handles every
    /// message it completes.
    private func readMessages() async throws -> [Handled] {
        guard let records else { throw SessionFailure.protocolViolation("record layer inactive") }
        let lb = try await channel.read(2, timeout: .seconds(30), "record length")
        let n = Int(lb[0]) << 8 | Int(lb[1])
        try RecordLayer.validateLength(n)
        pending += try records.open(try await channel.read(n, timeout: .seconds(10), "record"))
        stats["records", default: 0] += 1
        var out: [Handled] = []
        // Bounded discard of an oversize clipboard payload: dropped as it arrives, never buffered.
        if discardRemaining > 0 {
            let skipped = min(discardRemaining, pending.count)
            pending.removeFirst(skipped)
            discardRemaining -= skipped
            if discardRemaining > 0 { return out }
        }
        while !pending.isEmpty {
            // A message may span records and a record may end mid-message: the
            // parser delimits by the message grammar only, or fails explicitly.
            let parsed: ParseResult
            do { parsed = try ServerMessageParser.parse(pending) } catch {
                throw SessionFailure.protocolViolation("\(error)")
            }
            switch parsed {
            case .needMore:
                guard pending.count < ServerMessageParser.maxMessage else {
                    throw SessionFailure.protocolViolation("message exceeds limit")
                }
                return out
            case .complete(let message, let consumed):
                pending.removeFirst(consumed)
                out += try await handle(message)
            case .discard(let message, let consumed, let skip):
                pending.removeFirst(consumed)
                let skipped = min(skip, pending.count)
                pending.removeFirst(skipped)
                discardRemaining = skip - skipped
                out += try await handle(message)
                if discardRemaining > 0 { return out }
            }
        }
        return out
    }

    private func handle(_ message: ServerMessage) async throws -> [Handled] {
        switch message {
        case .framebufferUpdate(let rects):
            var out: [Handled] = []
            for r in rects {
                stats["rect.\(r.encoding)", default: 0] += 1
                switch r.encoding {
                case 1010:
                    if let m = MediaStreamMessage(r.body) { _ = try await noteMedia(m); out.append(.media(m)) }
                case 1104:
                    try cursors.consume(r)
                    onCursor?(cursors.selected, cursors.visible)
                    evidence.set("cursor.shape", "\(r.w)x\(r.h) hotspot \(r.x),\(r.y); cache \(cursors.images.count)")
                case 1109:
                    let status = try HostKeyboardStatus(r.body)
                    evidence.set("keyboard.host", "\(status.source); secure=\(status.secure) flags=\(status.flags)")
                case 1105:
                    guard let l = DisplayLayout(r.body), let geometry = l.geometry,
                          l.backingWidth > 0, l.backingHeight > 0 else {
                        throw SessionFailure.adaptiveUnavailable("invalid/multiple display layout; single virtual display required")
                    }
                    try await suspendInput()
                    let changed = layout?.geometry != geometry
                    layout = l
                    let n = stats["rect.1105", default: 0]
                    evidence.set("display.layout", geometry.summary)
                    evidence.set("display.layout.\(n)", "\(geometry.summary); changed \(changed)")
                    // Rearming is independent of media negotiation. An unchanged
                    // layout MUST NOT create an offer; a fresh message 1 can.
                    try await sendSealed(RFB.rearmUpdates(width: l.scaledWidth, height: l.scaledHeight))
                    stats["layoutRearms", default: 0] += 1
                    if !changed, phase == .streaming { enableInput(geometry) }
                    if changed, [.streaming, .awaitingRandomAccess].contains(phase) {
                        currentOffer = 0
                        enter(.hostReconfiguring, geometry.summary)
                        armTransitionTimeout()
                        if let transport { await onMediaQueue { transport.suspend() } }
                    }
                case 1103:
                    try records?.rotate(rekey: r.body)
                    evidence.set("control.rekeys", "\(records?.rekeys ?? 0)")
                default:
                    break                       // bounded ignored metadata
                }
            }
            return out
        case .miscStatus(let command, _):
            stats["misc.\(command.map(String.init) ?? "?")", default: 0] += 1
            if command == ClipboardWire.pasteboardChangedStatus { onClipboard?(.remoteChanged) }
        case .bell: stats["bell", default: 0] += 1
        case .cutText: stats["cutTextDiscarded", default: 0] += 1
        case .clipboardSend(let message):
            // Handed over still compressed: decoding runs off this actor and the main actor.
            stats["clipboard.received", default: 0] += 1
            onClipboard?(.content(message))
        case .clipboardOversize(let compressed):
            stats["clipboard.oversizeDiscarded", default: 0] += 1
            onClipboard?(.oversize(compressed: compressed))
        case .fileCopy(let message):
            stats["files.received", default: 0] += 1
            await onFiles?(.copy(message))
        case .remoteDrag(let message):
            stats["drag.received", default: 0] += 1
            await onFiles?(.drag(message))
        case .remoteDragOversize(let compressed):
            stats["drag.oversizeDiscarded", default: 0] += 1
            await onFiles?(.dragOversize(compressed: compressed))
        case .dropDestination(let drag, let path):
            stats["drag.dropDestination", default: 0] += 1
            await onFiles?(.dropDestination(drag: drag, path: path))
        }
        return [.other]
    }

    @discardableResult
    private func noteMedia(_ m: MediaStreamMessage) async throws -> Bool {
        evidence.set("media.message.\(m.kind)", m.summary)
        if let p = m.ports {
            if input.enabled { try await suspendInput() }
            mediaPorts = (p.audio, p.video)
            mediaInitSerial += 1
            return true
        }
        return false
    }

    private func controlLoop() async throws {
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        var lastCounters = ContinuousClock.now
        #endif
        while !finished {
            _ = try await readMessages()
            guard !finished else { return }
            if mediaInitSerial > consumedMediaInit {
                // Also covers an actual wake media-init with unchanged geometry.
                if phase == .streaming {
                    currentOffer = 0
                    enter(.hostReconfiguring, "new media-init")
                }
                try await negotiateMedia()
            }
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            if ContinuousClock.now - lastCounters > .seconds(2) {
                lastCounters = ContinuousClock.now
                evidence.set("control.counters", stats.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
            }
            #endif
        }
    }

    // MARK: media queue bridging (no blocking of the actor's executor)

    private func onMediaQueue(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            pipeline.queue.async { body(); c.resume() }
        }
    }

    private func onMediaQueueThrowing(_ body: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pipeline.queue.async { do { try body(); c.resume() } catch { c.resume(throwing: error) } }
        }
    }
}
