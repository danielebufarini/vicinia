// Vicinia tests — the real HPSSSession's serialized control path against a
// loopback fake host that continues past authentication.
// SPDX-License-Identifier: MIT
//
// Covers the session's own outbox, release barrier, resize ordering and
// teardown interleavings end to end.
// Verifies that the dispatched-input ledger tracks only events actually
// dispatched on the wire, not events merely queued.

import AVFAudio
import Foundation
import Synchronization
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import Vicinia

/// Server side of the control channel after a valid login: prelude, 1103
/// rekey, encrypted records, media-init message 1, one layout and an answer.
actor FakeControlPeer {
    enum Stall: Sendable { case none, beforeRekey, beforeMediaInit }
    static let logical = (width: 1164, height: 600), backing = (width: 2328, height: 1200)
    static let geometry = DesktopGeometry(logical: CGRect(x: 0, y: 0, width: 1164, height: 600),
                                          backing: CGRect(x: 0, y: 0, width: 2328, height: 1200))

    private let stall: Stall
    private let serverName: [UInt8]
    private let answer: [UInt8]
    private var channel: ControlChannel?
    private var records: RecordLayer?
    /// Decrypted client writes in wire order (one sealed record per write here).
    private(set) var received: [[UInt8]] = []
    private(set) var closed = false
    private(set) var failure: String?

    /// The Mac drops the connection.
    func hangUp() async { await channel?.close() }

    /// `serverName`: the ServerInit name, which may carry the host's declared client messages.
    /// `answer`: the media answer (message 2) to an offer; by default one without a canvas.
    init(stall: Stall = .none, serverName: [UInt8] = Array("fake".utf8), answer: [UInt8]? = nil) {
        self.stall = stall; self.serverName = serverName
        self.answer = answer ?? { var message = [UInt8](repeating: 0, count: 16); message[1] = 2; return message }()
    }

    func serve(_ ch: ControlChannel, wrapKey: [UInt8]) async {
        channel = ch
        do { try await run(ch, wrapKey: wrapKey) } catch ChannelError.closed {
        } catch { failure = "\(error)" }
        closed = true
    }

    private func run(_ ch: ControlChannel, wrapKey: [UInt8]) async throws {
        _ = try await ch.read(1, timeout: .seconds(5), "ClientInit")
        var serverInit = ByteWriter()
        serverInit.u16(UInt16(Self.logical.width)); serverInit.u16(UInt16(Self.logical.height))
        serverInit.zeros(16); serverInit.u32(UInt32(serverName.count)); serverInit.append(serverName)
        try await ch.send(serverInit.bytes)
        _ = try await ch.read(66 + 12, timeout: .seconds(5), "ViewerInfo + 0x12")
        let display = try await ch.read(4, timeout: .seconds(5), "0x1d header")
        _ = try await ch.read(Int(display[2]) << 8 | Int(display[3]), timeout: .seconds(5), "0x1d body")
        let encodings = try await ch.read(4, timeout: .seconds(5), "SetEncodings header")
        _ = try await ch.read(4 * (Int(encodings[2]) << 8 | Int(encodings[3])), timeout: .seconds(5), "SetEncodings")
        if stall == .beforeRekey { return try await untilClosed(ch) }

        let key = try Crypto.randomBytes(16), iv = try Crypto.randomBytes(16)
        let rekey = [0, 0, 0, 1] + (try Crypto.aesECBEncryptBlock(key: wrapKey, block: key))
            + (try Crypto.aesECBEncryptBlock(key: wrapKey, block: iv))
        let layer = try RecordLayer(rekey: rekey, wrapKey: wrapKey)
        records = layer
        try await ch.send(Self.update([(1103, rekey)]))                           // plaintext, carries the rekey
        _ = try await ch.read(8, timeout: .seconds(5), "0x12 toggle")

        var announced = false
        while true {
            let lb = try await ch.read(2, timeout: .seconds(60), "record length")
            let body = try layer.open(try await ch.read(Int(lb[0]) << 8 | Int(lb[1]), timeout: .seconds(5), "record"))
            received.append(body)
            if !announced {
                announced = true
                if stall == .beforeMediaInit { continue }
                try await sendMediaInit()
            }
            if body.first == 0x1C {                                               // the offer: layout, then the answer
                try await send(Self.update([(1105, Self.sized(Self.layout()))]))
                try await send(Self.update([(1010, Self.sized(answer))]))
            }
        }
    }

    private func untilClosed(_ ch: ControlChannel) async throws {
        while true { _ = try await ch.read(1, timeout: .seconds(60), "close") }
    }

    /// Sends one server message as an encrypted record.
    func send(_ message: [UInt8]) async throws {
        guard let channel, let records else { throw ChannelError.closed("peer not ready") }
        try await channel.send(try records.seal(message))
    }

    /// A well-framed record that cannot authenticate: fatal for the client.
    func sendCorruptRecord() async throws {
        guard let channel else { throw ChannelError.closed("peer not ready") }
        try await channel.send([0, 32] + [UInt8](repeating: 0xA5, count: 32))
    }

    func sendUnchangedLayout() async throws {
        try await send(Self.update([(1105, Self.sized(Self.layout()))]))
    }

    /// Media-init message 1: the host starts a media negotiation (by default
    /// on the same ports).
    func sendMediaInit(audio: UInt16 = 59_000, video: UInt16 = 59_001) async throws {
        var m1 = [UInt8](repeating: 0, count: 24)
        m1[1] = 1; m1.putU16(audio, at: 8); m1.putU16(video, at: 14)
        try await send(Self.update([(1010, Self.sized(m1))]))
    }

    /// The host reconfigures its virtual display to another geometry.
    func sendChangedLayout() async throws {
        try await send(Self.update([(1105, Self.sized(Self.layout(logical: (1280, 720), backing: (2560, 1440))))]))
    }

    /// Pointer events (Apple wrapper decrypted): button mask per event, wire order, from `index`.
    func pointerMasks(from index: Int = 0) -> [UInt8] {
        guard let records else { return [] }
        var out: [UInt8] = []
        for body in received.dropFirst(index) where body.first == 0x10 {
            var offset = 0
            while offset + 18 <= body.count, body[offset] == 0x10 {
                if let plain = try? Crypto.aesECBDecryptBlock(key: records.wrapKey, block: Array(body[offset + 2 ..< offset + 18])) {
                    out.append(plain[11])
                }
                offset += 18
            }
        }
        return out
    }

    struct WirePoint: Equatable, Sendable {
        let x: UInt16
        let y: UInt16
    }

    /// Pointer events (Apple wrapper decrypted): position per event, wire order, from `index`.
    func pointerPositions(from index: Int = 0) -> [WirePoint] {
        guard let records else { return [] }
        var out: [WirePoint] = []
        for body in received.dropFirst(index) where body.first == 0x10 {
            var offset = 0
            while offset + 18 <= body.count, body[offset] == 0x10 {
                if let plain = try? Crypto.aesECBDecryptBlock(key: records.wrapKey, block: Array(body[offset + 2 ..< offset + 18])) {
                    out.append(WirePoint(x: UInt16(plain[12]) << 8 | UInt16(plain[13]), y: UInt16(plain[14]) << 8 | UInt16(plain[15])))
                }
                offset += 18
            }
        }
        return out
    }

    /// One client pointer event: the flags byte exactly as sent (before the
    /// encrypted block), then the decrypted button mask and position.
    struct PointerEvent: Equatable, Sendable {
        let flags: UInt8
        let mask: UInt8
        let position: WirePoint
    }

    /// Pointer events (Apple wrapper decrypted) with their flags, wire order, from `index`.
    func pointerEvents(from index: Int = 0) -> [PointerEvent] {
        guard let records else { return [] }
        var out: [PointerEvent] = []
        for body in received.dropFirst(index) where body.first == 0x10 {
            var offset = 0
            while offset + 18 <= body.count, body[offset] == 0x10 {
                if let plain = try? Crypto.aesECBDecryptBlock(key: records.wrapKey, block: Array(body[offset + 2 ..< offset + 18])) {
                    out.append(PointerEvent(flags: body[offset + 1], mask: plain[11],
                                            position: WirePoint(x: UInt16(plain[12]) << 8 | UInt16(plain[13]),
                                                                y: UInt16(plain[14]) << 8 | UInt16(plain[15]))))
                }
                offset += 18
            }
        }
        return out
    }

    /// Client precision events (0x17) in wire order, from `index`.
    func precisionEvents(from index: Int = 0) -> [[UInt8]] {
        var out: [[UInt8]] = []
        for body in received.dropFirst(index) {
            var offset = 0
            while offset < body.count {
                if body[offset] == 0x17, offset + 4 <= body.count {
                    let end = offset + 4 + (Int(body[offset + 2]) << 8 | Int(body[offset + 3]))
                    out.append(Array(body[offset..<min(end, body.count)]))
                    offset = end
                } else if body[offset] == 0x10 { offset += 18 } else if body[offset] == 4 { offset += 8 } else { break }
            }
        }
        return out
    }

    /// First byte of every client write from `index` (0x10 pointer, 0x1d display request, …).
    func kinds(from index: Int) -> [UInt8] { received.dropFirst(index).compactMap(\.first) }

    struct KeyEvent: Equatable, Sendable {
        let key: UInt32
        let down: Bool
    }

    /// Read key transitions even in a barrier that also releases a pointer.
    func keyEvents(from index: Int) -> [KeyEvent] {
        var result: [KeyEvent] = []
        for body in received.dropFirst(index) {
            var offset = 0
            while offset < body.count {
                if body[offset] == 4, offset + 8 <= body.count {
                    let key = body[offset + 4 ..< offset + 8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                    result.append(KeyEvent(key: key, down: body[offset + 1] != 0))
                    offset += 8
                } else if body[offset] == 0x10, offset + 18 <= body.count {
                    offset += 18
                } else { break }
            }
        }
        return result
    }

    private static func sized(_ body: [UInt8]) -> [UInt8] { [UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body }

    private static func update(_ rects: [(Int32, [UInt8])]) -> [UInt8] {
        var w = ByteWriter()
        w.u8(0); w.u8(0); w.u16(UInt16(rects.count))
        for (encoding, body) in rects { w.zeros(8); w.i32(encoding); w.append(body) }
        return w.bytes
    }

    /// 0x451 layout: one display at the origin, by default logical 1164×600, backing 2328×1200.
    private static func layout(logical: (width: Int, height: Int) = FakeControlPeer.logical,
                               backing: (width: Int, height: Int) = FakeControlPeer.backing) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: 20 + 56)
        b.putU16(UInt16(logical.width), at: 2); b.putU16(UInt16(logical.height), at: 4)
        b.putU16(UInt16(backing.width), at: 6); b.putU16(UInt16(backing.height), at: 8)
        b.putU16(1, at: 18)
        let entry = 20 + 20                                                        // rects: y0, x0, y1, x1
        b.putU16(UInt16(logical.height), at: entry + 4); b.putU16(UInt16(logical.width), at: entry + 6)
        b.putU16(UInt16(backing.height), at: entry + 12); b.putU16(UInt16(backing.width), at: entry + 14)
        return b
    }
}

/// Holds control sends "in flight" while closed.
final class SendGate: Sendable {
    private struct State { var open = true; var parked: [CheckedContinuation<Void, Never>] = [] }
    private let state = Mutex(State())
    var waiting: Int { state.withLock { $0.parked.count } }
    func close() { state.withLock { $0.open = false } }
    func open() {
        let parked = state.withLock { s in
            s.open = true
            let p = s.parked
            s.parked = []
            return p
        }
        for c in parked { c.resume() }
    }
    func pass() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let proceed = state.withLock { s in
                if s.open { return true }
                s.parked.append(c)
                return false
            }
            if proceed { c.resume() }
        }
    }
}

@Suite("Session control path", .serialized)
struct SessionControlTests {
    private static let pinHost = "127.0.0.1"
    private let moreSpace = DisplayRequest(viewportPixels: CGSize(width: 2328, height: 1200), profile: .moreSpace)
    private let point = CGPoint(x: 300, y: 200)

    /// Polls `condition` (5 ms) until it holds or `timeout` passes.
    private func eventually(_ timeout: Duration = .seconds(8), _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    private struct Rig {
        let host: FakeHost, peer: FakeControlPeer, session: HPSSSession, gate: SendGate
        let phases: Recorder<SessionPhase>, epochs: Recorder<UInt64>, mailbox: DesktopUpdateMailbox
        let evidence: EvidenceLog
        let pipeline: MediaPipeline
        let run: Task<Void, Never>
        /// Client writes the host had received when the session reached `streaming`.
        var base = 0
        var epoch: UInt64 { epochs.all.last ?? 0 }

        func finish() async {
            gate.open()
            await session.disconnect()
            await run.value
            host.stop()
            try? HostKeyPinStore.forget(host: SessionControlTests.pinHost)
        }
    }

    @MainActor struct ControllerRig {
        let controller: SessionController
        let view: DesktopView
        let session: HPSSSession
        let peer: FakeControlPeer
        let gate: SendGate
        let host: FakeHost
        let base: Int
        let audioSession: FakeAudioSession
    }

    /// The real controller owns authentication, epoch callbacks and presentation.
    /// A metadata-only snapshot supplies coordinates, not physical decode evidence.
    /// `presentingFirstDesktop: false` runs `body` while the first desktop is still awaited.
    /// `toolbar` defaults to an isolated one (own defaults domain, timers that never fire).
    /// Audio runs through the production pipeline with an offline output and a fake session.
    /// `pinHost` names the Mac whose host key is pinned; another suite passes its own
    /// loopback literal, so pins never race with this suite's.
    /// `reconnecting`: the session is the first attempt of an automatic reconnection.
    @MainActor func withController(presentingFirstDesktop: Bool = true, toolbar: SessionToolbar? = nil,
                                   pinHost: String = Self.pinHost,
                                   profile: ProfileBinding? = nil, peer: FakeControlPeer = FakeControlPeer(),
                                   protectedDataAvailable: @escaping @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable },
                                   decodeAccessUnit: (@Sendable (AACELDDecoder, Data) throws -> AVAudioPCMBuffer)? = nil,
                                   backgroundTime: BackgroundTime = .system, retryClock: RetryRun.Clock = .continuous,
                                   reconnect: (@MainActor @Sendable (RetryRun) -> Void)? = nil,
                                   pendingSave: PendingCredentialSave? = nil,
                                   previews: MacPreviewStore? = nil, still: (@MainActor () async -> CGImage?)? = nil,
                                   restoring: SessionController.Viewport? = nil, reconnecting: Bool = false,
                                   beforeStart: (@MainActor (SessionController, DesktopView) -> Void)? = nil,
                                   _ body: @MainActor (ControllerRig) async throws -> Void) async throws {
        try? HostKeyPinStore.forget(host: pinHost)
        let host = try FakeHost(behavior: .valid)
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await host.start()
        let gate = SendGate()
        let channel = ControlChannel(host: Self.pinHost, port: port)
        await channel.gateSends { await gate.pass() }
        let toolbarDefaults = TestDefaults()
        let audioSession = FakeAudioSession()
        let decode = decodeAccessUnit ?? { try $0.decode($1) }
        let slot = LiveSessionSlot()                    // parallel suites: not the app's single-session owner
        let controller = SessionController(channel: channel, evidence: EvidenceLog(), toolbar: toolbar ?? SessionToolbar(
            defaults: toolbarDefaults.defaults, assistiveTechnologyRunning: { false }, schedule: ManualSchedule().schedule),
            protectedDataAvailable: protectedDataAvailable,
            makeAudio: { AudioPipeline(enabled: $0, session: audioSession, output: .offline, decodeAccessUnit: decode) },
            slot: slot, backgroundTime: backgroundTime, retryClock: retryClock, previews: previews, still: still)
        let view = DesktopView(frame: .zero)
        var connected: HPSSSession?

        func finish() async {
            defer { toolbarDefaults.remove() }
            gate.open()
            if let session = connected ?? controller.session {
                await session.disconnect()
                controller.stop()
                await controller.inputTask?.value
                // A concurrent stop may already own teardown: wait for its real
                // completion marker, after UDP shutdown, rather than just idle.
                #expect(await eventually(.seconds(2)) {
                    await controller.evidence?.value("session.teardown") != nil
                })
                #expect(await eventually(.seconds(2)) { await peer.closed })
            } else { controller.stop() }
            await channel.close()
            host.stop()
            try? HostKeyPinStore.forget(host: pinHost)
        }

        do {
            controller.attach(view)
            try #require(controller.renderer != nil)
            view.onGeometry?(ViewportGeometry(boundsPoints: CGSize(width: 1164, height: 600),
                                              displayScale: 2, safeArea: .zero,
                                              drawablePixels: CGSize(width: 2328, height: 1200),
                                              interfaceOrientation: "landscapeRight", maximumFramesPerSecond: 60))
            gate.close()                                // the first authentication send parks: progress is observable there
            if let restoring { controller.restore(restoring) }
            beforeStart?(controller, view)
            let endpoint = ConnectionEndpoint(host: pinHost, port: ConnectionEndpoint.defaultPort)
            var run: RetryRun?
            if reconnecting {
                let intent = LiveSessionSlot.ResumeIntent(scene: nil, profileID: profile?.profileID ?? UUID(), endpoint: endpoint,
                                                          account: "tester", identity: .current(for: endpoint))
                run = RetryRun(intent: intent, slot: slot, clock: retryClock) { _ in }
                run?.start()
            }
            controller.start(SessionSource(id: "controller-test", clipURL: nil,
                                           live: LiveRequest(endpoint: endpoint, username: "tester",
                                                             password: SecretBytes("correct horse"), profile: profile,
                                                             claim: run.flatMap { slot.claim(run: $0) }, retryRun: run,
                                                             reconnect: reconnect, pendingSave: pendingSave)), window: nil)
            try #require(await eventually(.seconds(2)) { gate.waiting > 0 })
            #expect(controller.connectionProgress == "Authenticating with the Mac…")
            #expect(controller.terminalTitle == nil)
            gate.open()
            try #require(await eventually(.seconds(2)) { await controller.phase == .awaitingRandomAccess })
            #expect(controller.connectionProgress == "Waiting for the first desktop picture…")
            #expect(controller.terminalTitle == nil)
            let session = try #require(controller.session)
            connected = session
            if presentingFirstDesktop {
                let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 2328, canvasHeight: 1200,
                                          pictureWidth: 2336, pictureHeight: 304, cropTop: 0, visibleHeight: 304)
                let mailbox = controller.mailbox
                try #require(await eventually(.seconds(2)) {
                    mailbox.reset(generation: 77, layout: layout)
                    await session.markPresented(DesktopPresentation(generation: 77, offerID: 1,
                                                                    geometry: FakeControlPeer.geometry,
                                                                    nanos: DispatchTime.now().uptimeNanoseconds))
                    return await MainActor.run { controller.inputReady && controller.phase == .streaming }
                })
                controller.renderer?.shown = DesktopSnapshot(updateSequence: 1, rtpTimestamp: 1, generation: 77,
                                                             layout: layout, stripes: [nil, nil, nil, nil],
                                                             changedStripes: [], newestSubmitNanos: 0)
                try #require(controller.renderer?.viewportTransform != nil)
            }
            let base = await peer.received.count
            try await body(ControllerRig(controller: controller, view: view, session: session,
                                         peer: peer, gate: gate, host: host, base: base, audioSession: audioSession))
        } catch {
            await finish()
            throw error
        }
        await finish()
    }

    @MainActor @Test func controllerPollsCursorWhileStreaming() async throws {
        try await withController { rig in
            let poll = RFB.framebufferUpdateRequest(incremental: true, w: 1, h: 1)
            #expect(await eventually(.seconds(2)) {
                await rig.peer.received.dropFirst(rig.base).filter { $0 == poll }.count >= 2
            })
        }
    }

    /// A display change claims a retained desktop only after one was actually presented:
    /// the host may reconfigure while the first desktop is still awaited.
    @MainActor @Test func displayChangeFeedbackClaimsARetainedDesktopOnlyAfterOneWasPresented() async throws {
        try await withController(presentingFirstDesktop: false) { rig in
            try await rig.peer.sendChangedLayout()
            try #require(await eventually(.seconds(2)) { await rig.controller.phase == .hostReconfiguring })
            #expect(rig.controller.connectionProgress == "Negotiating the remote display…")
            #expect(rig.controller.terminalTitle == nil)
        }
        try await withController { rig in
            try await rig.peer.sendChangedLayout()
            try #require(await eventually(.seconds(2)) { await rig.controller.phase == .hostReconfiguring })
            #expect(rig.controller.connectionProgress == "Updating display… Last complete desktop retained")
            #expect(rig.controller.terminalTitle == nil)
        }
        try await withController { rig in
            await rig.session.requestResize(moreSpace)
            try #require(await eventually(.seconds(2)) { await rig.controller.phase == .resizing })
            #expect(rig.controller.connectionProgress == "Updating display… Last complete desktop retained")
            #expect(rig.controller.terminalTitle == nil)
        }
    }

    @MainActor @Test func localPinchSendsNoRemoteInputOrDisplayRequestAndPreservesClickMapping() async throws {
        try await withController { rig in
            let renderer = try #require(rig.controller.renderer)
            // Initialize the cursor through ordinary input before testing takeover:
            // the first release is otherwise allowed to initialize it at center.
            rig.view.onInput?(.absolute(CGPoint(x: 582, y: 300)))
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.pointerMasks(from: rig.base).count == 1 })
            let base = await rig.peer.received.count
            let focal = CGPoint(x: 1000, y: 400), moved = CGPoint(x: 1030, y: 420)
            let remote = try #require(renderer.viewportTransform?.desktopPoint(fromView: focal))
            let pinch = PinchSample()
            var events: [String] = []
            let onInput = rig.view.onInput
            rig.view.onInput = { event in
                switch event {
                case .release: events.append("release")
                case .pointerRelease: events.append("pointerRelease")
                default: events.append("remote")
                }
                onInput?(event)
            }
            let cursor = renderer.cursorPoint
            pinch.send(to: rig.view, .began, at: focal)
            pinch.send(to: rig.view, .changed, scale: 2, at: focal)
            pinch.send(to: rig.view, .changed, scale: 0.8, at: moved)
            pinch.send(to: rig.view, .ended, at: .zero)
            #expect(events == ["pointerRelease"]) // the takeover barrier only; no local pinch input
            #expect(renderer.cursorPoint == cursor)
            // A later real key is a dispatch marker: inspect every preceding wire event.
            rig.view.insertText("z")
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: base).last == .init(key: 122, down: false)
            })
            #expect(await rig.peer.pointerMasks(from: base).isEmpty)
            let kinds = await rig.peer.kinds(from: base)
            #expect(!kinds.contains(0x1d) && !kinds.contains(0x1c)) // no display request or media offer
            #expect(rig.controller.mailbox.isCurrent(generation: 77))
            rig.view.onInput?(.click(moved, 1, false))
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.pointerMasks(from: base).count == 2 })
            #expect(await rig.peer.pointerMasks(from: base) == [1, 0])
            let cursorAfterClick = try #require(renderer.cursorPoint)
            #expect(abs(cursorAfterClick.x - remote.x) < 0.00001 && abs(cursorAfterClick.y - remote.y) < 0.00001)
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// A host that declares 0x17 gets each continuous scroll step as a
    /// scroll-wheel and a gesture-scroll event in remote logical points (here
    /// one per view point), with balanced phases, ahead of a later click; no
    /// wheel pulse is sent. The declaration ends with the connection.
    @MainActor @Test func precisionScrollReachesADeclaringHostInOrder() async throws {
        try await withController(peer: FakeControlPeer(serverName: ServerNameFixtures.precision)) { rig in
            #expect(await rig.session.hostCommands?.accepts(HostCommands.precisionScroll) == true)
            rig.view.onInput?(.wheel(CGPoint(x: 0, y: 12.5), .began, true))
            rig.view.onInput?(.wheel(CGPoint(x: -3, y: 2.25), .changed, true))
            rig.view.onInput?(.wheel(.zero, .ended, true))
            rig.view.onInput?(.click(CGPoint(x: 100, y: 100), 1, false))
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(2)) { await rig.peer.pointerMasks(from: rig.base).count == 2 })
            let events = await rig.peer.precisionEvents(from: rig.base)
            #expect(events.map(ScrollWireReader.subtype) == [11, 8, 11, 8, 11, 8])
            #expect(events.map(ScrollWireReader.phase) == [1, 1, 2, 2, 4, 4])
            #expect(events.enumerated().filter { $0.offset % 2 == 0 }.map { ScrollWireReader.points($0.element) }
                    == [[0, 13], [-3, 2], [0, 0]])
            #expect(events.enumerated().filter { $0.offset % 2 == 1 }.map { ScrollWireReader.gesture($0.element) }
                    == [[0, 12.5], [-3, 2.25], [0, 0]])
            let center = FakeControlPeer.geometry.wirePoint(fromDesktop: CGPoint(x: 582, y: 300))
            #expect(events.allSatisfy { ScrollWireReader.u32($0, $0.count - 4) == UInt32(center.x) << 16 | UInt32(center.y) })
            #expect(await rig.peer.kinds(from: rig.base).filter { $0 == 0x17 || $0 == 0x10 } == [0x17, 0x17, 0x17, 0x10, 0x10])
            #expect(await rig.peer.pointerMasks(from: rig.base) == [1, 0])
            await rig.session.disconnect()
            #expect(await rig.session.hostCommands == nil)
        }
    }

    /// Behind a stalled connection, queued momentum is replaced rather than
    /// accumulated: the host then gets the gesture, one momentum step with the
    /// latest displacement and the momentum's end, and input never overflows.
    @MainActor @Test func momentumUnderQueuePressureIsReplacedNotAccumulated() async throws {
        try await withController(peer: FakeControlPeer(serverName: ServerNameFixtures.precision)) { rig in
            rig.gate.close()
            rig.view.onInput?(.wheel(CGPoint(x: 0, y: -10), .began, true))
            rig.view.onInput?(.wheel(.zero, .ended, true))
            for _ in 0..<600 { rig.view.onInput?(.wheel(CGPoint(x: 0, y: -3), .momentum, true)) }
            rig.view.onInput?(.wheel(.zero, .momentumEnded, true))
            #expect(rig.controller.inputOverflowNotice == nil)
            rig.gate.open()
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(2)) { await rig.peer.precisionEvents(from: rig.base).count >= 6 })
            let events = await rig.peer.precisionEvents(from: rig.base)
            #expect(events.map(ScrollWireReader.subtype) == [11, 8, 11, 8, 11, 11])
            #expect(events.suffix(2).map { ScrollWireReader.u32($0, 38) } == [0, 0])
            #expect(events.suffix(2).map { ScrollWireReader.u32($0, 42) } == [1, 3])
            #expect(ScrollWireReader.points(events[4]) == [0, -3])
            #expect(rig.controller.inputOverflowNotice == nil)
        }
    }

    /// The declaration belongs to one connection: after a declaring host, a
    /// reconnect to a host that declares nothing keeps the wheel pulses.
    @MainActor @Test func precisionScrollIsNotCarriedToAnotherConnection() async throws {
        try await withController(peer: FakeControlPeer(serverName: ServerNameFixtures.precision)) { rig in
            #expect(await rig.session.hostCommands != nil)
        }
        try await withController(peer: FakeControlPeer(serverName: ServerNameFixtures.withoutPrecision)) { rig in
            #expect(await rig.session.hostCommands?.accepts(HostCommands.precisionScroll) == false)
            rig.view.onInput?(.wheel(CGPoint(x: 0, y: 3), .began, true))
            rig.view.onInput?(.wheel(.zero, .ended, true))
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(2)) { await rig.peer.pointerMasks(from: rig.base).count == 6 })
            #expect(await rig.peer.pointerMasks(from: rig.base) == [8, 0, 8, 0, 8, 0])
            #expect(await rig.peer.precisionEvents(from: rig.base).isEmpty)
        }
    }

    /// Boundary stress cases starting at 129 synchronous Escape pairs,
    /// followed by ordinary text through the actual view/controller/session path.
    @MainActor @Test func controllerSynchronousBurstsContinue() async throws {
        for pairs in [129, 128, 256, 257] {
            try await withController { rig in
                for _ in 0..<pairs { rig.controller.escape() } // one main-actor turn; no drain can interleave
                await rig.controller.inputTask?.value
                #expect(rig.controller.session === rig.session)
                #expect(rig.controller.phase == .streaming)
                #expect(await rig.session.phase == .streaming)
                #expect(rig.controller.evidence?.value("session.teardown") == nil)
                rig.view.insertText("z")
                await rig.controller.inputTask?.value
                #expect(await eventually(.seconds(1)) {
                    await rig.peer.keyEvents(from: rig.base).contains(.init(key: 122, down: false))
                }, "ordinary input must reach the peer after \(pairs) synchronous pairs")
                let keys = await rig.peer.keyEvents(from: rig.base)
                #expect(keys.filter { $0.key == 0xff1b }.count == (pairs <= 256 ? pairs * 2 : 0))
                #expect(keys.suffix(2) == [.init(key: 122, down: true), .init(key: 122, down: false)])
                #expect(rig.host.proofs.all == [true])
            }
        }
    }

    // MARK: Immersive session controls

    @MainActor private func isolatedToolbar(_ timers: ManualSchedule, _ store: TestDefaults) -> SessionToolbar {
        SessionToolbar(defaults: store.defaults, assistiveTechnologyRunning: { false }, schedule: timers.schedule)
    }

    /// Establishment is the first presented desktop; teardown leaves nothing scheduled.
    @MainActor @Test func toolbarAndHintStartOnlyWithTheFirstPresentedDesktop() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let waiting = isolatedToolbar(timers, store)
        try await withController(presentingFirstDesktop: false, toolbar: waiting) { rig in
            #expect(rig.controller.phase == .awaitingRandomAccess)
            #expect(waiting.stage == .pending && waiting.isVisible && !waiting.showsHint && timers.entries.isEmpty)
            rig.view.onToolbarToggle?()
            #expect(waiting.isVisible) // Close stays reachable until the desktop is shown
        }
        #expect(waiting.stage == .ended && timers.entries.isEmpty)
        #expect(!store.defaults.bool(forKey: SessionToolbar.hintShownKey))

        let connected = isolatedToolbar(timers, store)
        try await withController(toolbar: connected) { _ in
            #expect(connected.stage == .established && connected.isVisible && connected.showsHint)
            #expect(store.defaults.bool(forKey: SessionToolbar.hintShownKey))
            #expect(connected.audioNotice == .off) // Mac audio is off unless the person turned it on
            #expect(timers.live.count == 3) // dismissal, hint and the audio notice
        }
        #expect(connected.stage == .ended && timers.live.isEmpty)
    }

    /// Gesture and accessibility toggles are local: only the marker reaches the Mac.
    @MainActor @Test func toolbarTogglesSendNoRemoteInput() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            let tap = TapSample()
            tap.send(to: rig.view, "toolbarToggled:")
            #expect(!toolbar.isVisible)
            tap.send(to: rig.view, "toolbarToggled:")
            #expect(toolbar.isVisible)
            #expect(rig.view.accessibilityPerformMagicTap() && !toolbar.isVisible)
            #expect(rig.view.accessibilityActivate() && toolbar.isVisible)
            rig.view.insertText("z") // dispatch marker after every toggle
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).last == .init(key: 122, down: false)
            })
            #expect(await rig.peer.keyEvents(from: rig.base) == [.init(key: 122, down: true), .init(key: 122, down: false)])
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty)
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// Deliberate product decision: no local keyboard shortcut. Command-Shift-T is
    /// ordinary typing: delivered exactly, and like any typing it dismisses a
    /// visible toolbar; it never shows a hidden one.
    @MainActor @Test func commandShiftTReachesTheMacAsOrdinaryTyping() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            @MainActor func chord() {
                rig.view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
                rig.view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
                rig.view.keyDown(.keyboardT, symbol: 0x74)
                rig.view.keyUp(.keyboardT); rig.view.keyUp(.keyboardLeftShift); rig.view.keyUp(.keyboardLeftGUI)
            }
            #expect(toolbar.isVisible)
            chord()
            #expect(!toolbar.isVisible)
            chord()
            #expect(!toolbar.isVisible)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: rig.base).count == 12 })
            let once: [FakeControlPeer.KeyEvent] = [
                .init(key: 0xffeb, down: true), .init(key: 0xffe1, down: true), .init(key: 0x74, down: true),
                .init(key: 0x74, down: false), .init(key: 0xffe1, down: false), .init(key: 0xffeb, down: false),
            ]
            #expect(await rig.peer.keyEvents(from: rig.base) == once + once)
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty)
        }
    }

    /// Pointer ownership: the pointer is local while the toolbar is visible and locked
    /// again only after the remote button is released. Every real lock change
    /// runs the existing release barrier (`focusLost` → `cancelInput`),
    /// performed here explicitly where the system would change the lock.
    @MainActor @Test func pointerHandOverKeepsRemoteButtonsBalanced() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            let p = CGPoint(x: 582, y: 300), q = CGPoint(x: 620, y: 330)
            #expect(toolbar.isVisible && !toolbar.prefersPointerLock)
            rig.view.onInput?(.button(p, 1, false))  // local pointer: a desktop press dismisses the toolbar…
            #expect(!toolbar.isVisible && !toolbar.prefersPointerLock) // …and the drag keeps the pointer
            rig.view.onInput?(.button(q, 1, false))
            rig.view.onInput?(.button(q, 0, false))
            #expect(toolbar.prefersPointerLock)
            rig.view.cancelInput()                   // lock acquired
            rig.view.onInput?(.relative(CGPoint(x: 5, y: 5)))
            rig.view.onInput?(.button(.zero, 1, true)) // locked press: the lock stays
            #expect(toolbar.prefersPointerLock)
            rig.view.onToolbarToggle?()              // toolbar shown while that button is held
            #expect(toolbar.isVisible && !toolbar.prefersPointerLock)
            rig.view.cancelInput()                   // lock released: the held button is released
            rig.view.onInput?(.click(p, 1, false))   // local-pointer click on the desktop
            #expect(!toolbar.isVisible && toolbar.prefersPointerLock)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.pointerMasks(from: rig.base).count == 8 })
            let masks = await rig.peer.pointerMasks(from: rig.base)
            #expect(masks == [1, 1, 0, 0, 1, 0, 1, 0]) // drag, move, locked press released, click
            #expect(await rig.peer.keyEvents(from: rig.base).isEmpty)
        }
    }

    /// Holding Command while the toolbar auto-hides must not release
    /// Command remotely when pointer lock is acquired; the later key-up is the
    /// only release. The handover barrier sends nothing (no button is held).
    @MainActor @Test func commandHeldAcrossAutomaticDismissalAndLockAcquisition() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            #expect(toolbar.isVisible && !toolbar.prefersPointerLock)
            rig.view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            #expect(toolbar.isVisible) // a modifier down dismisses nothing
            timers.fire(try #require(timers.live.first { $0.delay == SessionToolbar.autoHideDelay }))
            #expect(!toolbar.isVisible && toolbar.prefersPointerLock)
            rig.view.cancelPointer() // lock acquired
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base) == [.init(key: 0xffeb, down: true)]
            })
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty) // the handover sent nothing
            rig.view.keyUp(.keyboardLeftGUI)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).count == 2
            })
            #expect(await rig.peer.keyEvents(from: rig.base)
                == [.init(key: 0xffeb, down: true), .init(key: 0xffeb, down: false)])
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty)
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// An ordinary key held across toolbar-driven lock transitions in
    /// both directions. The key-down itself dismisses the toolbar (intentional
    /// action); neither the acquisition nor the later release handover may
    /// release the still-held key.
    @MainActor @Test func ordinaryKeyHeldAcrossToolbarDrivenLockTransitions() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            rig.view.keyDown(.keyboardA, symbol: 0x61)
            #expect(!toolbar.isVisible && toolbar.prefersPointerLock) // typing dismisses, lock requested
            rig.view.cancelPointer() // lock acquired
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)]
            })
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty)
            rig.view.onToolbarToggle?() // toolbar shown again
            #expect(toolbar.isVisible && !toolbar.prefersPointerLock)
            rig.view.cancelPointer() // lock released
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)]
            })
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty)
            rig.view.keyUp(.keyboardA)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).count == 2
            })
            #expect(await rig.peer.keyEvents(from: rig.base)
                == [.init(key: 0x61, down: true), .init(key: 0x61, down: false)])
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty)
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// After a lock transition with Command held, a Command-click is
    /// delivered while Command is still down remotely (modifier-assisted), and
    /// the later key-up is the only release.
    @MainActor @Test func modifierAssistedClickAfterLockTransition() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            let p = CGPoint(x: 582, y: 300)
            rig.view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            timers.fire(try #require(timers.live.first { $0.delay == SessionToolbar.autoHideDelay }))
            #expect(!toolbar.isVisible && toolbar.prefersPointerLock)
            rig.view.cancelPointer() // lock acquired
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base) == [.init(key: 0xffeb, down: true)]
            })
            rig.view.onInput?(.click(p, 1, false)) // Command-click on the desktop
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.pointerMasks(from: rig.base) == [1, 0] })
            #expect(await rig.peer.keyEvents(from: rig.base) == [.init(key: 0xffeb, down: true)])
            rig.view.keyUp(.keyboardLeftGUI)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).count == 2
            })
            #expect(await rig.peer.pointerMasks(from: rig.base) == [1, 0])
            #expect(await rig.peer.keyEvents(from: rig.base)
                == [.init(key: 0xffeb, down: true), .init(key: 0xffeb, down: false)])
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// Rapid toolbar toggles with Command held. Every handover leaves
    /// the key alone; the later key-up is the only release.
    @MainActor @Test func rapidToolbarTogglesPreserveHeldKeys() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            rig.view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            for _ in 0..<10 {
                rig.view.onToolbarToggle?()
                rig.view.cancelPointer() // each transition hands the pointer over
            }
            #expect(toolbar.isVisible) // an even count returns to shown
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base) == [.init(key: 0xffeb, down: true)]
            })
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty)
            rig.view.keyUp(.keyboardLeftGUI)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).count == 2
            })
            #expect(await rig.peer.keyEvents(from: rig.base)
                == [.init(key: 0xffeb, down: true), .init(key: 0xffeb, down: false)])
            #expect(await rig.peer.pointerMasks(from: rig.base).isEmpty)
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// Genuine focus loss still releases all remote input at once
    /// (buttons first, then keys in reverse), forgets held keys locally so
    /// their later key-ups send nothing, and leaves input balanced.
    @MainActor @Test func actualFocusLossStillReleasesAllRemoteInput() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            let p = CGPoint(x: 582, y: 300)
            rig.view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            rig.view.keyDown(.keyboardA, symbol: 0x61)
            rig.view.onInput?(.button(p, 1, false))
            rig.view.cancelInput() // genuine focus loss
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.pointerMasks(from: rig.base) == [1, 0] })
            #expect(await rig.peer.keyEvents(from: rig.base) == [
                .init(key: 0xffeb, down: true), .init(key: 0x61, down: true),
                .init(key: 0x61, down: false), .init(key: 0xffeb, down: false),
            ])
            rig.view.keyUp(.keyboardA); rig.view.keyUp(.keyboardLeftGUI) // forgotten locally: nothing more
            await rig.controller.inputTask?.value
            #expect(await rig.peer.keyEvents(from: rig.base).count == 4)
            #expect(await rig.peer.pointerMasks(from: rig.base) == [1, 0])
            rig.view.onInput?(.click(p, 1, false)) // balanced afterwards
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.pointerMasks(from: rig.base) == [1, 0, 1, 0]
            })
            #expect(await rig.peer.keyEvents(from: rig.base).count == 4)
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// Accessory modifiers reach the Mac around the keys they modify: a
    /// one-shot Command around one keystroke, a locked one across several
    /// until it is turned off.
    @MainActor @Test func accessoryShortcutsReachTheMacInOrder() async throws {
        try await withController { rig in
            rig.view.toggleModifier(.command)
            rig.view.insertText("c")
            rig.view.lockModifier(.command)
            rig.view.stroke(0xff09)
            rig.view.stroke(0xff09)
            rig.view.toggleModifier(.command)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: rig.base).count == 10 })
            #expect(await rig.peer.keyEvents(from: rig.base) == Self.keys([
                (0xffeb, true), (0x63, true), (0x63, false), (0xffeb, false),
                (0xffeb, true), (0xff09, true), (0xff09, false), (0xff09, true), (0xff09, false), (0xffeb, false),
            ]))
        }
    }

    /// A brief accessory arrow reaches the Mac with Option as Meta_L, which
    /// the Mac's screen sharing server reads as Option, and Command as
    /// Super_L: one-shot and locked Option, then Command, then a plain arrow,
    /// each one keystroke with no other modifier.
    @MainActor @Test func accessoryOptionAndCommandArrowsReachTheMacAsDistinctKeys() async throws {
        try await withController { rig in
            @MainActor func briefLeft() { rig.view.endKeyRepeat(rig.view.beginKeyRepeat(0xff51)) }
            rig.view.toggleModifier(.option)
            briefLeft()
            rig.view.lockModifier(.option)
            briefLeft()
            rig.view.toggleModifier(.option)
            rig.view.toggleModifier(.command)
            briefLeft()
            briefLeft()
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: rig.base).count == 14 })
            #expect(await rig.peer.keyEvents(from: rig.base) == Self.keys([
                (0xffe7, true), (0xff51, true), (0xff51, false), (0xffe7, false),
                (0xffe7, true), (0xff51, true), (0xff51, false), (0xffe7, false),
                (0xffeb, true), (0xff51, true), (0xff51, false), (0xffeb, false),
                (0xff51, true), (0xff51, false),
            ]))
        }
    }

    /// An overflow while Command is locked and Option armed: the release
    /// barrier lifts Command once, the armed Option never reaches the Mac, and
    /// the next keystroke is plain.
    @MainActor @Test func overflowWithALockedModifierReleasesItOnceAndRecoversClean() async throws {
        try await withController { rig in
            rig.view.lockModifier(.command)
            rig.view.toggleModifier(.option)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: rig.base).count == 1 })
            rig.view.insertText(String(repeating: "x", count: 257))
            #expect(rig.controller.inputOverflowNotice == .recovering)
            #expect(VirtualModifier.allCases.allSatisfy { rig.view.modifierState($0) == .off })
            await rig.controller.inputTask?.value
            #expect(rig.controller.inputReady)
            rig.view.insertText("z")
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).last == .init(key: 0x7a, down: false)
            })
            #expect(await rig.peer.keyEvents(from: rig.base) == Self.keys([(0xffeb, true), (0xffeb, false), (0x7a, true), (0x7a, false)]))
        }
    }

    /// The input epoch changes while Command is locked and Shift armed: both
    /// end with the old epoch and never return in the new one.
    @MainActor @Test func anEpochChangeCannotReviveAnAccessoryModifier() async throws {
        try await withController { rig in
            let epoch = rig.controller.inputEpoch
            rig.view.lockModifier(.command)
            rig.view.toggleModifier(.shift)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: rig.base).count == 1 })
            try await rig.peer.sendUnchangedLayout()
            try #require(await eventually(.seconds(1)) { await rig.controller.inputEpoch > epoch })
            try #require(await eventually(.seconds(1)) { await rig.controller.inputReady })
            #expect(VirtualModifier.allCases.allSatisfy { rig.view.modifierState($0) == .off })
            rig.view.insertText("n")
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).last == .init(key: 0x6e, down: false)
            })
            #expect(await rig.peer.keyEvents(from: rig.base) == Self.keys([(0xffeb, true), (0xffeb, false), (0x6e, true), (0x6e, false)]))
        }
    }

    /// Focus loss with a physical Shift held, Command locked and Control
    /// armed: the barrier lifts what the Mac holds, once each, and the later
    /// physical key-up sends nothing.
    @MainActor @Test func focusLossReleasesAccessoryAndPhysicalModifiers() async throws {
        try await withController { rig in
            rig.view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
            rig.view.lockModifier(.command)
            rig.view.toggleModifier(.control)
            rig.view.cancelInput()
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: rig.base).count == 4 })
            #expect(VirtualModifier.allCases.allSatisfy { rig.view.modifierState($0) == .off })
            rig.view.keyUp(.keyboardLeftShift)
            rig.view.insertText("q")
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).last == .init(key: 0x71, down: false)
            })
            #expect(await rig.peer.keyEvents(from: rig.base) == Self.keys([
                (0xffe1, true), (0xffeb, true), (0xffeb, false), (0xffe1, false), (0x71, true), (0x71, false),
            ]))
        }
    }

    /// A tap with Command armed, in Direct and Trackpad mode: Command goes
    /// down before the press and up after the release.
    @MainActor @Test(arguments: [false, true]) func aModifiedClickReachesTheMacInsideItsModifier(_ trackpad: Bool) async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: trackpad)
            await rig.controller.inputTask?.value
            let base = await rig.peer.received.count
            rig.view.toggleModifier(.command)
            tap(hand, taps: 1)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: base).count == 2 })
            #expect(await rig.peer.kinds(from: base).filter { [UInt8(4), 0x10].contains($0) } == [4, 0x10, 0x10, 4])
            #expect(await rig.peer.keyEvents(from: base) == Self.keys([(0xffeb, true), (0xffeb, false)]))
            #expect(await rig.peer.pointerMasks(from: base) == [1, 0])
        }
    }

    /// A Direct tap outside the desktop is no remote action: Command stays
    /// armed and nothing reaches the Mac until a tap on the desktop uses it.
    @MainActor @Test func aTapOutsideTheDesktopKeepsTheModifierArmed() async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: false)
            await rig.controller.inputTask?.value
            let base = await rig.peer.received.count
            rig.view.toggleModifier(.command)
            tap(hand, taps: 1, at: CGPoint(x: 1500, y: 300))
            #expect(rig.view.modifierState(.command) == .armed)
            hand.clock.now += 6
            tap(hand, taps: 1, at: CGPoint(x: 300, y: 200))
            #expect(rig.view.modifierState(.command) == .off)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.pointerMasks(from: base) == [1, 0] })
            _ = await eventually(.seconds(1)) { await rig.peer.keyEvents(from: base).count >= 2 }  // Command's up follows the release
            #expect(await rig.peer.kinds(from: base).filter { [UInt8(4), 0x10].contains($0) } == [4, 0x10, 0x10, 4])
            #expect(await rig.peer.keyEvents(from: base) == Self.keys([(0xffeb, true), (0xffeb, false)]))
        }
    }

    /// A physical Command and C pressed while input recovers from an overflow
    /// are rejected and hold nothing: once input reopens, locking the
    /// accessory's Command sends its own down, the shortcut reaches the Mac
    /// inside it, the late key-ups send nothing and unlocking releases Command once.
    @MainActor @Test func physicalKeysRejectedDuringRecoveryHoldNothingAfterIt() async throws {
        try await withController { rig in
            rig.view.insertText(String(repeating: "x", count: 257))
            #expect(rig.controller.inputOverflowNotice == .recovering && !rig.controller.inputReady)
            rig.view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            rig.view.keyDown(.keyboardC, symbol: 0x63)
            await rig.controller.inputTask?.value
            try #require(rig.controller.inputReady)
            rig.view.lockModifier(.command)
            rig.view.keyUp(.keyboardLeftGUI)
            rig.view.insertText("c")
            rig.view.keyUp(.keyboardC)
            rig.view.toggleModifier(.command)
            await rig.controller.inputTask?.value
            _ = await eventually(.seconds(2)) { await rig.peer.keyEvents(from: rig.base).count >= 4 }
            #expect(await rig.peer.keyEvents(from: rig.base) == Self.keys([(0xffeb, true), (0x63, true), (0x63, false), (0xffeb, false)]))
        }
    }

    /// A pointer device's button pressed on the desktop with Command armed and
    /// let go off it: the release reaches the Mac at the last position on the
    /// desktop before Command goes up, and the next move and click are plain.
    /// A press or a click off the desktop that holds nothing stays rejected.
    @MainActor @Test func aPointerReleaseOffTheDesktopCompletesBeforeItsModifier() async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: false)
            await rig.controller.inputTask?.value
            let base = await rig.peer.received.count
            let fingers = FingerSet([.zero]), touch = FingerTouch(fingers, 0), event = PointerEventSample()
            touch.touchType = .indirectPointer
            @MainActor func pointer(_ phase: UITouch.Phase, at point: CGPoint, _ buttons: UIEvent.ButtonMask) {
                fingers.points[0] = point
                touch.touchPhase = phase
                event.buttons = buttons
                switch phase {
                case .began: rig.view.touchesBegan([touch], with: event)
                case .ended: rig.view.touchesEnded([touch], with: event)
                default: rig.view.touchesMoved([touch], with: event)
                }
            }
            let inside = CGPoint(x: 300, y: 200), off = CGPoint(x: 1500, y: 300)
            rig.view.toggleModifier(.command)
            pointer(.began, at: inside, [.primary])
            pointer(.moved, at: off, [.primary])
            pointer(.ended, at: off, [])
            #expect(rig.view.modifierState(.command) == .off)
            pointer(.began, at: off, [.primary])
            pointer(.ended, at: off, [])
            tap(hand, taps: 1, at: off)
            let hover = HoverSample()
            hover.point = CGPoint(x: 320, y: 220)
            _ = rig.view.perform(NSSelectorFromString("hovered:"), with: hover)
            hand.clock.now += 6
            tap(hand, taps: 1, at: CGPoint(x: 340, y: 240))
            await rig.controller.inputTask?.value
            _ = await eventually(.seconds(2)) { await rig.peer.pointerEvents(from: base).count >= 5 }
            let events = await rig.peer.pointerEvents(from: base)
            #expect(events.map(\.mask) == [1, 0, 0, 1, 0])
            #expect(events.count == 5 && events[1].position == events[0].position)
            #expect(await rig.peer.keyEvents(from: base) == Self.keys([(0xffeb, true), (0xffeb, false)]))
            #expect(await rig.peer.kinds(from: base).filter { [UInt8(4), 0x10].contains($0) } == [4, 0x10, 0x10, 4, 0x10, 0x10, 0x10])
        }
    }

    /// A tap just off the desktop and at once one just on it, which UIKit
    /// counts as its second tap, with Command armed: the rejected tap counts
    /// for nothing, so the accepted one is a single click inside Command. A
    /// quick tap after it continues the run as a double click. The rejected
    /// tap is the first of UIKit's new series, so the single click of an
    /// earlier series never continues into it.
    @MainActor @Test(arguments: [false, true])
    func aRejectedTapNeverMakesTheNextAcceptedOneADoubleClick(_ afterAnEarlierClick: Bool) async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: false)
            await rig.controller.inputTask?.value
            let base = await rig.peer.received.count
            if afterAnEarlierClick {
                tap(hand, taps: 1, at: CGPoint(x: 1100, y: 300))
                hand.clock.now += 1
            }
            rig.view.toggleModifier(.command)
            tap(hand, taps: 1, at: CGPoint(x: 1170, y: 300))
            #expect(rig.view.modifierState(.command) == .armed)
            tap(hand, taps: 2, at: CGPoint(x: 1158, y: 300))
            tap(hand, taps: 3, at: CGPoint(x: 1159, y: 301))
            await rig.controller.inputTask?.value
            let earlier: [UInt8] = afterAnEarlierClick ? [1, 0] : []
            _ = await eventually(.seconds(2)) { pointerTransitions(await rig.peer.pointerEvents(from: base)).count >= earlier.count + 4 }
            let edges = pointerTransitions(await rig.peer.pointerEvents(from: base))
            #expect(edges.map(\.mask) == earlier + [1, 0, 1, 0])
            #expect(edges.map(\.flags) == earlier.map { _ in singleClick } + [singleClick, singleClick, doubleClick, doubleClick])
            #expect(await rig.peer.keyEvents(from: base) == Self.keys([(0xffeb, true), (0xffeb, false)]))
            #expect(await rig.peer.kinds(from: base).filter { [UInt8(4), 0x10].contains($0) }
                    == earlier.map { _ in UInt8(0x10) } + [4, 0x10, 0x10, 4, 0x10, 0x10])
        }
    }

    /// The session's scene going to the background, or the device locking,
    /// ends accessory input with no other callback: a locked Command is
    /// released once, even as the other signal and app resignation follow,
    /// and the held arrow never repeats again. Until the scene is active again
    /// with nothing locked, no new input reaches the Mac: physical keys, a
    /// lock, typing, a new arrow, a tap and Escape send nothing, their late
    /// key-ups send nothing, and a modifier armed meanwhile is gone after the
    /// return. Unlocking in the background, or the foreground while still
    /// locked, opens nothing. The next keystroke is plain and a fresh one-shot
    /// click works. Transient inactivity ends nothing.
    @MainActor @Test(.appLifecycleExclusive, arguments: [SceneSignal.didEnterBackground, .protectedDataWillBecomeUnavailable])
    func sceneRevocationEndsAccessoryInputOnce(_ revocation: SceneSignal) async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            let hand = controllerHand(rig, trackpad: false), clock = hand.clock
            let backgroundFirst = revocation == .didEnterBackground
            view.lockModifier(.command)
            let press = view.beginKeyRepeat(0xff51)
            await c.inputTask?.value
            clock.now += 0.6
            view.advanceKeyRepeat()
            await c.inputTask?.value
            c.sceneSignal(.willDeactivate)
            #expect(view.modifierState(.command) == .locked)
            c.sceneSignal(revocation)
            #expect(view.modifierState(.command) == .off)
            view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            view.keyDown(.keyboardA, symbol: 0x61)
            view.lockModifier(.option)
            view.insertText("z")
            let arrow = view.beginKeyRepeat(0xff53)
            tap(hand, taps: 1, at: CGPoint(x: 300, y: 200))
            c.escape()
            clock.now += 1
            view.advanceKeyRepeat()
            view.endKeyRepeat(arrow)
            view.keyUp(.keyboardA)
            #expect(view.modifierState(.option) == .off)
            c.sceneSignal(backgroundFirst ? .protectedDataWillBecomeUnavailable : .didEnterBackground)
            _ = view.perform(NSSelectorFromString("focusLost"))
            // One source ends: unlocked on the way back from the background, or in the foreground still locked.
            let partial: [SceneSignal] = backgroundFirst ? [.protectedDataDidBecomeAvailable, .willEnterForeground] : [.willEnterForeground, .didActivate]
            for signal in partial { c.sceneSignal(signal) }
            #expect(c.sceneState.activity == (backgroundFirst ? .inactive : .locked))
            view.toggleModifier(.shift)
            view.insertText("y")
            view.keyDown(.keyboardB, symbol: 0x62)
            view.keyUp(.keyboardB)
            await c.inputTask?.value
            let released = Self.keys([(0xffeb, true), (0xff51, true), (0xff51, false), (0xff51, true), (0xff51, false), (0xffeb, false)])
            _ = await eventually(.milliseconds(500)) { await rig.peer.keyEvents(from: rig.base).count > released.count }
            let keysWhileRevoked = await rig.peer.keyEvents(from: rig.base)
            let pointerWhileRevoked = await rig.peer.pointerEvents(from: rig.base)
            #expect(keysWhileRevoked == released)
            #expect(pointerWhileRevoked.isEmpty)
            #expect(view.modifierState(.shift) == .armed)
            let returnBase = await rig.peer.received.count
            c.sceneSignal(backgroundFirst ? .didActivate : .protectedDataDidBecomeAvailable)
            #expect(c.sceneState.activity == .active)
            #expect(view.modifierState(.shift) == .off)
            clock.now += 1
            view.advanceKeyRepeat()
            view.endKeyRepeat(press)
            view.keyUp(.keyboardLeftGUI)
            view.insertText("q")
            view.toggleModifier(.command)
            tap(hand, taps: 1, at: CGPoint(x: 320, y: 220))
            await c.inputTask?.value
            _ = await eventually(.seconds(2)) { await rig.peer.keyEvents(from: rig.base).last == .init(key: 0xffeb, down: false) }
            let keys = await rig.peer.keyEvents(from: rig.base)
            #expect(keys == released + Self.keys([(0x71, true), (0x71, false), (0xffeb, true), (0xffeb, false)]))
            let edges = pointerTransitions(await rig.peer.pointerEvents(from: rig.base))
            #expect(edges.map(\.mask) == [1, 0] && edges.map(\.flags) == [singleClick, singleClick])
            #expect(await rig.peer.kinds(from: returnBase).filter { [UInt8(4), 0x10].contains($0) } == [4, 4, 4, 0x10, 0x10, 4])
        }
    }

    /// Input that recovers from an overflow while the scene is in the
    /// background is ready on the transport only: physical keys, a lock,
    /// typing and Escape still send nothing until the scene is active again,
    /// a modifier armed meanwhile is gone, and the next keystroke is plain.
    @MainActor @Test(.appLifecycleExclusive) func overflowRecoveryInTheBackgroundOpensNoInput() async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            view.insertText(String(repeating: "x", count: 257))
            #expect(c.inputOverflowNotice == .recovering && !c.inputReady)
            c.sceneSignal(.didEnterBackground)
            await c.inputTask?.value
            try #require(c.inputReady)
            view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            view.lockModifier(.option)
            view.toggleModifier(.shift)
            view.insertText("q")
            c.escape()
            view.keyUp(.keyboardLeftGUI)
            await c.inputTask?.value
            #expect(view.modifierState(.option) == .off)
            for signal: SceneSignal in [.willEnterForeground, .didActivate] { c.sceneSignal(signal) }
            #expect(view.modifierState(.shift) == .off)
            view.insertText("w")
            await c.inputTask?.value
            _ = await eventually(.seconds(2)) { await rig.peer.keyEvents(from: rig.base).last == .init(key: 0x77, down: false) }
            let keys = await rig.peer.keyEvents(from: rig.base)
            #expect(keys == Self.keys([(0x77, true), (0x77, false)]))
        }
    }

    /// A session started while the device is locked becomes ready on the
    /// transport, yet nothing reaches the Mac while the lock lasts: not after
    /// the view's scene is bound again, nor once the scene is active. Unlocking
    /// opens input and the next keystroke is plain.
    @MainActor @Test(.appLifecycleExclusive) func aSessionStartedWhileLockedSendsNothingUntilUnlocked() async throws {
        try await withController(protectedDataAvailable: { false }) { rig in
            let c = rig.controller, view = rig.view
            #expect(c.sceneState.activity == .locked && c.inputReady)
            view.onWindowSceneChanged?(nil)
            c.sceneSignal(.didActivate)
            #expect(c.sceneState.activity == .locked)
            view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            view.lockModifier(.command)
            view.insertText("q")
            c.escape()
            view.keyUp(.keyboardLeftGUI)
            await c.inputTask?.value
            #expect(view.modifierState(.command) == .off)
            c.sceneSignal(.protectedDataDidBecomeAvailable)
            #expect(c.sceneState.activity == .active)
            view.insertText("w")
            await c.inputTask?.value
            _ = await eventually(.seconds(2)) { await rig.peer.keyEvents(from: rig.base).last == .init(key: 0x77, down: false) }
            let keys = await rig.peer.keyEvents(from: rig.base)
            #expect(keys == Self.keys([(0x77, true), (0x77, false)]))
        }
    }

    /// A tap whose fingers land while the scene is in the background and
    /// lift only once it is active again, when UIKit recognizes it, clicks
    /// nothing: the return ended every touch under way. Command armed after
    /// the return stays armed, and the next tap is a single click inside it,
    /// even where UIKit counts it as the second tap of a series.
    @MainActor @Test(.appLifecycleExclusive, arguments: [1, 2])
    func aTapBegunWhileRevokedNeverClicksAfterTheReturn(_ fingers: Int) async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            let hand = controllerHand(rig, trackpad: false)
            hand.fingers.points = [CGPoint(x: 300, y: 200), CGPoint(x: 360, y: 200)]
            await c.inputTask?.value
            let base = await rig.peer.received.count
            c.sceneSignal(.didEnterBackground)
            for i in 0..<fingers { touchDown(hand, i) }
            for signal: SceneSignal in [.willEnterForeground, .didActivate] { c.sceneSignal(signal) }
            #expect(c.sceneState.activity == .active)
            view.toggleModifier(.command)
            for i in 0..<fingers { hand.lift(i) }
            recognizeTap(hand, fingers: fingers)
            #expect(view.modifierState(.command) == .armed)
            for i in 0..<fingers { touchDown(hand, i).touchTapCount = 2 }
            for i in 0..<fingers { hand.lift(i) }
            recognizeTap(hand, fingers: fingers)
            #expect(view.modifierState(.command) == .off)
            await c.inputTask?.value
            _ = await eventually(.seconds(2)) { await rig.peer.keyEvents(from: base).count >= 2 }
            _ = await eventually(.milliseconds(300)) { pointerTransitions(await rig.peer.pointerEvents(from: base)).count > 2 }
            let edges = pointerTransitions(await rig.peer.pointerEvents(from: base))
            let masks = edges.map(\.mask), flags = edges.map(\.flags)
            let keys = await rig.peer.keyEvents(from: base)
            let kinds = await rig.peer.kinds(from: base).filter { [UInt8(4), 0x10].contains($0) }
            #expect(masks == [fingers == 1 ? 1 : 2, 0])
            if fingers == 1 { #expect(flags == [singleClick, singleClick]) }
            #expect(keys == Self.keys([(0xffeb, true), (0xffeb, false)]))
            #expect(kinds == [4, 0x10, 0x10, 4])
        }
    }

    /// A tap whose fingers land and lift while the scene is in the background
    /// may be recognized only after the return: a two-finger tap waits for
    /// the local two-finger double tap to fail, a one-finger tap for the
    /// two-finger one. It clicks nothing then, not even once a new finger is
    /// down, moving the pointer, and seen by the waiting tap. That finger
    /// only moves the pointer; the next tap clicks once inside Command armed
    /// after the return.
    @MainActor @Test(.appLifecycleExclusive, arguments: [1, 2])
    func aTapRecognizedOnlyAfterTheReturnNeverClicks(_ fingers: Int) async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            let hand = controllerHand(rig, trackpad: true)
            hand.fingers.points = [CGPoint(x: 300, y: 200), CGPoint(x: 360, y: 200)]
            await c.inputTask?.value
            let base = await rig.peer.received.count
            c.sceneSignal(.didEnterBackground)
            for i in 0..<fingers { touchDown(hand, i) }
            for i in 0..<fingers { hand.lift(i) }
            for signal: SceneSignal in [.willEnterForeground, .didActivate] { c.sceneSignal(signal) }
            view.toggleModifier(.command)
            touchDown(hand, 0)
            hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
            hand.clock.now += DesktopView.secondFingerWindow
            hand.move(0, by: CGPoint(x: 9, y: 5))
            recognizeTap(hand, fingers: fingers)
            #expect(view.modifierState(.command) == .armed)
            hand.move(0, by: CGPoint(x: 9, y: 5))
            hand.lift(0)
            hand.report(.ended)
            for i in 0..<fingers { touchDown(hand, i) }
            for i in 0..<fingers { hand.lift(i) }
            recognizeTap(hand, fingers: fingers)
            await c.inputTask?.value
            _ = await eventually(.seconds(2)) { await rig.peer.keyEvents(from: base).count >= 2 }
            _ = await eventually(.milliseconds(300)) { pointerTransitions(await rig.peer.pointerEvents(from: base)).count > 2 }
            let masks = pointerTransitions(await rig.peer.pointerEvents(from: base)).map(\.mask)
            let keys = await rig.peer.keyEvents(from: base)
            let kinds = await rig.peer.kinds(from: base).filter { [UInt8(4), 0x10].contains($0) }
            #expect(masks == [fingers == 1 ? 1 : 2, 0])
            #expect(keys == Self.keys([(0xffeb, true), (0xffeb, false)]))
            #expect(Array(kinds.suffix(4)) == [4, 0x10, 0x10, 4])
        }
    }

    /// A pointer device's button pressed on the desktop while the scene is in
    /// the background is refused; held through the return, it only moves the
    /// pointer: no press and no release reach the Mac, and Command armed after
    /// the return stays armed. The device's next press presses inside it.
    @MainActor @Test(.appLifecycleExclusive) func aPointerPressRefusedWhileRevokedNeverPressesAfterTheReturn() async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            await c.inputTask?.value
            let base = await rig.peer.received.count
            c.sceneSignal(.didEnterBackground)
            let held = PointerContact(view)
            held.send(.began, at: CGPoint(x: 300, y: 200), [.primary])
            for signal: SceneSignal in [.willEnterForeground, .didActivate] { c.sceneSignal(signal) }
            view.toggleModifier(.command)
            held.send(.moved, at: CGPoint(x: 320, y: 210), [.primary])
            held.send(.moved, at: CGPoint(x: 340, y: 220), [.primary])
            held.send(.ended, at: CGPoint(x: 340, y: 220), [])
            #expect(view.modifierState(.command) == .armed)
            let next = PointerContact(view)
            next.send(.began, at: CGPoint(x: 360, y: 230), [.primary])
            next.send(.ended, at: CGPoint(x: 360, y: 230), [])
            await c.inputTask?.value
            _ = await eventually(.seconds(2)) { await rig.peer.keyEvents(from: base).count >= 2 }
            _ = await eventually(.milliseconds(300)) { pointerTransitions(await rig.peer.pointerEvents(from: base)).count > 2 }
            let masks = pointerTransitions(await rig.peer.pointerEvents(from: base)).map(\.mask)
            let keys = await rig.peer.keyEvents(from: base)
            let kinds = await rig.peer.kinds(from: base).filter { [UInt8(4), 0x10].contains($0) }
            #expect(masks == [1, 0])
            #expect(keys == Self.keys([(0xffeb, true), (0xffeb, false)]))
            #expect(Array(kinds.suffix(4)) == [4, 0x10, 0x10, 4])
        }
    }

    /// A reset of input (here, focus loss) while touches are under way
    /// releases what they hold once; what they do afterwards never presses or
    /// clicks. A pointer device's button still held only moves the pointer,
    /// and a finger already down lifts into a tap that UIKit still recognizes
    /// and that clicks nothing. Nothing touches a modifier. The next tap is a
    /// plain single click, even where UIKit counts it as the second tap of a
    /// series, and the device's next press presses.
    @MainActor @Test func aResetEndsTouchesUnderWayWithoutAFreshPressOrClick() async throws {
        try await withController { rig in
            let view = rig.view
            let hand = controllerHand(rig, trackpad: false)
            await rig.controller.inputTask?.value
            let base = await rig.peer.received.count
            let held = PointerContact(view)
            held.send(.began, at: CGPoint(x: 300, y: 200), [.primary])
            _ = view.perform(NSSelectorFromString("focusLost"))
            held.send(.moved, at: CGPoint(x: 320, y: 210), [.primary])
            held.send(.ended, at: CGPoint(x: 320, y: 210), [])
            touchDown(hand, 0)
            _ = view.perform(NSSelectorFromString("focusLost"))
            hand.lift(0)
            recognizeTap(hand, fingers: 1)
            touchDown(hand, 0).touchTapCount = 2
            hand.lift(0)
            recognizeTap(hand, fingers: 1)
            let next = PointerContact(view)
            next.send(.began, at: CGPoint(x: 360, y: 230), [.primary])
            next.send(.ended, at: CGPoint(x: 360, y: 230), [])
            await rig.controller.inputTask?.value
            let peer = rig.peer
            _ = await eventually(.seconds(2)) { pointerTransitions(await peer.pointerEvents(from: base)).count >= 6 }
            _ = await eventually(.milliseconds(300)) { pointerTransitions(await peer.pointerEvents(from: base)).count > 6 }
            let edges = pointerTransitions(await rig.peer.pointerEvents(from: base))
            let masks = edges.map(\.mask), flags = edges.map(\.flags)
            let keys = await rig.peer.keyEvents(from: base)
            #expect(masks == [1, 0, 1, 0, 1, 0])
            #expect(flags.count == 6 && flags[2] == singleClick && flags[3] == singleClick)
            #expect(keys.isEmpty)
        }
    }

    /// A tap whose finger lands while input recovers from an overflow, and
    /// that UIKit recognizes once input is open again, clicks nothing. The
    /// next tap clicks once.
    @MainActor @Test func aTapBegunDuringRecoveryNeverClicksAfterIt() async throws {
        try await withController { rig in
            let c = rig.controller
            let hand = controllerHand(rig, trackpad: false)
            rig.view.insertText(String(repeating: "x", count: 257))
            #expect(c.inputOverflowNotice == .recovering && !c.inputReady)
            touchDown(hand, 0)
            await c.inputTask?.value
            try #require(c.inputReady)
            let base = await rig.peer.received.count
            hand.lift(0)
            recognizeTap(hand, fingers: 1)
            touchDown(hand, 0)
            hand.lift(0)
            recognizeTap(hand, fingers: 1)
            await c.inputTask?.value
            let peer = rig.peer
            _ = await eventually(.seconds(2)) { pointerTransitions(await peer.pointerEvents(from: base)).count >= 2 }
            _ = await eventually(.milliseconds(300)) { pointerTransitions(await peer.pointerEvents(from: base)).count > 2 }
            let edges = pointerTransitions(await rig.peer.pointerEvents(from: base))
            let masks = edges.map(\.mask), flags = edges.map(\.flags)
            #expect(masks == [1, 0])
            #expect(flags == [singleClick, singleClick])
        }
    }

    /// A Direct finger that lands while input is closed on the transport alone
    /// (`reopening`, with no scene change) starts to drag only once input is
    /// ready again. Its held-back press never goes out: it only moves the
    /// pointer, and its lift sends nothing. Command armed while input was
    /// closed survives the reopening, and the next drag presses and releases
    /// inside it.
    @MainActor @Test(arguments: ["overflow", "epoch"])
    func aDirectDragBegunWhileTheTransportRecoversNeverPresses(_ reopening: String) async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            let hand = controllerHand(rig, trackpad: false)
            try await closeTransport(rig, by: reopening)
            touchDown(hand, 0)
            #expect(!c.inputReady)
            view.toggleModifier(.command)
            try await reopenTransport(rig, by: reopening)
            #expect(view.modifierState(.command) == .armed)
            let base = await rig.peer.received.count
            let mark = hand.inputs.count
            hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
            hand.clock.now += DesktopView.secondFingerWindow
            for _ in 0..<2 { hand.move(0, by: CGPoint(x: 9, y: 5)) }
            hand.lift(0)
            hand.report(.ended)
            endTaps(view)
            let stale = hand.since(mark)
            #expect(stale.presses == 0 && !stale.absolutes.isEmpty)
            #expect(view.modifierState(.command) == .armed)
            slide(hand)
            #expect(view.modifierState(.command) == .off)
            try await expectOneModifiedPress(rig, from: base)
        }
    }

    /// A Direct finger that lands while input is closed on the transport alone
    /// is not eligible for the long press once input is ready again, and the
    /// long press that UIKit reports only then never presses, nor does the
    /// finger's drag, nor a later long press after a second finger landed and
    /// lifted beside it. Command armed while input was closed goes to the next
    /// long press, which presses inside it.
    @MainActor @Test(arguments: ["overflow", "epoch"])
    func aDirectLongPressBegunWhileTheTransportRecoversNeverPresses(_ reopening: String) async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            let hand = controllerHand(rig, trackpad: false)
            hand.fingers.points = [CGPoint(x: 300, y: 200), CGPoint(x: 420, y: 260)]
            try await closeTransport(rig, by: reopening)
            touchDown(hand, 0)
            #expect(!c.inputReady)
            view.toggleModifier(.command)
            try await reopenTransport(rig, by: reopening)
            let base = await rig.peer.received.count
            let mark = hand.inputs.count
            hand.clock.now += 0.4
            let eligible = hand.mayBegin(view.longPressRecognizer)
            #expect(!eligible)
            hand.sendHold(.began)
            hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
            hand.move(0, by: CGPoint(x: 9, y: 5))
            hand.sendHold(.changed)
            hand.land(1)
            hand.lift(1)
            hand.sendHold(.began)
            hand.move(0, by: CGPoint(x: 9, y: 5))
            hand.lift(0)
            hand.report(.ended)
            hand.sendHold(.ended)
            endTaps(view)
            #expect(hand.since(mark).presses == 0)
            #expect(view.modifierState(.command) == .armed)
            longPressDrag(hand)
            #expect(view.modifierState(.command) == .off)
            try await expectOneModifiedPress(rig, from: base)
        }
    }

    /// A Trackpad long press armed while input is closed on the transport
    /// alone arms nothing and shows no drag indicator: once input is ready
    /// again, the finger's first movement never presses, only moving the
    /// pointer, and its lift sends nothing. Command armed while input was
    /// closed goes to the next long-press drag, whose first movement presses
    /// inside it.
    @MainActor @Test(arguments: ["overflow", "epoch"])
    func aTrackpadLongPressArmedWhileTheTransportRecoversNeverPresses(_ reopening: String) async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            let hand = controllerHand(rig, trackpad: true)
            let renderer = try #require(c.renderer)
            try await closeTransport(rig, by: reopening)
            touchDown(hand, 0)
            hand.clock.now += 0.4
            hand.sendHold(.began)
            let indicated = renderer.showsPressIndicator
            #expect(!c.inputReady && !indicated)
            view.toggleModifier(.command)
            try await reopenTransport(rig, by: reopening)
            let base = await rig.peer.received.count
            let mark = hand.inputs.count
            hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
            for _ in 0..<2 { hand.move(0, by: CGPoint(x: 6, y: 4)) }
            hand.lift(0)
            hand.report(.ended)
            hand.sendHold(.ended)
            endTaps(view)
            let stale = hand.since(mark)
            #expect(stale.presses == 0 && !stale.relatives.isEmpty)
            #expect(view.modifierState(.command) == .armed)
            longPressDrag(hand)
            #expect(view.modifierState(.command) == .off)
            try await expectOneModifiedPress(rig, from: base)
        }
    }

    /// A Direct finger that landed while input was open and still rests when
    /// pending input overflows owns nothing afterwards: the long press UIKit
    /// reports during the recovery is refused, and once input is ready again
    /// neither a long press nor its drag presses. Command armed during the
    /// recovery goes to the next drag.
    @MainActor @Test func aFingerRestingThroughARecoveryNeverPressesAfterIt() async throws {
        try await withController { rig in
            let c = rig.controller, view = rig.view
            let hand = controllerHand(rig, trackpad: false)
            await c.inputTask?.value
            touchDown(hand, 0)
            try await closeTransport(rig, by: "overflow")
            hand.clock.now += 0.4
            hand.sendHold(.began)
            view.toggleModifier(.command)
            try await reopenTransport(rig, by: "overflow")
            let base = await rig.peer.received.count
            let mark = hand.inputs.count
            hand.sendHold(.began)
            hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
            hand.move(0, by: CGPoint(x: 9, y: 5))
            hand.lift(0)
            hand.report(.ended)
            hand.sendHold(.ended)
            endTaps(view)
            #expect(hand.since(mark).presses == 0)
            #expect(view.modifierState(.command) == .armed)
            slide(hand)
            #expect(view.modifierState(.command) == .off)
            try await expectOneModifiedPress(rig, from: base)
        }
    }

    @MainActor @Test(arguments: ["drag", "hold", "delayed tap"])
    func aFingerThatOverflowsInputWhenItStopsMomentumNeverPresses(_ gesture: String) async throws {
        try await withController { rig in
            let view = rig.view, c = rig.controller, peer = rig.peer
            let hand = controllerHand(rig, trackpad: false)
            let renderer = try #require(c.renderer)
            hand.fingers.points.append(CGPoint(x: 420, y: 200))
            let epoch = c.inputEpoch
            view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
            await c.inputTask?.value
            try #require(await eventually { await peer.keyEvents(from: rig.base) == Self.keys([(0xffe1, true)]) })
            rig.gate.close()
            defer { rig.gate.open() }

            // One uninterrupted main-actor turn fills the FIFO with 508 key
            // transitions and the four phases of a flick. Both fingers lift.
            let fill = hand.inputs.count
            view.insertText(String(repeating: "x", count: 254))
            hand.land(0)
            hand.land(1)
            hand.report(.began)
            for _ in 0..<3 { hand.move([0, 1], by: CGPoint(x: 0, y: 10)) }
            hand.lift(0)
            hand.lift(1)
            hand.report(.ended)
            try #require(hand.inputs.count - fill == 512)
            try #require(hand.wheels.map { $0.1 } == [.began, .changed, .changed, .ended])
            try #require(c.inputReady && c.inputOverflowNotice == nil)

            let landing = hand.inputs.count
            let finger = hand.land(0)
            let crossed = hand.since(landing)
            try #require(crossed.inputs.count == 2 && crossed.wheels == 1 && crossed.releases == 1)
            guard case .wheel(_, .momentumEnded, _) = crossed.inputs[0], case .release = crossed.inputs[1] else {
                Issue.record("Expected momentum end followed synchronously by full cancellation")
                return
            }
            try #require(!c.inputReady && c.inputOverflowNotice == .recovering)
            view.toggleModifier(.command)
            try #require(await eventually { rig.gate.waiting == 1 })
            #expect(!c.inputReady)
            rig.gate.open()
            try await reopenTransport(rig, by: "overflow")
            #expect(c.inputEpoch == epoch && c.inputOverflowNotice == .recovered)
            try #require(await eventually { await peer.keyEvents(from: rig.base).count >= 2 })
            #expect(await peer.keyEvents(from: rig.base) == Self.keys([(0xffe1, true), (0xffe1, false)]))
            let base = await peer.received.count

            let mark = hand.inputs.count
            _ = view.gestureRecognizer(view.longPressRecognizer, shouldReceive: finger)
            _ = view.gestureRecognizer(view.singleTapRecognizer, shouldReceive: finger)
            if gesture == "delayed tap" {
                hand.lift(0)
                // A new finger lands before UIKit resolves the old tap's dependency.
                touchDown(hand, 0)
                recognizeTap(hand, fingers: 1)
                hand.lift(0)
            } else {
                if gesture == "hold" {
                    hand.clock.now += 0.4
                    #expect(!hand.mayBegin(view.longPressRecognizer))
                    hand.sendHold(.began)
                }
                hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
                hand.clock.now += DesktopView.secondFingerWindow
                hand.move(0, by: CGPoint(x: 8, y: 5))
                #expect(!renderer.showsPressIndicator)
                hand.land(1)
                hand.lift(1)
                hand.sendHold(.began)
                #expect(!renderer.showsPressIndicator)
                hand.lift(0)
                hand.report(.ended)
                hand.sendHold(.ended)
            }
            let stale = hand.since(mark)
            #expect(stale.presses == 0 && stale.pointerReleases == 0 && stale.releases == 0)
            #expect(view.modifierState(.command) == .armed)
            slide(hand)
            #expect(view.modifierState(.command) == .off)
            try await expectOneModifiedPress(rig, from: base)
            let dragMasks = await peer.pointerMasks(from: base).drop(while: { $0 == 0 })
            #expect(dragMasks.count >= 3 && dragMasks.dropLast().allSatisfy { $0 == 1 } && dragMasks.last == 0)
        }
    }

    @MainActor @Test(arguments: [UIGestureRecognizer.State.ended, .cancelled, .failed])
    func aRefusedPanFinishesWhileAnotherPointerKeepsDragging(_ terminal: UIGestureRecognizer.State) async throws {
        try await withController { rig in
            let view = rig.view, c = rig.controller, peer = rig.peer
            let hand = controllerHand(rig, trackpad: false)
            try await closeTransport(rig, by: "overflow")
            hand.land(0)
            try await reopenTransport(rig, by: "overflow")
            let base = await peer.received.count
            hand.move(0, by: CGPoint(x: 8, y: 0), pan: .began)
            hand.move(0, by: CGPoint(x: 8, y: 0))
            try #require(await eventually { await peer.pointerMasks(from: base) == [0] })

            let holder = PointerContact(view)
            view.toggleModifier(.command)
            holder.send(.began, at: CGPoint(x: 340, y: 220), [.primary])
            try #require(await eventually { await peer.pointerMasks(from: base) == [0, 1] })
            #expect(await keysAndEdges(peer, from: base) == ["key 0xffeb down", "press 1"])
            let down = try #require(await peer.pointerPositions(from: base).last)
            let mark = hand.inputs.count
            hand.lift(0)
            hand.report(terminal)
            #expect(hand.since(mark).inputs.isEmpty)
            #expect(view.modifierState(.command) == .armed)

            // Motion at a distinct position fences the completion on the peer.
            // Unlike another button sample it cannot reassert a lost mask.
            let hover = HoverSample()
            hover.point = CGPoint(x: 380, y: 240)
            _ = view.perform(NSSelectorFromString("hovered:"), with: hover)
            try #require(await eventually { await peer.pointerPositions(from: base).last != down })
            let probeMasks = await peer.pointerMasks(from: base)
            #expect(probeMasks == [0, 1, 1])
            let probeOrder = await keysAndEdges(peer, from: base)
            #expect(probeOrder == ["key 0xffeb down", "press 1"])

            let drag = CGPoint(x: 410, y: 260)
            let probe = try #require(await peer.pointerPositions(from: base).last)
            holder.send(.moved, at: drag, [.primary])
            try #require(await eventually { await peer.pointerPositions(from: base).last != probe })
            let dragMasks = await peer.pointerMasks(from: base)
            #expect(dragMasks == [0, 1, 1, 1])
            let dragOrder = await keysAndEdges(peer, from: base)
            #expect(dragOrder == ["key 0xffeb down", "press 1"])
            holder.send(.ended, at: drag, [])
            await c.inputTask?.value
            try #require(await eventually { await peer.pointerMasks(from: base).last == 0 })
            _ = await eventually(.seconds(2)) { await peer.keyEvents(from: base).count >= 2 }
            let finalMasks = await peer.pointerMasks(from: base)
            #expect(finalMasks == [0, 1, 1, 1, 0])
            #expect(await peer.keyEvents(from: base) == Self.keys([(0xffeb, true), (0xffeb, false)]))
            let finalOrder = await keysAndEdges(peer, from: base)
            #expect(finalOrder == ["key 0xffeb down", "press 1", "release", "key 0xffeb up"])
            #expect(view.modifierState(.command) == .off)
            let fresh = await peer.received.count
            view.toggleModifier(.command)
            slide(hand)
            try await expectOneModifiedPress(rig, from: fresh)
        }
    }

    @MainActor @Test(arguments: [false, true])
    func aDragStillReleasesWhenTheNextFingerLandsBeforeItsHoldEnds(_ trackpad: Bool) async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: trackpad)
            hand.fingers.points.append(CGPoint(x: 440, y: 240))
            await rig.controller.inputTask?.value
            let base = await rig.peer.received.count
            rig.view.toggleModifier(.command)
            hand.land(0)
            hand.clock.now += 0.4
            hand.sendHold(.began)
            hand.move(0, by: CGPoint(x: 12, y: 0), pan: .began)
            try #require(await eventually { await rig.peer.pointerMasks(from: base).last == 1 })
            hand.lift(0)
            hand.land(1)
            hand.sendHold(.ended)
            hand.lift(1)
            hand.report(.ended)
            try await expectOneModifiedPress(rig, from: base)
            let second = await rig.peer.received.count
            rig.view.toggleModifier(.command)
            longPressDrag(hand)
            try await expectOneModifiedPress(rig, from: second)
        }
    }

    private static func keys(_ events: [(UInt32, Bool)]) -> [FakeControlPeer.KeyEvent] {
        events.map { .init(key: $0.0, down: $0.1) }
    }

    /// A lock release with both a button and Command held releases
    /// the button (balanced handover) but preserves Command; the later key-up
    /// is the only key release.
    @MainActor @Test func pointerHandoverReleasesButtonsButPreservesKeys() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            rig.view.keyDown(.keyboardLeftGUI, symbol: 0xffeb)
            rig.view.onInput?(.button(.zero, 1, true)) // a press dismisses the toolbar…
            #expect(!toolbar.isVisible && !toolbar.prefersPointerLock) // …and the drag keeps the pointer
            rig.view.onToolbarToggle?() // toolbar shown while that button is held
            #expect(toolbar.isVisible && !toolbar.prefersPointerLock)
            rig.view.cancelPointer() // lock released: the held button is released, Command survives
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.pointerMasks(from: rig.base) == [1, 0] })
            #expect(await rig.peer.keyEvents(from: rig.base) == [.init(key: 0xffeb, down: true)])
            rig.view.keyUp(.keyboardLeftGUI)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: rig.base).count == 2
            })
            #expect(await rig.peer.pointerMasks(from: rig.base) == [1, 0])
            #expect(await rig.peer.keyEvents(from: rig.base)
                == [.init(key: 0xffeb, down: true), .init(key: 0xffeb, down: false)])
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// Shift held while a touch moves the pointer, Trackpad or Direct: the end
    /// of the touch releases only what the touch held (a Direct drag still
    /// releases its button), so the next click reaches the Mac while Shift is
    /// still down there (a range selection), and the physical key-up is the
    /// only Shift release.
    @MainActor @Test(arguments: [true, false])
    func shiftStaysDownOnTheMacAcrossATouchAndTheNextClick(_ trackpad: Bool) async throws {
        try await withController { rig in
            let controllerInput = rig.view.onInput
            let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 200)], view: rig.view)
            rig.view.onInput = { [weak hand] input in hand?.inputs.append(input); controllerInput?(input) }
            /// Presses released on the wire so far: every change from a held button to none.
            @Sendable func releases(_ masks: [UInt8]) -> Int { zip(masks, masks.dropFirst()).filter { $0.0 != 0 && $0.1 == 0 }.count }
            let shiftDown: [FakeControlPeer.KeyEvent] = [.init(key: 0xffe1, down: true)]
            rig.view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
            hand.land(0)
            hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
            hand.clock.now += DesktopView.secondFingerWindow
            for _ in 0..<2 { hand.move(0, by: CGPoint(x: 6, y: 4)) }
            hand.lift(0)
            hand.report(.ended)
            hand.land(0)
            TapSample().send(to: rig.view, "tapped:")
            hand.lift(0)
            await rig.controller.inputTask?.value
            let expected = trackpad ? 1 : 2                       // the click, plus a Direct drag's own button
            try #require(await eventually(.seconds(1)) {
                let masks = await rig.peer.pointerMasks(from: rig.base)
                return masks.last == 0 && releases(masks) == expected
            })
            #expect(await rig.peer.keyEvents(from: rig.base) == shiftDown)
            rig.view.keyUp(.keyboardLeftShift)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: rig.base).count == 2 })
            #expect(await rig.peer.keyEvents(from: rig.base) == shiftDown + [.init(key: 0xffe1, down: false)])
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// Typing after a touch stroke with Shift held reaches the Mac inside the
    /// held Shift: Shift-down, A-down, A-up, Shift-up, in that order.
    @MainActor @Test func typingAfterAStrokeStaysInsideTheHeldShift() async throws {
        try await withController { rig in
            let controllerInput = rig.view.onInput
            let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 200)], view: rig.view)
            rig.view.onInput = { [weak hand] input in hand?.inputs.append(input); controllerInput?(input) }
            rig.view.keyDown(.keyboardLeftShift, symbol: 0xffe1)
            hand.land(0)
            hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
            hand.clock.now += DesktopView.secondFingerWindow
            for _ in 0..<2 { hand.move(0, by: CGPoint(x: 6, y: 4)) }
            hand.lift(0)
            hand.report(.ended)
            rig.view.keyDown(.keyboardA, symbol: 0x41)
            rig.view.keyUp(.keyboardA)
            rig.view.keyUp(.keyboardLeftShift)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.keyEvents(from: rig.base).count == 4 })
            #expect(await rig.peer.keyEvents(from: rig.base) == [
                .init(key: 0xffe1, down: true), .init(key: 0x41, down: true),
                .init(key: 0x41, down: false), .init(key: 0xffe1, down: false),
            ])
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// A timed touch Trackpad stroke on the controller's view: `sample` moves
    /// the pointer finger by `dx` view points over `interval` seconds.
    @MainActor private func timedStroke(_ rig: ControllerRig) -> (Hand, (CGFloat, TimeInterval, UIGestureRecognizer.State) -> Void) {
        let controllerInput = rig.view.onInput
        let hand = Hand(trackpad: true, [CGPoint(x: 300, y: 200)], view: rig.view)
        rig.view.onInput = { [weak hand] input in hand?.inputs.append(input); controllerInput?(input) }
        let finger = hand.land(0)
        finger.touchTimestamp = hand.clock.now
        return (hand, { dx, interval, state in
            hand.clock.now += interval
            finger.touchTimestamp = hand.clock.now
            hand.fingers.points[0].x += dx
            hand.report(state)
        })
    }

    /// Quick Trackpad strokes reach the controller already scaled in view space,
    /// at local zoom 1 and 2. The single cursor is both drawn and sent, so the
    /// Mac receives exactly the drawn position. A stroke far past the edge of the
    /// visible desktop stops there, and the next movement leaves the edge at once.
    @MainActor @Test(arguments: [CGFloat(1), CGFloat(2)])
    func quickStrokesMoveTheSharedCursorFartherAndStopAtTheEdge(_ zoom: CGFloat) async throws {
        try await withController { rig in
            let renderer = try #require(rig.controller.renderer)
            renderer.changeZoom(by: zoom)
            let transform = try #require(renderer.viewportTransform)
            #expect(transform.zoom == zoom)
            let (hand, sample) = timedStroke(rig)
            let frame: TimeInterval = 1.0 / 120, quick = 20 * PointerAcceleration.maximumGain
            rig.view.onInput?(.absolute(transform.viewPoint(fromDesktop: CGPoint(x: 582, y: 300))))
            let start = transform.viewPoint(fromDesktop: try #require(renderer.cursorPoint))
            sample(12, 0.05, .began)
            for _ in 0..<3 { sample(20, frame, .changed) }
            let cursor = try #require(renderer.cursorPoint)
            #expect(abs(transform.viewPoint(fromDesktop: cursor).x - (start.x + 3 * quick)) < 1e-6)
            #expect(abs(transform.viewPoint(fromDesktop: cursor).y - start.y) < 1e-6)
            await rig.controller.inputTask?.value
            let sent = FakeControlPeer.geometry.wirePoint(fromDesktop: cursor)
            try #require(await eventually(.seconds(1)) {
                await rig.peer.pointerPositions(from: rig.base).last == .init(x: sent.x, y: sent.y)
            })
            for _ in 0..<15 { sample(-20, frame, .changed) }
            let edge = transform.desktopRect.intersection(transform.viewport).minX
            #expect(abs(transform.viewPoint(fromDesktop: try #require(renderer.cursorPoint)).x - edge) < 1e-6)
            sample(20, frame, .changed)
            let away = try #require(renderer.cursorPoint)
            #expect(abs(transform.viewPoint(fromDesktop: away).x - (edge + quick)) < 1e-6)
            hand.lift(0)
            hand.report(.ended)
            await rig.controller.inputTask?.value
            let last = FakeControlPeer.geometry.wirePoint(fromDesktop: away)
            try #require(await eventually(.seconds(1)) {
                await rig.peer.pointerPositions(from: rig.base).last == .init(x: last.x, y: last.y)
            })
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// In More Space the same quick stroke covers the same view distance, and
    /// so twice as many remote points: the gain does not depend on the display
    /// profile. The fake host's input geometry stays the Retina one, so only
    /// the local cursor is compared here.
    @MainActor @Test func theGainIsIndependentOfTheDisplayProfile() async throws {
        try await withController { rig in
            let renderer = try #require(rig.controller.renderer)
            let moreSpace = DesktopGeometry(logical: CGRect(x: 0, y: 0, width: 2328, height: 1200),
                                            backing: CGRect(x: 0, y: 0, width: 2328, height: 1200))
            let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 2328, canvasHeight: 1200,
                                      pictureWidth: 2336, pictureHeight: 304, cropTop: 0, visibleHeight: 304, geometry: moreSpace)
            renderer.shown = DesktopSnapshot(updateSequence: 2, rtpTimestamp: 2, generation: 77, layout: layout,
                                             stripes: [nil, nil, nil, nil], changedStripes: [], newestSubmitNanos: 0)
            let transform = try #require(renderer.viewportTransform)
            #expect(transform.geometry == moreSpace)
            let (_, sample) = timedStroke(rig)
            rig.view.onInput?(.absolute(CGPoint(x: 582, y: 300)))
            let start = try #require(renderer.cursorPoint)
            sample(12, 0.05, .began)
            for _ in 0..<3 { sample(20, 1.0 / 120, .changed) }
            let cursor = try #require(renderer.cursorPoint)
            let travelled = 3 * 20 * PointerAcceleration.maximumGain
            #expect(abs(transform.viewPoint(fromDesktop: cursor).x - (582 + travelled)) < 1e-6)
            #expect(abs((cursor.x - start.x) - 2 * travelled) < 1e-6)
        }
    }

    /// The tracking speed chosen for this Mac, or for every Mac when this one
    /// has none, scales relative pointer movement, and nothing else: Normal and
    /// no choice at all move the pointer exactly as far as before, and a
    /// position given by the system's own pointer is never scaled.
    @MainActor @Test(arguments: [TrackingPreference.Speed?.none, .slow, .normal, .fast])
    func theTrackingSpeedScalesRelativeMovementOnly(_ speed: TrackingPreference.Speed?) async throws {
        let choice = ProfilePreferences(tracking: speed.map { TrackingPreference(speed: $0) })
        // Chosen for this Mac, and chosen for every Mac with none for this one.
        for (own, everyMac) in [(choice, ProfilePreferences()), (ProfilePreferences(), choice)] {
            let binding = ProfileBinding(profileID: UUID(), preferences: own, defaults: everyMac,
                                         save: { _ in }, recordSuccessfulConnection: {}, isSaved: false)
            try await withController(profile: binding) { rig in
                let renderer = try #require(rig.controller.renderer)
                let transform = try #require(renderer.viewportTransform)
                let start = CGPoint(x: 400, y: 300)
                rig.view.onInput?(.absolute(start))
                let placed = try #require(renderer.cursorPoint)
                #expect(abs(transform.viewPoint(fromDesktop: placed).x - start.x) < 1e-6)        // absolute: as given
                rig.view.onInput?(.relative(CGPoint(x: 40, y: -20)))
                let moved = transform.viewPoint(fromDesktop: try #require(renderer.cursorPoint))
                let gain = speed?.gain ?? 1
                #expect(abs(moved.x - (start.x + 40 * gain)) < 1e-6 && abs(moved.y - (start.y - 20 * gain)) < 1e-6)
                rig.view.onInput?(.absolute(start))                                              // and again after it
                #expect(abs(transform.viewPoint(fromDesktop: try #require(renderer.cursorPoint)).x - start.x) < 1e-6)
            }
        }
    }

    /// The controller moves the cursor after every input. Input that leaves the
    /// cursor where it is (keys, scroll steps and their end, momentum) requests
    /// no redraw; a real move still requests one, with no new desktop.
    @MainActor @Test func inputThatLeavesTheCursorInPlaceRequestsNoRedraw() async throws {
        try await withController { rig in
            let renderer = try #require(rig.controller.renderer)
            rig.view.onInput?(.absolute(CGPoint(x: 582, y: 300)))
            renderer.needsRedraw = false
            let unmoved: [ViewInput] = [.key(0x61, true), .key(0x61, false),
                                        .wheel(CGPoint(x: 0, y: 3), .began, true), .wheel(CGPoint(x: 0, y: 2), .changed, true),
                                        .wheel(.zero, .ended, true), .wheel(CGPoint(x: 0, y: 1), .momentum, true),
                                        .wheel(.zero, .momentumEnded, true)]
            for input in unmoved {
                rig.view.onInput?(input)
                #expect(!renderer.needsRedraw)
            }
            rig.view.onInput?(.absolute(CGPoint(x: 600, y: 310)))
            #expect(renderer.needsRedraw)
        }
    }

    /// Clicks dismiss the toolbar and are still delivered, balanced; motion and
    /// modifiers do not dismiss it.
    @MainActor @Test func intentionalRemoteInputDismissesTheToolbarAndIsDelivered() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            rig.view.onInput?(.absolute(CGPoint(x: 582, y: 300)))
            #expect(toolbar.isVisible)
            rig.view.onInput?(.click(CGPoint(x: 582, y: 300), 1, false))
            #expect(!toolbar.isVisible)
            rig.view.onToolbarToggle?()
            rig.view.onInput?(.key(0xffe3, true)); rig.view.onInput?(.key(0xffe3, false))
            #expect(toolbar.isVisible)
            rig.view.onInput?(.click(CGPoint(x: 600, y: 310), 4, false))
            #expect(!toolbar.isVisible)
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) { await rig.peer.pointerMasks(from: rig.base).count == 5 })
            let masks = await rig.peer.pointerMasks(from: rig.base)
            #expect(masks == [0, 1, 0, 2, 0]) // move, left click, right click (Apple wire mask: right = 2)
            #expect(await rig.peer.keyEvents(from: rig.base) == [.init(key: 0xffe3, down: true), .init(key: 0xffe3, down: false)])
        }
    }

    /// Showing, hiding and automatically dismissing the toolbar changes no
    /// renderer, layer, viewport, zoom, mapping, display request or session.
    @MainActor @Test func toolbarVisibilityLeavesRenderingAndSessionUntouched() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar) { rig in
            let renderer = try #require(rig.controller.renderer)
            let layer = rig.view.metalLayer
            let focal = CGPoint(x: 900, y: 350), pinch = PinchSample()
            pinch.send(to: rig.view, .began, at: focal)
            pinch.send(to: rig.view, .changed, scale: 1.6, at: focal)
            pinch.send(to: rig.view, .ended, at: .zero)
            let transform = try #require(renderer.viewportTransform)
            let mapped = try #require(transform.desktopPoint(fromView: focal))
            let zoom = renderer.zoom, pan = renderer.pan, pixels = renderer.viewportPixels
            let scale = renderer.displayScale, drawable = layer.drawableSize, profile = rig.controller.profile
            let base = await rig.peer.received.count
            for _ in 0..<6 { rig.view.onToolbarToggle?() }
            toolbar.controlUsed(); toolbar.setMenuOpen(true); toolbar.setMenuOpen(false)
            for entry in timers.live { timers.fire(entry) } // automatic dismissal
            #expect(!toolbar.isVisible)
            #expect(rig.controller.renderer === renderer && rig.view.metalLayer === layer && layer.drawableSize == drawable)
            #expect(renderer.viewportTransform == transform && renderer.zoom == zoom && renderer.pan == pan)
            #expect(renderer.viewportPixels == pixels && renderer.displayScale == scale)
            #expect(renderer.viewportTransform?.desktopPoint(fromView: focal) == mapped)
            #expect(rig.controller.profile == profile && rig.controller.mailbox.isCurrent(generation: 77))
            rig.view.insertText("z")
            await rig.controller.inputTask?.value
            try #require(await eventually(.seconds(1)) {
                await rig.peer.keyEvents(from: base).last == .init(key: 122, down: false)
            })
            let kinds = await rig.peer.kinds(from: base)
            #expect(!kinds.contains(0x1d) && !kinds.contains(0x1c)) // no display request or media offer
            #expect(await rig.peer.pointerMasks(from: base).isEmpty)
            #expect(rig.controller.session === rig.session && rig.controller.phase == .streaming)
        }
    }

    /// Connects the real session to the fake host; with `streaming` it is taken
    /// through negotiation and a presented desktop, i.e. input is enabled.
    private func connect(stall: FakeControlPeer.Stall = .none, streaming: Bool = true) async throws -> Rig {
        try? HostKeyPinStore.forget(host: Self.pinHost)
        let host = try FakeHost(behavior: .valid)
        let peer = FakeControlPeer(stall: stall)
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await host.start()
        let gate = SendGate()
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        await channel.gateSends { await gate.pass() }
        let phases = Recorder<SessionPhase>(), epochs = Recorder<UInt64>()
        let mailbox = DesktopUpdateMailbox()
        let evidence = EvidenceLog()
        // The channel is injected; the configured endpoint names the saved identity (its pin entry).
        let config = SessionConfiguration(host: Self.pinHost, port: ConnectionEndpoint.defaultPort, username: "tester",
                                          logicalWidth: FakeControlPeer.logical.width,
                                          logicalHeight: FakeControlPeer.logical.height,
                                          hardwareModel: "test", osBuild: "test", osVersion: (27, 2, 1))
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: mailbox, evidence: evidence)
        let session = HPSSSession(
            config: config, password: SecretBytes("correct horse"), pipeline: pipeline,
            evidence: evidence, channel: channel,
            onPhase: { phase, _, _ in phases.add(phase) })
        await session.bindInput(epoch: { epoch, ready in if ready { epochs.add(epoch) } }, cursor: { _, _ in })
        let run = Task { await session.run() }
        var rig = Rig(host: host, peer: peer, session: session, gate: gate, phases: phases, epochs: epochs,
                      mailbox: mailbox, evidence: evidence, pipeline: pipeline, run: run)
        guard streaming else { return rig }
        #expect(await eventually { phases.all.contains(.awaitingRandomAccess) || phases.all.contains(.failed) })
        try #require(!phases.all.contains(.failed), "negotiation failed: \(phases.all)")
        // Stand in for the renderer: a complete desktop of the current offer was presented.
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 2328, canvasHeight: 1200,
                                  pictureWidth: 2336, pictureHeight: 304, cropTop: 0, visibleHeight: 304)
        #expect(await eventually {
            mailbox.reset(generation: 77, layout: layout)
            await session.markPresented(DesktopPresentation(generation: 77, offerID: 1, geometry: FakeControlPeer.geometry,
                                                            nanos: DispatchTime.now().uptimeNanoseconds))
            return phases.all.contains(.streaming)
        })
        // Offer, its update request and the layout rearm have all reached the host; nothing else is pending.
        #expect(await eventually {
            let kinds = await peer.kinds(from: 0)
            return kinds.contains(0x09) && kinds.contains(0x1C)
        })
        rig.base = await peer.received.count
        return rig
    }

    /// A press whose send is still in flight when a resize starts: the release
    /// record is sent after it and before the display request.
    @Test func resizeReleasesAnInFlightPressBeforeTheDisplayRequest() async throws {
        let rig = try await connect()
        let session = rig.session, peer = rig.peer, gate = rig.gate, base = rig.base, epoch = rig.epoch, point = point
        gate.close()
        let press = Task { await session.dispatchInput(.buttons(point, 1), epoch: epoch) }
        #expect(await eventually { gate.waiting == 1 })                          // sealed, not yet on the wire
        let resize = Task { [moreSpace] in await session.requestResize(moreSpace) }
        #expect(await eventually { await session.pendingWrites == 1 })           // the release barrier waits behind it
        gate.open()
        #expect(await eventually { await peer.kinds(from: base).contains(0x1D) })
        let kinds = await peer.kinds(from: base), masks = await peer.pointerMasks(from: base)
        #expect(kinds == [0x10, 0x10, 0x1D])
        #expect(masks == [1, 0])
        await press.value; await resize.value
        #expect(rig.phases.all.contains(.resizing))
        await rig.finish()
    }

    /// A resize runs to its first coherent presentation in every build; its
    /// request is timed only where measurement is compiled in. The in-flight
    /// slot is released, so a later request is still sent.
    @Test func completedResizeIsTimedOnlyInInstrumentedBuilds() async throws {
        let rig = try await connect()
        let session = rig.session, peer = rig.peer, base = rig.base, mailbox = rig.mailbox, evidence = rig.evidence
        await session.requestResize(moreSpace)
        #expect(await eventually { await peer.kinds(from: base).contains(0x1D) })
        #expect(await session.phase == .resizing)
        try await peer.sendMediaInit()                                           // the host renegotiates media
        #expect(await eventually { await session.phase == .awaitingRandomAccess })
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 2328, canvasHeight: 1200,
                                  pictureWidth: 2336, pictureHeight: 304, cropTop: 0, visibleHeight: 304)
        #expect(await eventually {
            mailbox.reset(generation: 78, layout: layout)
            await session.markPresented(DesktopPresentation(generation: 78, offerID: 2, geometry: FakeControlPeer.geometry,
                                                            nanos: DispatchTime.now().uptimeNanoseconds))
            return await session.phase == .streaming
        })
        let request = try #require(evidence.value("resize.request.1"))
        let sent = request.split(separator: " ").last.flatMap { UInt64($0) }
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        #expect(sent.map { $0 > 0 } == true)
        #expect(evidence.value("resize.result.1")?.contains("first coherent presentation") == true)
        #expect(evidence.value("resize.timesMs") != nil)
        #else
        #expect(sent == 0)
        #expect(evidence.value("resize.result.1") == nil)
        #expect(evidence.value("resize.timesMs") == nil)
        #endif
        await session.requestResize(DisplayRequest(viewportPixels: CGSize(width: 2328, height: 1200), profile: .retina))
        #expect(await eventually { await peer.kinds(from: base).filter { $0 == 0x1D }.count == 2 })
        #expect(evidence.value("resize.request.2") != nil)
        await rig.finish()
    }

    /// Covers actual insertText overflow, partial occupancy, dispatched versus
    /// queued presses, subsequent right-tap mask isolation, empty release and the notice lifecycle.
    @MainActor @Test func controllerOverflowReleasesPressesAndNotifies() async throws {
        // Deterministic source-level insertion, not physical UIKit delivery.
        for count in [128, 129, 256, 257] {
            try await withController { rig in
                rig.view.insertText(String(repeating: "x", count: count))
                #expect(rig.controller.inputReady == (count <= 256))
                #expect(rig.controller.inputOverflowNotice == (count <= 256 ? nil : .recovering))
                await rig.controller.inputTask?.value
                #expect(rig.controller.inputReady)
                #expect(rig.controller.session === rig.session)
                #expect(rig.controller.phase == .streaming)
                #expect(rig.controller.mailbox.isCurrent(generation: 77))
                #expect(rig.controller.evidence?.value("session.teardown") == nil)
                rig.view.insertText("z\n")
                await rig.controller.inputTask?.value
                try #require(await eventually(.seconds(1)) {
                    await rig.peer.keyEvents(from: rig.base).last == .init(key: 0xff0d, down: false)
                })
                let keys = await rig.peer.keyEvents(from: rig.base)
                let expected: [FakeControlPeer.KeyEvent] = (0..<(count <= 256 ? count : 0)).flatMap { _ in
                    [.init(key: 120, down: true), .init(key: 120, down: false)]
                } + [.init(key: 122, down: true), .init(key: 122, down: false),
                     .init(key: 0xff0d, down: true), .init(key: 0xff0d, down: false)]
                #expect(keys == expected)
                #expect(rig.controller.inputOverflowNotice == nil)
                #expect(rig.host.proofs.all == [true])
            }
        }
        for held in ["dispatched", "queued", "empty"] {
            try await withController { rig in
                let controller = rig.controller, view = rig.view, peer = rig.peer
                let epoch = controller.inputEpoch

                // Ordinary input still keeps key pairs and coalesces adjacent moves only.
                view.onInput?(.relative(CGPoint(x: 1, y: 0)))
                view.onInput?(.relative(CGPoint(x: 2, y: 0)))
                view.insertText("d")
                view.onInput?(.relative(CGPoint(x: 3, y: 0)))
                view.onInput?(.relative(CGPoint(x: 4, y: 0)))
                await controller.inputTask?.value
                try #require(await eventually(.seconds(1)) { await peer.pointerMasks(from: rig.base).count == 2 })
                #expect(await peer.kinds(from: rig.base).filter { [UInt8(4), 0x10].contains($0) } == [0x10, 4, 4, 0x10])
                let base = await peer.received.count

                if held == "dispatched" { view.onInput?(.button(.zero, 1, true)) }
                if held != "queued" {
                    view.onInput?(.key(97, true))
                    await controller.inputTask?.value
                    try #require(await eventually(.seconds(1)) {
                        await peer.keyEvents(from: base).contains(.init(key: 97, down: true))
                    })
                }
                rig.gate.close()
                if held == "empty" { view.onInput?(.key(97, false)) }
                else { view.onInput?(.relative(CGPoint(x: 1, y: 0))) }
                try #require(await eventually(.seconds(1)) { rig.gate.waiting == 1 })
                if held == "queued" {
                    view.onInput?(.button(.zero, 1, true))
                    view.onInput?(.key(97, true))
                }
                // The two queued presses lower the boundary to 256 scalars.
                view.insertText(String(repeating: "x", count: held == "queued" ? 256 : 257))
                view.insertText("tail") // the rest of the synchronous producer remains rejected
                controller.escape()
                #expect(!controller.inputReady)
                #expect(controller.inputOverflowNotice == .recovering)
                #expect(controller.inputOverflowNotice?.message.contains("discarded") == true)
                #expect(controller.session === rig.session)
                #expect(controller.phase == .streaming)
                #expect(controller.mailbox.isCurrent(generation: 77))
                #expect(controller.evidence?.value("session.teardown") == nil)
                #expect(await rig.session.pendingWrites == 0) // recovery must wait for the popped dispatch
                rig.gate.open()
                await controller.inputTask?.value
                #expect(controller.inputReady)
                #expect(controller.inputEpoch == epoch)
                #expect(controller.inputOverflowNotice == .recovered)
                view.onInput?(.click(.zero, 4, true)) // right tap must not restore a stale left mask
                view.insertText("z")
                await controller.inputTask?.value
                #expect(controller.inputOverflowNotice == nil)
                try #require(await eventually(.seconds(1)) {
                    await peer.keyEvents(from: base).contains(.init(key: 122, down: false))
                })
                let masks = await peer.pointerMasks(from: base), keys = await peer.keyEvents(from: base)
                #expect(masks.suffix(2) == [2, 0]) // Apple's right-button bit is 2
                #expect(keys.filter { $0.key == 97 } == (held == "queued" ? [] : [.init(key: 97, down: true), .init(key: 97, down: false)]))
                #expect(!keys.contains { [UInt32(120), 116, 105, 108, 0xff1b].contains($0.key) })
                if held == "dispatched" { #expect(masks == [1, 1, 0, 2, 0]) }
                if held == "queued" { #expect(masks == [0, 2, 0]) }
                if held == "empty" { #expect(masks == [2, 0]) }
                #expect(await peer.failure == nil) // empty barriers preserved CBC sequence

                // A subsequent overflow is a new owned operation, not a stuck gate.
                for _ in 0..<257 { controller.escape() }
                #expect(controller.inputOverflowNotice == .recovering)
                await controller.inputTask?.value
                #expect(controller.inputReady && controller.inputOverflowNotice == .recovered)
                view.cancelInput()
                await controller.inputTask?.value
                #expect(controller.inputOverflowNotice == .recovered)
                view.insertText("r")
                await controller.inputTask?.value
                #expect(await eventually(.seconds(1)) {
                    await peer.keyEvents(from: base).contains(.init(key: 114, down: false))
                })
                #expect(controller.inputOverflowNotice == nil)
                #expect(controller.phase == .streaming && controller.mailbox.isCurrent(generation: 77))
                #expect(rig.host.proofs.all == [true])
            }
        }
    }

    /// Real epoch transitions and terminal paths while the recovery's own release
    /// is parked. No negative wait approaches the fake host's media-loss watchdog.
    @MainActor @Test func controllerRecoveryCannotReviveObsoleteInput() async throws {
        for action in ["layout", "resize", "stop", "stopFull", "disconnect", "integrity"] {
            try await withController { rig in
                let controller = rig.controller, session = rig.session, peer = rig.peer
                let epoch = controller.inputEpoch
                rig.view.onInput?(.button(.zero, 1, true))
                rig.view.onInput?(.key(97, true))
                await controller.inputTask?.value
                try #require(await eventually(.seconds(1)) {
                    await peer.keyEvents(from: rig.base).contains(.init(key: 97, down: true))
                })
                rig.gate.close()
                for _ in 0..<(action == "stopFull" ? 256 : 257) { controller.escape() }
                let drain = controller.inputTask
                if action == "stopFull" {
                    #expect(controller.inputReady)
                    controller.stop() // cancelInput re-enters with a full queue
                } else {
                    #expect(!controller.inputReady && controller.inputOverflowNotice == .recovering)
                }
                try #require(await eventually(.seconds(1)) { rig.gate.waiting == 1 })
                var transition: Task<Void, Never>?
                switch action {
                case "layout":
                    try await peer.sendUnchangedLayout()
                    #expect(await eventually(.seconds(1)) { await controller.inputEpoch > epoch })
                case "resize":
                    transition = Task { [moreSpace] in await session.requestResize(moreSpace) }
                    #expect(await eventually(.seconds(1)) { await controller.inputEpoch > epoch })
                case "stop": controller.stop()
                case "disconnect": transition = Task { await session.disconnect() }
                case "integrity":
                    try await peer.sendCorruptRecord()
                    #expect(await eventually(.seconds(1)) { await controller.phase == .failed })
                default: break
                }
                #expect(!controller.inputReady)
                if action != "integrity", action != "stopFull" {
                    #expect(await eventually(.seconds(1)) { await session.pendingWrites >= 1 })
                }
                rig.gate.open()
                await drain?.value
                await transition?.value
                if action == "layout" {
                    try #require(await eventually(.seconds(1)) { await controller.inputReady })
                    #expect(controller.inputEpoch > epoch)
                    #expect(controller.inputOverflowNotice == .recovered)
                    // Stale session-actor input and recovery are ineligible too.
                    await session.dispatchInput(.key(115, true), epoch: epoch)
                    #expect(await session.releaseInputForOverflow(epoch: epoch) == false)
                    rig.view.insertText("n")
                    await controller.inputTask?.value
                    try #require(await eventually(.seconds(1)) {
                        await peer.keyEvents(from: rig.base).contains(.init(key: 110, down: false))
                    })
                    #expect(await peer.keyEvents(from: rig.base).contains { $0.key == 115 || $0.key == 0xff1b } == false)
                    #expect(controller.inputOverflowNotice == nil)
                    #expect(controller.phase == .streaming)
                } else {
                    #expect(!controller.inputReady)
                    rig.view.insertText("n")
                    controller.escape()
                    await controller.inputTask?.value
                    if action == "resize" {
                        #expect(await session.phase == .resizing)
                        #expect(await eventually(.seconds(1)) { await peer.kinds(from: rig.base).contains(0x1D) })
                    } else {
                        #expect(await eventually(.seconds(1)) { await peer.closed })
                        #expect(controller.inputOverflowNotice == nil)
                    }
                    let keys = await peer.keyEvents(from: rig.base)
                    #expect(!keys.contains { $0.key == 110 || $0.key == 0xff1b })
                    if action == "integrity" {
                        #expect(await peer.pointerMasks(from: rig.base) == [1])
                        #expect(keys == [.init(key: 97, down: true)]) // no unsafe release after failed control
                    } else {
                        #expect(await peer.pointerMasks(from: rig.base) == [1, 0])
                        #expect(keys == [.init(key: 97, down: true), .init(key: 97, down: false)])
                    }
                }
            }
        }
    }

    /// At session level: a button is down on the wire; its "up" is still
    /// queued when a resize invalidates the epoch. The obsolete "up" is dropped
    /// and the mandatory barrier must release the dispatched press.
    @Test func obsoleteQueuedUpStillReleasesTheDispatchedPress() async throws {
        let rig = try await connect()
        let session = rig.session, peer = rig.peer, gate = rig.gate, base = rig.base, epoch = rig.epoch, point = point
        await session.dispatchInput(.buttons(point, 1), epoch: epoch)            // down: sent
        #expect(await eventually { await peer.pointerMasks(from: base) == [1] })
        gate.close()
        let move = Task { await session.dispatchInput(.move(CGPoint(x: 310, y: 200)), epoch: epoch) }
        #expect(await eventually { gate.waiting == 1 })                          // a drag move in flight
        let up = Task { await session.dispatchInput(.buttons(point, 0), epoch: epoch) }
        #expect(await eventually { await session.pendingWrites == 1 })           // the up is queued behind it
        let resize = Task { [moreSpace] in await session.requestResize(moreSpace) }
        #expect(await eventually { await session.pendingWrites == 2 })           // epoch closed; barrier queued
        gate.open()
        #expect(await eventually { await peer.kinds(from: base).contains(0x1D) })
        // down, in-flight move (button still held), the barrier's release — the queued up produced no record.
        let kinds = await peer.kinds(from: base), masks = await peer.pointerMasks(from: base)
        #expect(masks == [1, 1, 0])
        #expect(kinds == [0x10, 0x10, 0x10, 0x1D])
        await move.value; await up.value; await resize.value
        await rig.finish()
        let failure = await peer.failure
        #expect(failure == nil)                                                  // every record opened in sequence
    }

    /// Nothing is pressed: the barrier sends no record and does not advance the
    /// record sequence (the host opens the next record with the expected number).
    @Test func emptyBarrierSendsNothingAndKeepsTheSequence() async throws {
        let rig = try await connect()
        let base = rig.base, peer = rig.peer
        await rig.session.requestResize(moreSpace)
        #expect(await eventually { await peer.kinds(from: base).contains(0x1D) })
        let afterResize = await peer.kinds(from: base)
        #expect(afterResize == [0x1D])
        await rig.finish()                                                       // normal teardown: another empty barrier
        #expect(await eventually { await peer.closed })
        let atClose = await peer.kinds(from: base), failure = await peer.failure
        #expect(atClose == [0x1D])
        #expect(failure == nil)
    }

    enum Ending: Sendable { case closed, mediaLost }

    /// A resize waits for its input release to be sent when the session ends,
    /// closed or because its media was lost; the release then completes. A
    /// session that is ending only ends: it reports no resize.
    @Test(arguments: [Ending.closed, .mediaLost])
    func aResizeResumingAfterTheSessionEndedReportsNoProgress(_ ending: Ending) async throws {
        let rig = try await connect()
        let session = rig.session, peer = rig.peer, gate = rig.gate, base = rig.base, pipeline = rig.pipeline
        await session.dispatchInput(.buttons(point, 1), epoch: rig.epoch)       // a press the resize has to release
        #expect(await eventually { await peer.pointerMasks(from: base) == [1] })
        gate.close()
        let resize = Task { [moreSpace] in await session.requestResize(moreSpace) }
        #expect(await eventually { gate.waiting == 1 })                         // the release is in flight
        let close: Task<Void, Never>?
        switch ending {
        case .closed:
            close = Task { await session.disconnect() }
        case .mediaLost:
            close = nil
            pipeline.queue.async { pipeline.onFailure?("no media (test)") }
        }
        let ended: SessionPhase = ending == .closed ? .disconnecting : .failed
        #expect(await eventually { rig.phases.all.contains(ended) })
        #expect(!rig.phases.all.contains(.resizing))
        gate.open()
        await resize.value; await close?.value; await rig.run.value
        #expect(await eventually { await peer.closed })
        #expect(!rig.phases.all.contains(.resizing))
        #expect(rig.phases.all.last == (ending == .closed ? .idle : .failed))
        await rig.finish()
    }

    /// The control channel fails while normal teardown is waiting for its
    /// release barrier: no release record may follow the failure.
    @Test func failureDuringTeardownSendsNoRelease() async throws {
        let rig = try await connect()
        let session = rig.session, peer = rig.peer, gate = rig.gate, base = rig.base, epoch = rig.epoch, point = point
        await session.dispatchInput(.buttons(point, 1), epoch: epoch)            // a press the host knows about
        #expect(await eventually { await peer.pointerMasks(from: base) == [1] })
        gate.close()
        let move = Task { await session.dispatchInput(.move(CGPoint(x: 310, y: 200)), epoch: epoch) }
        #expect(await eventually { gate.waiting == 1 })
        let disconnect = Task { await session.disconnect() }
        #expect(await eventually { await session.pendingWrites == 1 })           // teardown waits for its barrier
        try await peer.sendCorruptRecord()                                       // integrity failure on the client
        #expect(await eventually { rig.phases.all.contains(.failed) })
        gate.open()
        await move.value; await disconnect.value; await rig.run.value
        #expect(await eventually { await peer.closed })
        let masks = await peer.pointerMasks(from: base), pending = await session.pendingWrites
        #expect(masks == [1])                                                    // no move, no release after the failure
        #expect(pending == 0)
        rig.host.stop()
        try? HostKeyPinStore.forget(host: Self.pinHost)
    }

    /// Disconnecting while negotiation waits for the host ends promptly and
    /// cleanly: no failure state, the connection is closed, `run` returns.
    @Test(arguments: [FakeControlPeer.Stall.beforeRekey, .beforeMediaInit])
    func disconnectDuringNegotiationEndsCleanly(_ stall: FakeControlPeer.Stall) async throws {
        let rig = try await connect(stall: stall, streaming: false)
        let waitingIn: SessionPhase = stall == .beforeRekey ? .virtualDisplayReady : .awaitingMediaInit
        #expect(await eventually { rig.phases.all.contains(waitingIn) })
        let started = ContinuousClock.now
        await rig.session.disconnect()
        await rig.run.value
        #expect(ContinuousClock.now - started < .seconds(2))
        #expect(rig.phases.all.last == .idle && !rig.phases.all.contains(.failed))
        #expect(!rig.phases.all.contains(.mediaNegotiating))
        #expect(await eventually { await rig.peer.closed })
        rig.host.stop()
        try? HostKeyPinStore.forget(host: Self.pinHost)
    }

    /// The host moves media to other ports while the session closes. The
    /// negotiation waits for the old transport's stop on the media queue;
    /// teardown begins meanwhile and stops what it owns. When the negotiation
    /// resumes it publishes, binds and installs nothing: the stale transport
    /// never takes the fixed ports or the pipeline's callbacks.
    @Test func aMediaRenegotiationOverlappingTeardownStartsNothing() async throws {
        let rig = try await connect()
        let cleared = Recorder<Int>()
        await rig.session.bindInput(epoch: { _, _ in }, cursor: { image, visible in if image == nil && !visible { cleared.add(1) } })
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            rig.pipeline.queue.async { c.resume(); release.wait() }             // the media queue is held
        }
        try await rig.peer.sendMediaInit(audio: 59_010, video: 59_011)
        // Entering this phase and queuing the old transport's stop happen in one actor turn.
        #expect(await eventually { rig.phases.all.contains(.hostReconfiguring) })
        let disconnect = Task { await rig.session.disconnect() }
        // Teardown clears the cursor, then captures and queues its own stop, in one actor turn.
        #expect(await eventually { !cleared.all.isEmpty })
        release.signal()
        await disconnect.value
        await rig.run.value
        let callbacksLeft = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            rig.pipeline.queue.async { c.resume(returning: rig.pipeline.onFailure != nil || rig.pipeline.onRecoveryNeeded != nil) }
        }
        #expect(!callbacksLeft)
        let phases = rig.phases.all
        let reconfiguring = try #require(phases.lastIndex(of: .hostReconfiguring))
        #expect(!phases[reconfiguring...].contains(.mediaNegotiating) && phases.last == .idle && !phases.contains(.failed))
        #expect(rig.evidence.value("media.message.1")?.contains("59010") == true)
        rig.host.stop()
        try? HostKeyPinStore.forget(host: Self.pinHost)
    }

    // MARK: Mac audio and the session lifetime

    private static let audioPacket = AudioPacket(sequence: 1, timestamp: 0, ssrc: 1, payload: Data([0, 0, 0, 0]),
                                                 arrival: 0, mediaGeneration: 1)

    /// A Mac whose audio the person turned on (it is off unless chosen); not
    /// a saved Mac, so nothing else about its session differs.
    @MainActor private static var audioOn: ProfileBinding {
        ProfileBinding(profileID: UUID(), preferences: ProfilePreferences(audio: AudioPreference(enabled: true)),
                       save: { _ in }, recordSuccessfulConnection: {}, isSaved: false)
    }

    /// Field 4 of the audio description in a client offer, read from the decrypted record.
    private func audioBitRate(in offer: [UInt8]) throws -> UInt64? {
        let audioLength = Int(offer[10]) << 8 | Int(offer[11])
        let plist = Data(offer[0x80 ..< 0x80 + audioLength])
        guard let dict = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let blob = dict["avcMediaStreamNegotiatorMediaBlob"] as? Data else { return nil }
        var top = ProtoIterator(try zlibDecompress([UInt8](blob), limit: 1 << 16))
        while let (field, wire, _, bytes) = top.next() {
            guard field == 3, wire == 2, let bytes else { continue }
            var description = ProtoIterator(bytes)
            while let (f, w, value, _) = description.next() { if f == 4, w == 0 { return value } }
        }
        return nil
    }

    @MainActor @Test func liveSessionRequestsMacAudioAndAuthorizesItAtTheFirstDesktop() async throws {
        try await withController(profile: Self.audioOn) { rig in
            let offer = try #require(await rig.peer.received.last { $0.first == 0x1C })
            #expect(try audioBitRate(in: offer) == 24_191)
            let lifetime = try #require(rig.controller.lifetime), audio = try #require(rig.controller.audio)
            #expect(lifetime.established && lifetime.authorization != nil)
            #expect(await eventually(.seconds(2)) { audio.snapshot.running && audio.snapshot.accepting })
            #expect(rig.audioSession.activations.load(ordering: .relaxed) == 1)
            // The fake peer sends no audio RTP: the state says waiting, never playing.
            #expect(await eventually(.seconds(2)) { await rig.controller.audioState == .negotiating })
        }
    }

    /// Close ends the lifetime and closes audio synchronously, before the
    /// trusted release of a held key is even submitted; the release then
    /// completes exactly as before.
    @MainActor @Test func closeRevokesAudioBeforeTheTrustedReleaseAndTeardown() async throws {
        try await withController(profile: Self.audioOn) { rig in
            let audio = try #require(rig.controller.audio)
            try #require(await eventually(.seconds(2)) { audio.snapshot.accepting })
            rig.view.onInput?(.key(0x61, true))
            try #require(await eventually(.seconds(2)) { await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)] })
            rig.gate.close()
            rig.controller.stop()
            #expect(rig.controller.lifetime?.ended == true && rig.controller.lifetime?.authorization == nil)
            #expect(rig.controller.lifetime?.lastRevocation == .voluntaryClose)
            #expect(!audio.accept(Self.audioPacket))
            try #require(await eventually(.seconds(2)) { rig.gate.waiting > 0 })    // the release is parked at the writer
            #expect(await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)])
            rig.gate.open()
            #expect(await eventually(.seconds(2)) {
                await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true), .init(key: 0x61, down: false)]
            })
            audio.sync()
            #expect(!audio.snapshot.running && rig.audioSession.deactivations.load(ordering: .relaxed) == 1)
        }
    }

    /// Transient inactivity changes nothing; true background and lock revoke
    /// audio while the session continues (its background policy is unchanged);
    /// a return to active authorizes the same, still valid session again.
    @MainActor @Test func trueBackgroundRevokesAudioAndReturnReauthorizesTheSameSession() async throws {
        try await withController(profile: Self.audioOn) { rig in
            let c = rig.controller, audio = try #require(c.audio), lifetime = try #require(c.lifetime)
            try #require(await eventually(.seconds(2)) { audio.snapshot.accepting })
            let first = try #require(lifetime.authorization)
            for signal: SceneSignal in [.willDeactivate, .didActivate, .willDeactivate, .didActivate] { c.sceneSignal(signal) }
            #expect(lifetime.authorization == first && audio.snapshot.accepting)
            c.sceneSignal(.willDeactivate)
            c.sceneSignal(.didEnterBackground)
            #expect(lifetime.authorization == nil && lifetime.lastRevocation == .background && !audio.accept(Self.audioPacket))
            audio.sync()
            #expect(!audio.snapshot.running && c.phase == .streaming)
            c.sceneSignal(.willEnterForeground)
            #expect(lifetime.authorization == nil)
            c.sceneSignal(.didActivate)
            let second = try #require(lifetime.authorization)
            #expect(second.operation > first.operation && second.session == first.session)
            #expect(await eventually(.seconds(2)) { audio.snapshot.running && audio.snapshot.accepting })
            // Device lock in the order iOS 27.2.1 reports it, with the scene active for a moment.
            for signal: SceneSignal in [.protectedDataWillBecomeUnavailable, .willDeactivate, .didActivate, .willDeactivate, .didEnterBackground] {
                c.sceneSignal(signal)
            }
            #expect(lifetime.lastRevocation == .deviceLock && lifetime.authorization == nil)
            audio.sync()
            #expect(!audio.snapshot.running)
            #expect(rig.audioSession.activations.load(ordering: .relaxed) == 2)
            #expect(rig.audioSession.deactivations.load(ordering: .relaxed) == 2)
        }
    }

    @MainActor @Test func audioMenuWaitsUntilTheSessionCanApplyItsActions() throws {
        let controller = SessionController()
        #expect(controller.audioState == nil)
        let items = try #require(AudioMenuControl(controller: controller).menu?.children as? [UIAction])
        #expect(items.count == 2 && items.allSatisfy { $0.attributes.contains(.disabled) })
    }

    @MainActor @Test(.appLifecycleExclusive) func sceneObservationFollowsTheDesktopWindowAndSeedsTheDeviceLock() throws {
        let c = SessionController(protectedDataAvailable: { false })
        let view = DesktopView(frame: .zero)
        c.attach(view)
        defer { c.stop() }
        c.start(SessionSource(id: "scene-binding", clipURL: nil), window: nil)
        #expect(view.window == nil && c.sceneState.activity == .locked)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.addSubview(view)
        let center = NotificationCenter.default
        center.post(name: UIScene.didActivateNotification, object: scene)
        #expect(c.sceneState.activity == .locked)
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        #expect(c.sceneState.activity == .active)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(c.sceneState.activity == .active)   // the temporary fallback has been removed
        center.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        #expect(c.sceneState.activity == .background)
        view.removeFromSuperview()
        center.post(name: UIScene.didActivateNotification, object: scene)
        #expect(c.sceneState.activity == .background)
        window.addSubview(view)
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        center.post(name: UIScene.didActivateNotification, object: scene)
        #expect(c.sceneState.activity == .active)
        view.removeFromSuperview()
    }

    /// Mute and Play change this session; Play is saved for this Mac only.
    /// A Mac with no choice of its own starts with its audio off.
    @MainActor @Test func audioControlsAreTruthfulAndSaveOnlyThisMacsPreference() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vicinia-profiles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileStore(directory: directory, legacyDefaults: nil)
        let otherID = try store.create(endpoint: ConnectionEndpoint(host: "other.invalid", port: ConnectionEndpoint.defaultPort),
                                       username: "tester").get()
        let other = try #require(store.binding(for: otherID))
        other.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
        let binding = store.binding(host: Self.pinHost, username: "tester")
        try await withController(profile: binding) { rig in
            let c = rig.controller
            #expect(store.profile(binding.profileID)?.lastSuccessfulConnection != nil)   // saved at the first desktop
            try #require(await eventually(.seconds(2)) { await c.audioState == .disabled })
            #expect(!c.audioEnabled && store.profile(binding.profileID)?.preferences.audio == nil)
            c.setAudioEnabled(true)
            try #require(await eventually(.seconds(2)) { await c.audioState == .negotiating })
            c.setAudioMuted(true)
            try #require(await eventually(.seconds(2)) { await c.audioState == .muted })
            c.setAudioMuted(false)
            c.setAudioEnabled(false)
            try #require(await eventually(.seconds(2)) { await c.audioState == .disabled })
            #expect(store.profile(binding.profileID)?.preferences.audio == AudioPreference(enabled: false))
            #expect(store.profile(other.profileID)?.preferences.audio == AudioPreference(enabled: true))
            #expect(c.preferences.audio?.enabled == false && binding.preferences.audio == nil)
            let control = AudioMenuControl(controller: c)
            #expect(control.accessibilityLabel == "Mac audio" && control.accessibilityValue == "Off")
            #expect(control.menu?.title == "Mac Audio: Off")
            let items = try #require(control.menu?.children as? [UIAction])
            #expect(items.map(\.title) == ["Play Mac Audio", "Mute"])
            #expect(items[0].state == .off && items[1].attributes.contains(.disabled))
            #expect(SessionToolbar.AudioNotice.off.message.contains(items[0].title))    // the notice names this command
            c.setAudioEnabled(true)
            try #require(await eventually(.seconds(2)) { await c.audioState == .negotiating })
            control.refresh()
            #expect(control.accessibilityValue == "Waiting for audio from the Mac")
            await store.flush()
        }
        #expect(store.binding(host: Self.pinHost, username: "tester").preferences.audio?.enabled == true)
    }

    /// Mac audio is off unless the person turned it on. Such a session still
    /// asks the Mac for audio, so turning it on needs no new offer, but uses
    /// nothing of the device's audio; it says how to turn audio on, once per
    /// installation.
    @MainActor @Test func aSessionWithMacAudioOffLeavesTheAudioSessionAloneAndSaysOnceHowToTurnItOn() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let first = isolatedToolbar(timers, store)
        try await withController(toolbar: first) { rig in
            let offer = try #require(await rig.peer.received.last { $0.first == 0x1C })
            #expect(try audioBitRate(in: offer) == 24_191)
            let audio = try #require(rig.controller.audio)
            #expect(!rig.controller.audioEnabled && rig.controller.lifetime?.authorization != nil)
            try #require(await eventually(.seconds(2)) { await rig.controller.audioState == .disabled })
            audio.sync()
            #expect(!audio.snapshot.running && !audio.accept(Self.audioPacket))
            #expect(rig.audioSession.activations.load(ordering: .relaxed) == 0)
            #expect(first.audioNotice == .off && store.defaults.bool(forKey: SessionToolbar.audioOffNoticeShownKey))
        }
        #expect(first.audioNotice == nil && timers.live.isEmpty)
        let second = isolatedToolbar(timers, store)
        try await withController(toolbar: second) { rig in
            #expect(!rig.controller.audioEnabled && second.audioNotice == nil)
        }
    }

    /// A session that begins with Mac audio on says nothing about it. Turning
    /// audio on in the session reminds the person to turn it off again, every
    /// time; turning it off says nothing.
    @MainActor @Test func turningMacAudioOnRemindsThePersonToTurnItOffAgain() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let toolbar = isolatedToolbar(timers, store)
        try await withController(toolbar: toolbar, profile: Self.audioOn) { rig in
            let c = rig.controller
            #expect(c.audioEnabled && toolbar.audioNotice == nil)
            #expect(!store.defaults.bool(forKey: SessionToolbar.audioOffNoticeShownKey))
            c.setAudioEnabled(false)
            #expect(toolbar.audioNotice == nil)
            for _ in 0..<2 {
                c.setAudioEnabled(true)
                #expect(toolbar.audioNotice == .on)
                let reminder = try #require(timers.live.last)   // the newest: the gesture hint lasts as long
                #expect(reminder.delay == SessionToolbar.audioNoticeDuration)
                timers.fire(reminder)
                #expect(toolbar.audioNotice == nil)
                c.setAudioEnabled(false)
            }
            // Nothing here told how to turn audio on: that is for a session that begins with it off.
            #expect(!store.defaults.bool(forKey: SessionToolbar.audioOffNoticeShownKey))
        }
    }

    /// A choice the person made is kept whatever the default is: for every
    /// Mac when this Mac has none of its own, and for this Mac above that.
    @MainActor @Test func aChoiceThePersonMadeForMacAudioIsKept() async throws {
        let on = ProfilePreferences(audio: AudioPreference(enabled: true))
        let everyMac = ProfileBinding(profileID: UUID(), preferences: ProfilePreferences(), defaults: on,
                                      save: { _ in }, recordSuccessfulConnection: {}, isSaved: false)
        try await withController(profile: everyMac) { rig in
            #expect(rig.controller.audioEnabled && rig.controller.toolbar.audioNotice == nil)
        }
        let thisMacOff = ProfileBinding(profileID: UUID(), preferences: ProfilePreferences(audio: AudioPreference(enabled: false)),
                                        defaults: on, save: { _ in }, recordSuccessfulConnection: {}, isSaved: false)
        try await withController(profile: thisMacOff) { rig in
            #expect(!rig.controller.audioEnabled)
        }
        let off = ProfilePreferences(audio: AudioPreference(enabled: false))
        let thisMacOn = ProfileBinding(profileID: UUID(), preferences: on, defaults: off,
                                       save: { _ in }, recordSuccessfulConnection: {}, isSaved: false)
        try await withController(profile: thisMacOn) { rig in
            #expect(rig.controller.audioEnabled && rig.controller.toolbar.audioNotice == nil)
        }
    }

    /// An automatic reconnection says nothing about Mac audio, and leaves
    /// the one notice for a session the person starts.
    @MainActor @Test func anAutomaticReconnectionSaysNothingAboutMacAudio() async throws {
        let store = TestDefaults(), timers = ManualSchedule()
        defer { store.remove() }
        let attempt = isolatedToolbar(timers, store)
        try await withController(toolbar: attempt, reconnecting: true) { rig in
            #expect(rig.controller.retryRun == nil)     // the attempt presented its desktop: its run is over
            #expect(!rig.controller.audioEnabled && attempt.audioNotice == nil)
            #expect(!store.defaults.bool(forKey: SessionToolbar.audioOffNoticeShownKey))
        }
        let started = isolatedToolbar(timers, store)
        try await withController(toolbar: started) { _ in
            #expect(started.audioNotice == .off)
        }
    }

    /// Integration of HPSSSession.disconnect() and AudioPipeline.stopAndDrain()
    /// actor-state regression: teardown stops queued PCM immediately while decode is
    /// parked, keeps the session in `.disconnecting` (never `.idle`) and suspends
    /// concurrent `disconnect()` callers until `stopAndDrain()` completes.
    @MainActor @Test func disconnectWaitsForAudioStopAndDrainBeforeEnteringIdle() async throws {
        let entered = Atomic(false), release = DispatchSemaphore(value: 0)
        let park = Atomic(false), expired = Atomic(false)
        defer { release.signal() }
        try await withController(profile: Self.audioOn, decodeAccessUnit: { decoder, unit in
            let block = try decoder.decode(unit)
            if park.exchange(false, ordering: .acquiringAndReleasing) {
                entered.store(true, ordering: .releasing)
                if release.wait(timeout: .now() + .seconds(5)) != .success {
                    expired.store(true, ordering: .releasing)
                }
            }
            return block
        }) { rig in
            let audio = try #require(rig.controller.audio)
            try #require(await eventually(.seconds(2)) { audio.snapshot.running && audio.snapshot.accepting })
            for i in 0..<4 {
                let pkt = AudioPacket(sequence: UInt16(i + 1), timestamp: UInt32(i * 480), ssrc: 7,
                                      payload: Data(AudioFixture.accessUnits[i]),
                                      arrival: UInt64(i) * 10_000_000, mediaGeneration: 1)
                #expect(audio.accept(pkt))
                audio.sync()
            }
            #expect(audio.snapshot.playing && audio.snapshot.counters.scheduled == 4)
            let engine = try #require(audio.offlineEngine)
            let format = try #require(HPSSAudio.pcmFormat())
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))

            park.store(true, ordering: .releasing)
            let parkedPkt = AudioPacket(sequence: 5, timestamp: 4 * 480, ssrc: 7,
                                        payload: Data(AudioFixture.accessUnits[4]),
                                        arrival: 40_000_000, mediaGeneration: 1)
            #expect(audio.accept(parkedPkt))
            try #require(await eventually(.seconds(3)) { entered.load(ordering: .acquiring) })

            let done1 = Atomic(false), done2 = Atomic(false)
            let first = Task {
                await rig.session.disconnect()
                done1.store(true, ordering: .releasing)
            }
            try #require(await eventually(.seconds(2)) { await rig.controller.phase == .disconnecting })
            try #require(await eventually(.seconds(2)) { await rig.peer.closed })
            let second = Task {
                await rig.session.disconnect()
                done2.store(true, ordering: .releasing)
            }
            // Revocation closed admission and unscheduled queued PCM immediately, while
            // HPSSSession stays in `.disconnecting` until the audio worker drains.
            #expect(!audio.accept(Self.audioPacket))
            #expect(engine.manualRenderingSampleTime == 0)
            #expect(try engine.renderOffline(4096, to: buffer) == .success && buffer.frameLength == 4096)
            let planes = try #require(buffer.floatChannelData)
            let nonSilent = (0..<Int(buffer.frameLength)).count { abs(planes[0][$0]) > 0.001 || abs(planes[1][$0]) > 0.001 }
            #expect(nonSilent == 0)

            try await Task.sleep(for: .milliseconds(100))
            let early1 = done1.load(ordering: .acquiring), early2 = done2.load(ordering: .acquiring)
            let timedOut = expired.load(ordering: .acquiring)
            #expect(!early1 && !early2 && !timedOut)
            #expect(rig.controller.phase == .disconnecting)
            #expect(rig.controller.evidence?.value("session.teardown") == nil)

            release.signal()
            await first.value
            await second.value
            let finished1 = done1.load(ordering: .acquiring), finished2 = done2.load(ordering: .acquiring)
            #expect(finished1 && finished2)
            try #require(await eventually(.seconds(2)) { await rig.controller.phase == .idle })
            #expect(rig.controller.evidence?.value("session.teardown") != nil)
            #expect(!audio.snapshot.running && !audio.snapshot.playing && audio.snapshot.counters.scheduled == 4)
            #expect(audio.ingressReservations == (0, 0))
            #expect(rig.audioSession.deactivations.load(ordering: .relaxed) == 1)
        }
    }

    /// A replacement session gets a new generation and its own audio; the old
    /// pipeline is final and cannot be revived by a late grant.
    @MainActor @Test func aReplacementSessionHasItsOwnGenerationAndAudio() async throws {
        var previous: (generation: UInt64, audio: AudioPipeline)?
        try await withController(profile: Self.audioOn) { rig in
            let audio = try #require(rig.controller.audio)
            previous = (try #require(rig.controller.lifetime).token.generation, audio)
            #expect(await eventually(.seconds(2)) { audio.snapshot.running })
        }
        let old = try #require(previous)
        old.audio.sync()
        #expect(!old.audio.snapshot.running && !old.audio.accept(Self.audioPacket))
        try await withController(profile: Self.audioOn) { rig in
            let lifetime = try #require(rig.controller.lifetime), audio = try #require(rig.controller.audio)
            #expect(lifetime.token.generation > old.generation && audio !== old.audio)
            old.audio.authorize(try #require(lifetime.authorization))
            old.audio.sync()
            #expect(!old.audio.snapshot.running && !old.audio.accept(Self.audioPacket))
        }
    }
}

// MARK: - Click counts of primary touch presses

/// Flags byte of an Apple pointer event: bit 0 declares a click count, which
/// bits 1–3 carry. `undeclared` leaves the count to the host.
private let undeclared: UInt8 = 0x00
private let singleClick: UInt8 = 0x03, doubleClick: UInt8 = 0x05, tripleClick: UInt8 = 0x07

/// The event of a pointer device's touch, with the buttons it reports.
@MainActor private final class PointerEventSample: UIEvent {
    var buttons: UIEvent.ButtonMask = []
    override var buttonMask: UIEvent.ButtonMask { buttons }
}

/// A pointer device's contact on a view, from its first button down until it
/// lets go of every button: each sample reports the buttons it holds.
@MainActor private final class PointerContact {
    private let view: DesktopView
    private let fingers = FingerSet([.zero])
    private let touch: FingerTouch
    private let event = PointerEventSample()
    init(_ view: DesktopView) {
        self.view = view
        touch = FingerTouch(fingers, 0)
        touch.touchType = .indirectPointer
    }
    func send(_ phase: UITouch.Phase, at point: CGPoint, _ buttons: UIEvent.ButtonMask) {
        fingers.points[0] = point
        touch.touchPhase = phase
        event.buttons = buttons
        switch phase {
        case .began: view.touchesBegan([touch], with: event)
        case .ended: view.touchesEnded([touch], with: event)
        default: view.touchesMoved([touch], with: event)
        }
    }
}

/// A hovering pointer at a set point.
@MainActor private final class HoverSample: UIHoverGestureRecognizer {
    var point = CGPoint.zero
    override func location(in view: UIView?) -> CGPoint { point }
}

/// The presses and releases among `events`: every event whose button mask
/// differs from the one before it.
private func pointerTransitions(_ events: [FakeControlPeer.PointerEvent]) -> [FakeControlPeer.PointerEvent] {
    var mask: UInt8 = 0
    return events.filter { event in
        defer { mask = event.mask }
        return event.mask != mask
    }
}

/// The other pointer events: motion that keeps the button mask.
private func pointerMotion(_ events: [FakeControlPeer.PointerEvent]) -> [FakeControlPeer.PointerEvent] {
    var mask: UInt8 = 0
    return events.filter { event in
        defer { mask = event.mask }
        return event.mask == mask
    }
}

extension SessionControlTests {
    /// A hand on the controller's view: what the view emits is recorded and
    /// still reaches the controller.
    @MainActor func controllerHand(_ rig: ControllerRig, trackpad: Bool) -> Hand {
        let controllerInput = rig.view.onInput
        let hand = Hand(trackpad: trackpad, [CGPoint(x: 300, y: 200)], view: rig.view)
        rig.view.onInput = { [weak hand] input in hand?.inputs.append(input); controllerInput?(input) }
        return hand
    }

    /// Finger `i` lands and every desktop recognizer sees it, the taps
    /// included, as UIKit's would.
    @MainActor @discardableResult private func touchDown(_ hand: Hand, _ i: Int) -> FingerTouch {
        let touch = hand.land(i)
        for g in [hand.view.singleTapRecognizer, hand.view.rightTapRecognizer] {
            _ = (hand.view as UIGestureRecognizerDelegate).gestureRecognizer?(g, shouldReceive: touch)
        }
        return touch
    }

    /// UIKit recognizes the tap of the first `fingers` fingers; the other tap
    /// has failed. Both attempts end.
    @MainActor private func recognizeTap(_ hand: Hand, fingers: Int) {
        let sample = TapSample()
        sample.point = centroid(Array(hand.fingers.points.prefix(fingers)))
        sample.send(to: hand.view, fingers == 1 ? "tapped:" : "rightTapped:")
        endTaps(hand.view)
    }

    /// UIKit resets both taps once their attempts end, recognized or failed.
    @MainActor private func endTaps(_ view: DesktopView) {
        for g in [view.singleTapRecognizer, view.rightTapRecognizer] { g.reset() }
    }

    /// Input closes on the transport alone, with no scene change: pending
    /// input overflows (`overflow`), or the host's layout starts a new input
    /// epoch, which stays not ready while the send gate holds back the epoch's
    /// barrier and rearm (`epoch`).
    @MainActor private func closeTransport(_ rig: ControllerRig, by reopening: String) async throws {
        let c = rig.controller
        await c.inputTask?.value
        if reopening == "overflow" {
            rig.view.insertText(String(repeating: "x", count: 257))
            #expect(c.inputOverflowNotice == .recovering)
        } else {
            let epoch = c.inputEpoch
            rig.gate.close()
            try await rig.peer.sendUnchangedLayout()
            try #require(await eventually(.seconds(2)) { await c.inputEpoch > epoch })
        }
        try #require(!c.inputReady)
    }

    /// Input is ready again on the transport alone: the overflow recovery
    /// completes, or the gate lets the epoch's barrier and rearm through.
    @MainActor private func reopenTransport(_ rig: ControllerRig, by reopening: String) async throws {
        let c = rig.controller
        if reopening == "epoch" { rig.gate.open() }
        try #require(await eventually(.seconds(2)) { await c.inputReady })
        await c.inputTask?.value
    }

    /// What reached the Mac from `base` on: one single-click press and its
    /// release inside Command, which goes down before the press and up after
    /// the release, and no other press, release or key. Pointer motion that
    /// keeps the buttons is no edge.
    @MainActor private func expectOneModifiedPress(_ rig: ControllerRig, from base: Int) async throws {
        await rig.controller.inputTask?.value
        let peer = rig.peer
        _ = await eventually(.seconds(2)) { await peer.keyEvents(from: base).count >= 2 }
        _ = await eventually(.milliseconds(300)) { pointerTransitions(await peer.pointerEvents(from: base)).count > 2 }
        let edges = pointerTransitions(await peer.pointerEvents(from: base))
        let masks = edges.map(\.mask), flags = edges.map(\.flags)
        let keys = await peer.keyEvents(from: base)
        let order = await keysAndEdges(peer, from: base)
        #expect(masks == [1, 0])
        #expect(flags == [singleClick, singleClick])
        #expect(keys == Self.keys([(0xffeb, true), (0xffeb, false)]))
        #expect(order == ["key 0xffeb down", "press 1", "release", "key 0xffeb up"])
    }

    /// The keys and the pointer presses and releases the host received from
    /// `base` on, in wire order; pointer motion that keeps the buttons is left out.
    private func keysAndEdges(_ peer: FakeControlPeer, from base: Int) async -> [String] {
        var order: [String] = [], mask: UInt8 = 0
        for i in base..<(await peer.received.count) {
            switch await peer.kinds(from: i).first {
            case 4:
                if let key = await peer.keyEvents(from: i).first {
                    order.append("key 0x\(String(key.key, radix: 16)) \(key.down ? "down" : "up")")
                }
            case 0x10:
                let here = await peer.pointerEvents(from: i), later = await peer.pointerEvents(from: i + 1)
                for event in here.prefix(here.count - later.count) where event.mask != mask {
                    order.append(event.mask == 0 ? "release" : "press \(event.mask)")
                    mask = event.mask
                }
            default: break
            }
        }
        return order
    }

    /// One finger taps; UIKit reports `taps` for its touch.
    @MainActor private func tap(_ hand: Hand, taps: Int, at point: CGPoint? = nil) {
        if let point { hand.fingers.points[0] = point }
        let touch = hand.land(0)
        touch.touchTapCount = taps
        touch.touchTimestamp = hand.clock.now
        let sample = TapSample()
        sample.point = hand.fingers.points[0]
        sample.send(to: hand.view, "tapped:")
        hand.lift(0)
    }

    /// A long press that drags: in Trackpad mode it arms and its first
    /// movement presses; in Direct mode the hold presses.
    @MainActor private func longPressDrag(_ hand: Hand) {
        hand.land(0)
        hand.clock.now += 0.4
        hand.sendHold(.began)
        hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
        for _ in 0..<2 { hand.move(0, by: CGPoint(x: 6, y: 4)) }
        hand.lift(0)
        hand.report(.ended)
        hand.sendHold(.ended)
    }

    /// One finger slides and lifts without a long press.
    @MainActor private func slide(_ hand: Hand) {
        hand.land(0)
        hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
        hand.clock.now += DesktopView.secondFingerWindow
        for _ in 0..<2 { hand.move(0, by: CGPoint(x: 9, y: 5)) }
        hand.lift(0)
        hand.report(.ended)
    }

    /// The pointer events the host received, once `transitions` presses and
    /// releases have arrived.
    @MainActor private func settledPointerEvents(_ rig: ControllerRig, transitions: Int) async throws -> [FakeControlPeer.PointerEvent] {
        await rig.controller.inputTask?.value
        let peer = rig.peer, base = rig.base
        try #require(await eventually(.seconds(2)) { pointerTransitions(await peer.pointerEvents(from: base)).count >= transitions })
        let events = await peer.pointerEvents(from: base)
        #expect(pointerTransitions(events).count == transitions)
        return events
    }

    /// Two Trackpad long-press drags. Without motion between them the second
    /// press is exactly where the first released, and it still declares a
    /// single click, as every press and release does here: the Mac never sees
    /// the second drag as a repeated click. The drags' own motion declares nothing.
    @MainActor @Test(arguments: [false, true])
    func consecutiveTrackpadDragsEachDeclareASingleClick(_ slideBetween: Bool) async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: true)
            longPressDrag(hand)
            if slideBetween { slide(hand) }
            longPressDrag(hand)
            let events = try await settledPointerEvents(rig, transitions: 4)
            let edges = pointerTransitions(events)
            #expect(edges.map(\.mask) == [1, 0, 1, 0])
            #expect((edges[2].position == edges[1].position) == !slideBetween)
            #expect(edges.map(\.flags) == [singleClick, singleClick, singleClick, singleClick])
            let motion = pointerMotion(events)
            #expect(!motion.isEmpty && motion.allSatisfy { $0.flags == undeclared })
        }
    }

    /// Trackpad taps that UIKit reports as separate taps, here six seconds
    /// apart, are separate single clicks however long the pointer rests at one
    /// position: each press and its release declare one click.
    @MainActor @Test func separateTapsAtAnUnmovedTrackpadPointerAreSingleClicks() async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: true)
            for _ in 0..<3 {
                tap(hand, taps: 1)
                hand.clock.now += 6
            }
            let edges = pointerTransitions(try await settledPointerEvents(rig, transitions: 6))
            #expect(edges.map(\.mask) == [1, 0, 1, 0, 1, 0])
            #expect(edges.allSatisfy { $0.position == edges[0].position })
            #expect(edges.map(\.flags) == Array(repeating: singleClick, count: 6))
        }
    }

    /// A tap and a long-press drag at one Trackpad position in quick
    /// succession never join one run of clicks, in either order: the drag
    /// starts a single click, and a tap right after a drag is a single click
    /// even when UIKit counts it as a repeat.
    @MainActor @Test(arguments: [true, false])
    func aTapAndALongPressDragNeverJoinOneRun(_ tapFirst: Bool) async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: true)
            if tapFirst {
                tap(hand, taps: 1)
                longPressDrag(hand)
            } else {
                longPressDrag(hand)
                tap(hand, taps: 2)
            }
            let edges = pointerTransitions(try await settledPointerEvents(rig, transitions: 4))
            #expect(edges.map(\.mask) == [1, 0, 1, 0])
            #expect(edges[2].position == edges[1].position)
            #expect(edges.map(\.flags) == [singleClick, singleClick, singleClick, singleClick])
        }
    }

    /// Quick Trackpad taps that UIKit counts as one run declare 1, 2, 3 … clicks
    /// on each press and its release, up to the seven the flags can carry.
    /// Pointer motion ends the run: the next tap is a single click even when
    /// UIKit counts it as a repeat, and a new run begins there. A tap UIKit
    /// reports as separate, or with no count, is a single click.
    @MainActor @Test func quickTapsDeclareTheirRunUntilMotionEndsIt() async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: true)
            for taps in 1...9 {
                tap(hand, taps: taps)
                hand.clock.now += 0.2
            }
            slide(hand)
            for taps in [2, 3, 1, 0] { tap(hand, taps: taps) }
            let edges = pointerTransitions(try await settledPointerEvents(rig, transitions: 26))
            #expect(edges.map(\.mask) == Array(repeating: [UInt8(1), 0], count: 13).flatMap { $0 })
            let declared: [UInt8] = [singleClick, doubleClick, tripleClick, 0x09, 0x0b, 0x0d, 0x0f, 0x0f, 0x0f, singleClick, doubleClick, singleClick, singleClick]
            #expect(stride(from: 0, to: edges.count, by: 2).map { edges[$0].flags } == declared)
            #expect(stride(from: 1, to: edges.count, by: 2).map { edges[$0].flags } == declared)
        }
    }

    /// Direct touch keeps its own positions and the same click semantics: a
    /// quick second tap near the first is a double click, a long-press drag
    /// and a pan drag each start a single click, and a tap right after a drag
    /// is a single click.
    @MainActor @Test func directTouchPressesDeclareTheSameClicks() async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: false)
            tap(hand, taps: 1, at: CGPoint(x: 300, y: 200))
            tap(hand, taps: 2, at: CGPoint(x: 303, y: 202))
            longPressDrag(hand)
            tap(hand, taps: 2)
            slide(hand)                      // a Direct slide is a drag
            let edges = pointerTransitions(try await settledPointerEvents(rig, transitions: 10))
            #expect(edges.map(\.mask) == [1, 0, 1, 0, 1, 0, 1, 0, 1, 0])
            #expect(edges[0].position != edges[2].position)
            #expect(edges.map(\.flags) == [singleClick, singleClick, doubleClick, doubleClick, singleClick, singleClick, singleClick, singleClick, singleClick, singleClick])
        }
    }

    /// Presses outside primary touch keep the undeclared form, which leaves the
    /// host's own click handling unchanged: the two-finger secondary click, an
    /// Apple Pencil, a pointer device's button, wheel pulses and pointer motion.
    /// A primary tap after them is a single click of its own.
    @MainActor @Test func pressesOutsidePrimaryTouchStayUndeclared() async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: true)
            TapSample().send(to: rig.view, "rightTapped:")
            let pencil = FingerTouch(hand.fingers, 0)
            pencil.touchType = .pencil
            rig.view.touchesBegan([pencil], with: nil)
            pencil.touchPhase = .ended
            rig.view.touchesEnded([pencil], with: nil)
            rig.view.onInput?(.button(CGPoint(x: 400, y: 250), 1, false))
            rig.view.onInput?(.button(CGPoint(x: 400, y: 250), 0, false))
            rig.view.onInput?(.relative(CGPoint(x: 5, y: 5)))
            rig.view.onInput?(.wheel(CGPoint(x: 0, y: 2), .began, false))
            rig.view.onInput?(.wheel(.zero, .ended, false))
            tap(hand, taps: 2)
            let events = try await settledPointerEvents(rig, transitions: 12)
            #expect(pointerTransitions(events).map(\.mask) == [2, 0, 1, 0, 1, 0, 8, 0, 8, 0, 1, 0])
            #expect(events.dropLast(2).allSatisfy { $0.flags == undeclared })
            #expect(events.suffix(2).map(\.flags) == [singleClick, singleClick])
        }
    }

    /// A declared press keeps its declaration whoever releases it: here the
    /// focus-loss barrier in the middle of a drag. Such a cancellation ends a
    /// run of taps, and so does a change of input mode.
    @MainActor @Test func barriersReleaseADeclaredPressAndEndTheRun() async throws {
        try await withController { rig in
            let hand = controllerHand(rig, trackpad: true)
            hand.land(0)
            hand.clock.now += 0.4
            hand.sendHold(.began)
            hand.move(0, by: CGPoint(x: 0, y: 12), pan: .began)
            hand.move(0, by: CGPoint(x: 6, y: 4))
            rig.view.cancelInput()
            hand.lift(0)
            hand.report(.ended)
            hand.sendHold(.ended)
            tap(hand, taps: 1)
            rig.view.cancelInput()
            tap(hand, taps: 2)
            tap(hand, taps: 3)
            rig.view.trackpad = false
            rig.view.trackpad = true
            tap(hand, taps: 4)
            let edges = pointerTransitions(try await settledPointerEvents(rig, transitions: 10))
            #expect(edges.map(\.mask) == [1, 0, 1, 0, 1, 0, 1, 0, 1, 0])
            #expect(edges.map(\.flags) == [singleClick, singleClick, singleClick, singleClick, singleClick, singleClick, doubleClick, doubleClick, singleClick, singleClick])
        }
    }
}
