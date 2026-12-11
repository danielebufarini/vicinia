// Vicinia tests — clipboard and file copy through the real controller,
// session lifetime and HPSSSession writer against the loopback fake host.
// Covers revocation, saturation, bounded discard and single-session ownership.
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization
import Testing
import UIKit
@testable import Vicinia

/// Fails the next network send of at least `minimumBytes`: a write-side fault
/// while the read side stays up (the record already sealed is never sent).
final class SendFault: Sendable {
    private let armed = Mutex<Int?>(nil)
    func arm(minimumBytes: Int) { armed.withLock { $0 = minimumBytes } }
    func check(_ size: Int) throws {
        let fire = armed.withLock { minimum -> Bool in
            guard let bound = minimum, size >= bound else { return false }
            minimum = nil
            return true
        }
        if fire { throw ChannelError.closed("send: injected write fault") }
    }
}

/// Hands each authenticated connection to the next peer.
final class FakePeerPool: Sendable {
    let peers: [FakeControlPeer]
    private let next = Mutex(0)
    init(_ count: Int, serverName: [UInt8] = Array("fake".utf8)) {
        peers = (0..<count).map { _ in FakeControlPeer(serverName: serverName) }
    }
    func take() -> FakeControlPeer { next.withLock { i in defer { i += 1 }; return peers[min(i, peers.count - 1)] } }
}

@Suite("Clipboard over the live session", .serialized, .appLifecycleExclusive)
@MainActor
struct ClipboardSessionTests {
    /// Resolves to the fake host on 127.0.0.1, under its own pin entry: suites run in parallel.
    private static let pinHost = "localhost"

    final class Rig {
        let controller: SessionController
        let view: DesktopView
        let session: HPSSSession
        let peer: FakeControlPeer
        let gate: SendGate
        /// Parks only sends of 64 KiB or more: a bulk accessory write held in flight.
        let bulkGate: SendGate
        /// Parks only sends of one full-size record (60 KiB up to 64 KiB): a file chunk held in flight.
        let recordGate: SendGate
        let fault: SendFault
        let channel: ControlChannel
        let base: Int
        let toolbarDefaults: TestDefaults
        init(controller: SessionController, view: DesktopView, session: HPSSSession, peer: FakeControlPeer,
             wiring: Wiring, base: Int, toolbarDefaults: TestDefaults) {
            self.controller = controller; self.view = view; self.session = session; self.peer = peer
            self.gate = wiring.gate; self.bulkGate = wiring.bulkGate; self.recordGate = wiring.recordGate
            self.fault = wiring.fault; self.channel = wiring.channel
            self.base = base; self.toolbarDefaults = toolbarDefaults
        }
    }

    private func eventually(_ timeout: Duration = .seconds(8), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    private func host(peers: FakePeerPool) async throws -> (FakeHost, UInt16) {
        try? HostKeyPinStore.forget(host: Self.pinHost)
        let host = try FakeHost(behavior: .valid)
        host.afterAuthentication = { channel, key in await peers.take().serve(channel, wrapKey: key) }
        return (host, try await host.start())
    }

    struct Wiring {
        let channel: ControlChannel
        let gate: SendGate
        let bulkGate: SendGate
        let recordGate: SendGate
        let fault: SendFault
    }

    private func controller(port: UInt16, pasteboard: any LocalPasteboard, slot: LiveSessionSlot,
                            defaults: TestDefaults) async -> (SessionController, Wiring) {
        let gate = SendGate(), bulkGate = SendGate(), recordGate = SendGate(), fault = SendFault()
        let channel = ControlChannel(host: Self.pinHost, port: port)
        await channel.gateSends(bySize: { size in
            await gate.pass()
            if size >= 64 << 10 { await bulkGate.pass() }
            if (60 << 10) <= size && size < 64 << 10 { await recordGate.pass() }
            try fault.check(size)
        })
        let audioSession = FakeAudioSession()
        let controller = SessionController(
            channel: channel, evidence: EvidenceLog(),
            toolbar: SessionToolbar(defaults: defaults.defaults, assistiveTechnologyRunning: { false }, schedule: ManualSchedule().schedule),
            makeAudio: { AudioPipeline(enabled: $0, session: audioSession, output: .offline) },
            pasteboard: pasteboard, slot: slot)
        return (controller, Wiring(channel: channel, gate: gate, bulkGate: bulkGate, recordGate: recordGate, fault: fault))
    }

    private func source(automatic: Bool, claim: LiveSessionSlot.Claim? = nil) -> SessionSource {
        let binding = ProfileBinding(profileID: UUID(), preferences: ProfilePreferences(clipboard: ClipboardPreference(automaticSync: automatic)),
                                     save: { _ in }, recordSuccessfulConnection: {})
        return SessionSource(id: "clipboard-\(UUID())", clipURL: nil,
                             live: LiveRequest(endpoint: ConnectionEndpoint(host: Self.pinHost, port: ConnectionEndpoint.defaultPort), username: "tester", password: SecretBytes("correct horse"),
                                               profile: binding, claim: claim))
    }

    /// Starts a live session up to the first presented desktop (feature grant).
    /// `beforeFirstDesktop` runs once the session exists, before that grant.
    private func live(port: UInt16, peers: FakePeerPool, peerIndex: Int, pasteboard: any LocalPasteboard,
                      slot: LiveSessionSlot, automatic: Bool = false,
                      beforeFirstDesktop: (SessionController) -> Void = { _ in }) async throws -> Rig {
        let defaults = TestDefaults()
        let (controller, wiring) = await controller(port: port, pasteboard: pasteboard, slot: slot, defaults: defaults)
        let view = DesktopView(frame: .zero)
        controller.attach(view)
        Self.landscape(view)
        controller.start(source(automatic: automatic), window: nil)
        try #require(await eventually { controller.phase == .awaitingRandomAccess })
        let session = try #require(controller.session)
        beforeFirstDesktop(controller)
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 2328, canvasHeight: 1200,
                                  pictureWidth: 2336, pictureHeight: 304, cropTop: 0, visibleHeight: 304)
        let mailbox = controller.mailbox
        try #require(await eventually {
            mailbox.reset(generation: 77, layout: layout)
            await session.markPresented(DesktopPresentation(generation: 77, offerID: 1, geometry: FakeControlPeer.geometry,
                                                            nanos: DispatchTime.now().uptimeNanoseconds))
            return controller.inputReady && controller.phase == .streaming
        })
        // A shown desktop gives the view's input a transform, as in the app.
        controller.renderer?.shown = DesktopSnapshot(updateSequence: 1, rtpTimestamp: 1, generation: 77, layout: layout,
                                                     stripes: [nil, nil, nil, nil], changedStripes: [], newestSubmitNanos: 0)
        let peer = peers.peers[peerIndex]
        // The first grant turns on the Mac's pasteboard monitoring, through the accessory boundary.
        try #require(await eventually { await peer.received.contains(ClipboardWire.autoPasteboardEnable) })
        return Rig(controller: controller, view: view, session: session, peer: peer, wiring: wiring,
                   base: await peer.received.count, toolbarDefaults: defaults)
    }

    private static func landscape(_ view: DesktopView) {
        view.onGeometry?(ViewportGeometry(boundsPoints: CGSize(width: 1164, height: 600), displayScale: 2, safeArea: .zero,
                                          drawablePixels: CGSize(width: 2328, height: 1200),
                                          interfaceOrientation: "landscapeRight", maximumFramesPerSecond: 60))
    }

    private func finish(_ rig: Rig) async {
        rig.gate.open()
        await rig.session.disconnect()
        rig.controller.stop()
        await rig.controller.inputTask?.value
        _ = await eventually(.seconds(3)) { rig.controller.evidence?.value("session.teardown") != nil }
        _ = await eventually(.seconds(3)) { await rig.peer.closed }
        await rig.channel.close()
        rig.toolbarDefaults.remove()
    }

    private func clipboardTexts(_ peer: FakeControlPeer, from index: Int = 0) async -> [String] {
        await peer.received.dropFirst(index).filter { $0.first == 0x1F }.compactMap { body in
            guard let items = try? ClipboardWire.decode(body),
                  let flavor = items.first?.flavors.first(where: { $0.type == ClipboardFormats.text }) else { return nil }
            return String(decoding: flavor.data, as: UTF8.self)
        }
    }

    private func message(_ text: String) throws -> [UInt8] {
        try ClipboardWire.encode([.init(flavors: [.init(type: ClipboardFormats.text, data: Array(text.utf8))])],
                                 maxMessage: HPSSSession.accessoryBudget)
    }

    private static let pasteboardChanged: [UInt8] = [0x14, 0, 0, 4, 0, 1, 0, 2]

    // MARK: both directions over the encrypted control channel

    @Test func clipboardTravelsBothWaysAndTheSessionKeepsStreaming() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)

        pasteboard.copy([[ClipboardFormats.text: Data("Da iPhone: àèì 👍".utf8)]])
        paste(rig)
        #expect(await eventually { await clipboardTexts(rig.peer, from: rig.base) == ["Da iPhone: àèì 👍"] })

        // A Mac copy larger than one record (sync-flushed, as the Mac frames it).
        let large = String((0..<180_000).map { _ in "abcdefghijklmnopqrstuvwxyzàè\n".randomElement()! })
        try await rig.peer.send(Self.pasteboardChanged)
        #expect(await eventually { await rig.peer.received.dropFirst(rig.base).contains(ClipboardWire.request) })
        let reply = ClipboardFixture.message(archive: ClipboardFixture.archive([ClipboardFixture.macText(large)]))
        #expect(reply.count > RecordLayer.maxRecordBody)
        try await rig.peer.send(reply)
        #expect(await eventually { pasteboard.items == [[ClipboardFormats.text: Data(large.utf8)]] })
        #expect(rig.controller.phase == .streaming && rig.controller.session === rig.session)
        await finish(rig)
    }

    @Test func anOversizeMacClipboardIsSkippedUnreadAndTheStreamStaysInStep() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        pasteboard.copy([[ClipboardFormats.text: Data("keep".utf8)]])
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot())

        rig.controller.receiveClipboard()
        #expect(await eventually { await rig.peer.received.dropFirst(rig.base).contains(ClipboardWire.request) })
        let size = ClipboardLimits.standard.inboundCompressed + 100_000
        var oversize = [UInt8](repeating: 0, count: 16)
        oversize[0] = 0x1F
        oversize.putU32(UInt32(size * 2), at: 8); oversize.putU32(UInt32(size), at: 12)
        oversize += (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        try await rig.peer.send(oversize)
        #expect(await eventually {
            rig.controller.clipboard?.notice == .tooLargeToReceive(bytes: size, limit: ClipboardLimits.standard.inboundCompressed)
        })
        #expect(pasteboard.items == [[ClipboardFormats.text: Data("keep".utf8)]] && rig.controller.phase == .streaming)

        // The next message is parsed from its first byte: the discard ended exactly at the payload's end.
        let requests = await rig.peer.received.filter { $0 == ClipboardWire.request }.count
        rig.controller.receiveClipboard()
        #expect(await eventually { await rig.peer.received.filter { $0 == ClipboardWire.request }.count == requests + 1 })
        try await rig.peer.send(ClipboardFixture.message(archive: ClipboardFixture.archive([ClipboardFixture.macText("after")])))
        #expect(await eventually { pasteboard.items == [[ClipboardFormats.text: Data("after".utf8)]] })
        #expect(rig.controller.phase == .streaming && rig.controller.session === rig.session)
        await finish(rig)
    }

    @Test func getMacClipboardPromotesOnlyTheCurrentRequest() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        copy("local", to: pasteboard)
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard,
                                 slot: LiveSessionSlot(), automatic: true)
        let bridge = try #require(rig.controller.clipboard)
        rig.controller.sceneSignal(.didActivate)
        try await rig.peer.send(Self.pasteboardChanged)
        try #require(await eventually { await rig.peer.received.contains(ClipboardWire.request) })
        rig.controller.receiveClipboard()
        rig.controller.sceneSignal(.willDeactivate)
        pasteboard.advanceChangeCount(by: 2)
        try await rig.peer.send(try message("requested"))
        #expect(await eventually { !bridge.hasRequestInFlight })
        #expect(bridge.notice == .copiedFromMac)
        #expect(pasteboard.items == [[ClipboardFormats.text: Data("requested".utf8)]] && pasteboard.writes == 1)
        #expect(await rig.peer.received.filter { $0 == ClipboardWire.request }.count == 1)

        try await rig.peer.send(Self.pasteboardChanged)
        try #require(await eventually { await rig.peer.received.filter { $0 == ClipboardWire.request }.count == 2 })
        pasteboard.advanceChangeCount(by: 2)
        try await rig.peer.send(try message("automatic"))
        #expect(await eventually { !bridge.hasRequestInFlight })
        #expect(pasteboard.items == [[ClipboardFormats.text: Data("requested".utf8)]] && pasteboard.writes == 1)
        #expect(pasteboard.reads == 0)
        #expect(await rig.peer.received.filter { $0 == ClipboardWire.request }.count == 2)
        await finish(rig)
    }

    // MARK: Revocation at the decrypted peer

    enum Revocation: String, CaseIterable, Sendable { case deviceLock, background, close, featureCancel }

    @Test(arguments: Revocation.allCases)
    func revocationSealsNoQueuedAccessoryWriteAndTheReleaseStillCompletes(_ revocation: Revocation) async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot())
        let session = rig.session
        let token = try #require(rig.controller.lifetime?.authorization).accessoryToken

        // A held key: its trusted release must follow whatever was already submitted.
        await session.dispatchInput(.key(0x61, true), epoch: rig.controller.inputEpoch)
        #expect(await eventually { await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)] })
        let mark = await rig.peer.received.count

        rig.gate.close()
        let submitted = try message("A: already submitted")
        let first = Task { await session.sendAccessory(submitted, token: token, producer: .clipboard) }
        #expect(await eventually { rig.gate.waiting == 1 })                 // sealed and parked in the network send
        let second = Task { [b = try message("B: queued")] in await session.sendAccessory(b, token: token, producer: .init(name: "synthetic-1")) }
        let third = Task { [c = try message("C: queued")] in await session.sendAccessory(c, token: token, producer: .init(name: "synthetic-2")) }
        #expect(await eventually { await session.queuedAccessories == 2 })

        switch revocation {
        case .deviceLock: rig.controller.sceneSignal(.protectedDataWillBecomeUnavailable)
        case .background:
            rig.controller.sceneSignal(.didEnterBackground)
            rig.controller.sceneSignal(.didActivate)                         // a new grant at once: B and C carry the old one
            #expect(rig.controller.lifetime?.authorization?.accessoryToken != token)
        case .close: rig.controller.stop()
        case .featureCancel:
            session.accessoryGate.revoke()
            await session.purgeAccessories()
        }
        if revocation != .close { rig.view.cancelInput() }                   // the focus-loss release of the platform
        let secondOutcome = await second.value, thirdOutcome = await third.value
        #expect(secondOutcome == .cancelled && thirdOutcome == .cancelled)
        rig.gate.open()
        #expect(await first.value == .submitted)                             // possibly delivered, never recalled
        #expect(await eventually { await rig.peer.keyEvents(from: mark) == [.init(key: 0x61, down: false)] })

        // At the peer: A, then the release; B and C were never sealed.
        let after = await rig.peer.received.dropFirst(mark)
        let order = after.compactMap { body -> String? in
            if body.first == 0x1F { return (try? ClipboardWire.decode(body)).map { String(decoding: $0[0].flavors[0].data, as: UTF8.self) } }
            return body.first == 4 && body[1] == 0 ? "release" : nil
        }
        #expect(order == ["A: already submitted", "release"])
        #expect(await clipboardTexts(rig.peer).allSatisfy { !$0.hasPrefix("B") && !$0.hasPrefix("C") })
        // Nothing stale on a new generation: a later write with the old token is refused unsent.
        #expect(await session.sendAccessory(try message("D: stale"), token: token, producer: .clipboard) != .submitted)
        await finish(rig)
        #expect(await clipboardTexts(rig.peer).filter { $0.hasPrefix("D") }.isEmpty)
    }

    // MARK: Accessory queue saturation

    @Test func accessorySaturationNeverFailsTheSessionOrDelaysInputForever() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot())
        let session = rig.session, epoch = rig.controller.inputEpoch
        let token = try #require(rig.controller.lifetime?.authorization).accessoryToken

        rig.gate.close()
        let poll = Task { await session.pollCursor() }
        #expect(await eventually { rig.gate.waiting == 1 })
        let bulk = [UInt8](repeating: 0x1F, count: 700 << 10)
        let queued = Task { await session.sendAccessory(bulk, token: token, producer: .init(name: "bulk-1")) }
        #expect(await eventually { await session.queuedAccessories == 1 })
        // Admission refuses, before the writer, what would eat the headroom of input and transitions.
        #expect(await session.sendAccessory([UInt8](repeating: 0x1F, count: 100 << 10), token: token, producer: .init(name: "bulk-2")) == .busy)
        #expect(await session.sendAccessory([0x1F], token: token, producer: .init(name: "bulk-1")) == .busy)
        #expect(await session.sendAccessory([UInt8](repeating: 0x1F, count: HPSSSession.accessoryBudget + 1), token: token,
                                            producer: .init(name: "bulk-3")) == .tooLarge(limit: HPSSSession.accessoryBudget))
        // The bridge reports an oversize clipboard as a limitation.
        let noise = String((0..<(1_400 << 10)).map { _ in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/".randomElement()! })
        pasteboard.copy([[ClipboardFormats.text: Data(noise.utf8)]])
        rig.controller.sendClipboard(pasteboard.pasteControlProviders)
        #expect(await eventually(.seconds(10)) {
            if case .tooLargeToSend = rig.controller.clipboard?.notice { return true } else { return false }
        })

        let down = Task { await session.dispatchInput(.key(0x62, true), epoch: epoch) }
        let up = Task { await session.dispatchInput(.key(0x62, false), epoch: epoch) }
        let release = Task { await session.releaseInputForOverflow(epoch: epoch) }
        let poll2 = Task { await session.pollCursor() }
        #expect(await eventually { await session.pendingWrites >= 5 })   // bulk, down, up, release, poll (+ timer polls)
        #expect(rig.controller.phase == .streaming && rig.controller.evidence?.value("session.failure") == nil)

        rig.gate.open()
        await poll.value; await down.value; await up.value; await poll2.value
        let queuedOutcome = await queued.value, released = await release.value
        #expect(queuedOutcome == .submitted && released)
        #expect(await eventually { await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x62, down: true), .init(key: 0x62, down: false)] })
        #expect(rig.controller.phase == .streaming && rig.controller.session === session)
        #expect(rig.controller.evidence?.value("session.failure") == nil)
        await finish(rig)
    }

    // MARK: File copy through the shared writer and reader

    /// The declaration observed from a Mac: flags 0x52 (bit 0, observe-only, clear), file copy 0x22 accepted.
    static let fileCopyHost: [UInt8] = [0, 0, 0, 0, 0, 0x52, 0xBF, 0xF6, 0xE7, 0x2F, 0xEC]
        + [UInt8](repeating: 0, count: 11) + Array("Mac".utf8)

    private func fileMessages(_ peer: FakeControlPeer, from index: Int = 0) async -> [FileCopyWire.Message] {
        await peer.received.dropFirst(index).filter { $0.first == 0x22 }.compactMap { try? FileCopyWire.Message($0) }
    }

    @Test(arguments: Revocation.allCases)
    func revocationStopsARealFileUploadAndTheReleaseStillCompletes(_ revocation: Revocation) async throws {
        let peers = FakePeerPool(1, serverName: Self.fileCopyHost), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot())
        let session = rig.session
        let files = try #require(rig.controller.files)
        #expect(await eventually { files.macAccepts == true })
        let token = try #require(rig.controller.lifetime?.authorization).accessoryToken

        await session.dispatchInput(.key(0x61, true), epoch: rig.controller.inputEpoch)
        #expect(await eventually { await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x61, down: true)] })
        let mark = await rig.peer.received.count

        // File chunks fill one full-size record each: the first one parks in the network send.
        rig.recordGate.close()
        files.upload([try FileCopyFixture.pickedFile("revoked.bin", FileCopyFixture.bytes(4 * FileCopyWire.chunkSize))])
        #expect(await eventually { rig.recordGate.waiting == 1 })
        #expect(await session.queuedAccessories == 0)                         // one chunk in flight, none queued

        switch revocation {
        case .deviceLock: rig.controller.sceneSignal(.protectedDataWillBecomeUnavailable)
        case .background:
            rig.controller.sceneSignal(.didEnterBackground)
            rig.controller.sceneSignal(.didActivate)                         // a new grant at once: the upload keeps the old one
            #expect(rig.controller.lifetime?.authorization?.accessoryToken != token)
        case .close: rig.controller.stop()
        case .featureCancel:
            session.accessoryGate.revoke()
            await session.purgeAccessories()
        }
        if revocation != .close { rig.view.cancelInput() }
        rig.recordGate.open()                                                // the chunk in flight: possibly delivered, never recalled
        #expect(await eventually { files.transfers.first?.isFinished == true })
        #expect(files.transfers.first?.state == .done(.unconfirmed(cancelled: false)))
        #expect(await eventually { await rig.peer.keyEvents(from: mark) == [.init(key: 0x61, down: false)] })

        // At the peer: the start, totals, record and the chunk in flight; nothing after it but the stop.
        if revocation != .close {
            #expect(await eventually { await fileMessages(rig.peer, from: mark).last?.command == 5 })
        }
        let sent = await fileMessages(rig.peer, from: mark)
        #expect(Array(sent.map(\.command).prefix(4)) == [2, 100, 101, 102])
        #expect(sent.filter { $0.command == 102 }.count == 1 && !sent.contains { $0.command == 104 })
        #expect(Set(sent.map(\.transfer)).count == 1)
        // On close the session may end before the stop is written; the connection's end stops the copy.
        #expect(revocation == .close ? [4, 5].contains(sent.count) : sent.count == 5)
        await finish(rig)
        #expect(await fileMessages(rig.peer, from: mark).filter { $0.command == 102 }.count == 1)
    }

    @Test func fileChunksUnderSaturationNeverFailTheSessionOrDelayInputForever() async throws {
        let peers = FakePeerPool(1, serverName: Self.fileCopyHost), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot())
        let session = rig.session, epoch = rig.controller.inputEpoch
        let files = try #require(rig.controller.files)
        #expect(await eventually { files.macAccepts == true })
        let token = try #require(rig.controller.lifetime?.authorization).accessoryToken

        rig.gate.close()
        let poll = Task { await session.pollCursor() }
        #expect(await eventually { rig.gate.waiting == 1 })
        // Most of the accessory budget is taken: file chunks wait their turn, never past the budget.
        let queued = Task { await session.sendAccessory([UInt8](repeating: 0x1F, count: 700 << 10), token: token, producer: .init(name: "bulk-1")) }
        #expect(await eventually { await session.queuedAccessories == 1 })
        let bytes = FileCopyFixture.bytes(3 * FileCopyWire.chunkSize + 999)
        files.upload([try FileCopyFixture.pickedFile("saturated.bin", bytes)])
        #expect(await eventually { await session.queuedAccessories == 2 })    // the small start is admitted

        let down = Task { await session.dispatchInput(.key(0x62, true), epoch: epoch) }
        let up = Task { await session.dispatchInput(.key(0x62, false), epoch: epoch) }
        let release = Task { await session.releaseInputForOverflow(epoch: epoch) }
        #expect(await eventually { await session.pendingWrites >= 5 })
        #expect(rig.controller.phase == .streaming && rig.controller.evidence?.value("session.failure") == nil)

        rig.gate.open()
        await poll.value; await down.value; await up.value
        let queuedOutcome = await queued.value, released = await release.value
        #expect(queuedOutcome == .submitted && released)
        #expect(await eventually { await rig.peer.keyEvents(from: rig.base) == [.init(key: 0x62, down: true), .init(key: 0x62, down: false)] })
        #expect(await eventually { await fileMessages(rig.peer).last?.command == 104 })
        let bodies = await rig.peer.received.filter { $0.first == 0x22 }
        #expect(bodies.allSatisfy { $0.count <= RecordLayer.maxRecordBody })    // each message complete in one record
        let messages = await fileMessages(rig.peer)
        #expect(messages.filter { $0.command == 102 }.flatMap { $0.body.dropFirst(4) } == bytes)
        #expect(files.transfers.first?.state == .finishing)                     // sent, not yet confirmed
        try await rig.peer.send(FileCopyFixture.receiverDone(transfer: messages[0].transfer, status: 0, name: "saturated.bin"))
        #expect(await eventually { files.transfers.first?.state == .done(.completed(savedName: "saturated.bin")) })
        #expect(rig.controller.phase == .streaming && rig.controller.session === session)
        #expect(rig.controller.evidence?.value("session.failure") == nil)
        await finish(rig)
    }

    @Test func aMacFileArrivesThroughTheRealReaderAndIsPublishedOnlyWhenComplete() async throws {
        let peers = FakePeerPool(1, serverName: Self.fileCopyHost), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot())
        let files = try #require(rig.controller.files)
        #expect(await eventually { files.macAccepts == true })
        let name = "vicinia-test-\(UUID().uuidString).bin"
        let published = FileTransferStorage.shared.downloads.appending(path: name)
        defer { try? FileManager.default.removeItem(at: published) }

        // The Mac's drag is only a selection: nothing is requested until the user asks.
        try await rig.peer.send(FileCopyFixture.drag(3, urls: ["file:///Users/x/\(name)"]))
        #expect(await eventually { files.macSelection?.items.map(\.name) == [name] })
        #expect(await fileMessages(rig.peer).isEmpty)
        #expect(files.downloadMacSelection(try #require(files.macSelection)))
        #expect(await eventually { await fileMessages(rig.peer).first?.command == 1 })
        let t = try #require(await fileMessages(rig.peer).first).transfer
        let data = FileCopyFixture.bytes(150_000)                               // one message across three records
        try await rig.peer.send(FileCopyFixture.itemInfo(transfer: t))
        try await rig.peer.send(FileCopyFixture.newItem(transfer: t, name: name, dataBytes: 150_000))
        try await rig.peer.send(FileCopyFixture.data(transfer: t, data))
        #expect(await eventually { files.transfers.first?.transferred == 150_000 })
        #expect(!FileManager.default.fileExists(atPath: published.path(percentEncoded: false)))   // not before the Mac's end
        try await rig.peer.send(FileCopyFixture.end(transfer: t, status: 0))
        #expect(await eventually { files.transfers.first?.state == .done(.completed(savedName: name)) })
        #expect(try Data(contentsOf: published) == Data(data))
        // A late record of the finished transfer changes nothing.
        try await rig.peer.send(FileCopyFixture.data(transfer: t, [1]))
        try await Task.sleep(for: .milliseconds(100))
        #expect(rig.controller.phase == .streaming && rig.controller.evidence?.value("session.failure") == nil)
        await finish(rig)
    }

    // MARK: Single-session ownership

    @Test func aSecondLiveRequestIsRefusedWithoutSideEffects() async throws {
        let peers = FakePeerPool(2), pasteboard = FakePasteboard(), slot = LiveSessionSlot()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: slot)
        #expect(rig.controller.holdsIdleTimer)

        let defaults = TestDefaults()
        defer { defaults.remove() }
        let (other, otherWiring) = await controller(port: port, pasteboard: pasteboard, slot: slot, defaults: defaults)
        let otherChannel = otherWiring.channel
        other.attach(DesktopView(frame: .zero))
        other.start(source(automatic: true), window: nil)
        #expect(other.phase == .failed && other.session == nil && other.clipboard == nil)
        #expect(other.status.contains("Another Mac session is open"))
        try await Task.sleep(for: .milliseconds(300))
        let otherState = await otherChannel.lastStateDescription
        #expect(host.proofs.all.count == 1 && otherState == "setup")
        // The process-wide idle timer is shared with parallel suites: assert ownership instead.
        #expect(!other.holdsIdleTimer)                                       // never taken, so never reset by stop()
        other.stop()
        #expect(rig.controller.phase == .streaming && slot.isLive)
        await finish(rig)
        #expect(await eventually { !slot.isLive && !slot.isTearingDown })
    }

    @Test func aSuccessorConnectsOnlyAfterThePredecessorsTeardownCompleted() async throws {
        let peers = FakePeerPool(2), pasteboard = FakePasteboard(), slot = LiveSessionSlot()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let first = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: slot)
        await first.session.dispatchInput(.key(0x63, true), epoch: first.controller.inputEpoch)
        #expect(await eventually { await first.peer.keyEvents(from: first.base) == [.init(key: 0x63, down: true)] })

        first.gate.close()                                  // the trusted release parks: teardown cannot complete
        first.controller.stop()
        #expect(slot.isTearingDown && !slot.isLive)

        let defaults = TestDefaults()
        defer { defaults.remove() }
        let (second, secondWiring) = await controller(port: port, pasteboard: pasteboard, slot: slot, defaults: defaults)
        let secondChannel = secondWiring.channel
        let view = DesktopView(frame: .zero)
        second.attach(view)
        Self.landscape(view)
        second.start(source(automatic: false), window: nil)
        #expect(second.phase == .connecting)                // accepted, waiting
        try await Task.sleep(for: .milliseconds(500))
        let secondState = await secondChannel.lastStateDescription
        #expect(second.session == nil && host.proofs.all.count == 1 && secondState == "setup")

        first.gate.open()
        #expect(await eventually { second.session != nil })
        #expect(first.controller.evidence?.value("session.teardown") != nil) // completed before the successor existed
        // Same host and saved identity: the successor binds media and negotiates.
        #expect(await eventually { second.phase == .awaitingRandomAccess })
        #expect(await first.peer.keyEvents(from: first.base).last == .init(key: 0x63, down: false))
        let successor = try #require(second.session)
        await successor.disconnect()
        second.stop()
        await secondChannel.close()
        _ = await eventually(.seconds(3)) { second.evidence?.value("session.teardown") != nil }
        await first.channel.close()
        first.toolbarDefaults.remove()
        #expect(await eventually { !slot.isLive && !slot.isTearingDown })
    }

    // MARK: Paste on the desktop
    // Each test stays well under 10 s of streaming: the fake host sends no
    // media, and the session's media watchdog ends a session after 10 s without.

    /// Longer than two periods of the session's 0.5 s timer.
    private static let quiet: Duration = .milliseconds(1_200)

    private func copy(_ text: String, to pasteboard: FakePasteboard) {
        pasteboard.copy([[ClipboardFormats.text: Data(text.utf8)]])          // another app
    }

    /// The Paste command, as UIKit sends it for ⌘V on a hardware keyboard.
    /// The view follows the controller, as the session view keeps it.
    private func paste(_ rig: Rig) {
        rig.view.pasteBringsClipboard = rig.controller.pasteBringsClipboard
        rig.view.paste(nil)
    }

    /// Texts of the clipboard messages the Mac received, each reassembled from
    /// its records first: a message larger than one record spans several.
    private func texts(_ rig: Rig) async -> [String] {
        var bodies = Array(await rig.peer.received.dropFirst(rig.base))[...]
        var texts: [String] = []
        while let body = bodies.popFirst() {
            guard body.first == 0x1F, let header = try? ClipboardWire.Header(body) else { continue }
            var message = body
            while message.count < ClipboardWire.headerLength + header.compressed, let next = bodies.popFirst() { message += next }
            guard let items = try? ClipboardWire.decode(message),
                  let text = items.first?.flavors.first(where: { $0.type == ClipboardFormats.text }) else { continue }
            texts.append(String(decoding: text.data, as: UTF8.self))
        }
        return texts
    }

    /// What the Mac received since the first grant, in order: a clipboard
    /// message as its text, and every key transition. A message larger than
    /// one record is reassembled first, as in `texts`, so the bytes of its
    /// later records are never read as input.
    enum Arrival: Equatable, Sendable { case clipboard(String), key(UInt32, down: Bool) }
    private func arrivals(_ rig: Rig) async -> [Arrival] {
        var bodies = Array(await rig.peer.received.dropFirst(rig.base))[...]
        var arrivals: [Arrival] = []
        while let body = bodies.popFirst() {
            if body.first == 0x1F, let header = try? ClipboardWire.Header(body) {
                var message = body
                while message.count < ClipboardWire.headerLength + header.compressed, let next = bodies.popFirst() { message += next }
                if let items = try? ClipboardWire.decode(message),
                   let text = items.first?.flavors.first(where: { $0.type == ClipboardFormats.text }) {
                    arrivals.append(.clipboard(String(decoding: text.data, as: UTF8.self)))
                }
                continue
            }
            var offset = 0
            while offset < body.count {
                if body[offset] == 4, offset + 8 <= body.count {
                    let key = body[offset + 4 ..< offset + 8].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                    arrivals.append(.key(key, down: body[offset + 1] != 0))
                    offset += 8
                } else if body[offset] == 0x10, offset + 18 <= body.count {
                    offset += 18
                } else { break }
            }
        }
        return arrivals
    }
    /// The key transitions among them.
    private func keys(_ rig: Rig) async -> [Arrival] { await arrivals(rig).filter { if case .key = $0 { true } else { false } } }
    /// The Mac's paste keystroke when no Command key is held: Command around V.
    private static let chord: [Arrival] = [.key(VirtualModifier.command.keysym, down: true), .key(0x76, down: true),
                                           .key(0x76, down: false), .key(VirtualModifier.command.keysym, down: false)]
    private static func typed(_ key: UInt32) -> [Arrival] { [.key(key, down: true), .key(key, down: false)] }

    /// Runs the main-actor jobs already enqueued (they run in order), without a delay.
    private func drain() async { for _ in 0..<3 { await Task { @MainActor in }.value } }

    /// A paste brings the new copy to the Mac ahead of its own keystroke, and
    /// what is typed after the paste stays behind both. A paste of the
    /// unchanged clipboard is then only the keystroke.
    @Test func aPasteBringsTheNewCopyToTheMacAheadOfItsKeystrokeAndOfLaterInput() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        defer { pasteboard.probe.release() }

        copy("from this device", to: pasteboard)
        pasteboard.probe.hold()                                              // the clipboard is still being read
        paste(rig)
        try #require(await clipboardReached { pasteboard.probe.parkedLoads == 1 })
        rig.view.insertText("x")                                             // typed after the paste
        try await Task.sleep(for: .milliseconds(200))
        #expect(await arrivals(rig).isEmpty)                                 // nothing overtakes the paste
        pasteboard.probe.release()
        let first = [.clipboard("from this device")] + Self.chord + Self.typed(0x78)
        #expect(await eventually { await arrivals(rig) == first })
        #expect(rig.controller.clipboard?.notice == nil)                     // a paste that went through says nothing

        paste(rig)                                                           // unchanged: only the keystroke
        #expect(await eventually { await arrivals(rig) == first + Self.chord })
        #expect(pasteboard.reads == 1 && rig.controller.phase == .streaming)
        await finish(rig)
    }

    /// The Paste key with nothing here to bring over (an empty clipboard, or
    /// content that cannot be shared) is the Mac's own paste: its keystroke
    /// alone, nothing read and nothing sent. A copy made here is then brought
    /// over by the same key.
    @Test func thePasteKeyWithNothingToBringOverIsTheMacsOwnPaste() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        let view = rig.view
        view.pasteBringsClipboard = rig.controller.pasteBringsClipboard

        view.paste(with: pasteboard.pasteControlProviders)                   // an empty clipboard
        #expect(await eventually { await arrivals(rig) == Self.chord })
        pasteboard.copy([["com.adobe.pdf": Data("%PDF-1.7".utf8)]])          // nothing that can be shared
        view.paste(with: pasteboard.pasteControlProviders)
        #expect(await eventually { await arrivals(rig) == Self.chord + Self.chord })
        #expect(rig.controller.clipboard?.notice == nil)
        copy("from this device", to: pasteboard)
        view.paste(with: pasteboard.pasteControlProviders)
        #expect(await eventually { await arrivals(rig) == Self.chord + Self.chord + [.clipboard("from this device")] + Self.chord })
        #expect(pasteboard.reads == 0 && rig.controller.phase == .streaming)  // the control hands the items over: no read
        await finish(rig)
    }

    /// A paste whose clipboard was not brought over sends the Mac no
    /// keystroke: it would paste something else. What is typed next goes
    /// through, and the system paste control still sends.
    @Test func aPasteWhoseTransferFailsSendsNoKeystrokeAndLaterInputStillFlows() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        let controller = rig.controller
        defer { pasteboard.probe.release() }

        copy("unreadable", to: pasteboard)
        pasteboard.probe.fail([ClipboardFormats.text])
        pasteboard.probe.hold()
        paste(rig)                                                           // its keystroke waits for the clipboard
        try #require(await clipboardReached { pasteboard.probe.parkedLoads == 1 })
        rig.view.insertText("x")
        pasteboard.probe.release()
        #expect(await eventually { await arrivals(rig) == Self.typed(0x78) })
        #expect(controller.clipboard?.notice == .unreadableLocal)

        pasteboard.probe.fail([])
        pasteboard.allowsRead = false                                        // the user did not allow the paste
        copy("refused", to: pasteboard)
        paste(rig)
        #expect(controller.clipboard?.notice == .unreadableLocal && pasteboard.reads == 2)
        rig.view.insertText("y")
        #expect(await eventually { await arrivals(rig) == Self.typed(0x78) + Self.typed(0x79) })
        controller.sendClipboard(pasteboard.pasteControlProviders)
        #expect(await eventually { await texts(rig) == ["refused"] })
        #expect(pasteboard.reads == 2 && controller.phase == .streaming)
        await finish(rig)
    }

    /// Nothing but a paste or Send reads the clipboard: not turning automatic
    /// sync on, a copy in another app, a clipboard notification, the session
    /// timer, an activation, or a return from the background or from a lock.
    /// After the end a paste reads nothing either.
    @Test func nothingButAPasteReadsOrSendsTheClipboard() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        copy("before the session", to: pasteboard)
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(),
                                 automatic: false) { controller in
            controller.setClipboardAutomaticSync(true)                       // before the first grant
        }
        let controller = rig.controller
        controller.sceneSignal(.didActivate)
        copy("in another app", to: pasteboard)
        NotificationCenter.default.post(name: UIPasteboard.changedNotification, object: nil)
        controller.sceneSignal(.willDeactivate)                              // Control Center, a system prompt
        controller.sceneSignal(.didActivate)
        controller.sceneSignal(.willDeactivate)
        controller.sceneSignal(.didEnterBackground)
        copy("in the background", to: pasteboard)
        controller.sceneSignal(.willEnterForeground)
        controller.sceneSignal(.didActivate)
        controller.sceneSignal(.willDeactivate)
        controller.sceneSignal(.protectedDataWillBecomeUnavailable)          // locked from the session
        controller.sceneSignal(.didEnterBackground)
        copy("while locked", to: pasteboard)
        controller.sceneSignal(.protectedDataDidBecomeAvailable)
        controller.sceneSignal(.willEnterForeground)
        controller.sceneSignal(.didActivate)
        #expect(controller.clipboard?.isAuthorized == true && controller.pasteBringsClipboard)
        try await Task.sleep(for: Self.quiet)
        #expect(await texts(rig).isEmpty && pasteboard.reads == 0)
        paste(rig)
        #expect(await eventually { await texts(rig) == ["while locked"] })
        #expect(pasteboard.reads == 1 && controller.phase == .streaming)
        await finish(rig)

        copy("after the end", to: pasteboard)
        NotificationCenter.default.post(name: UIPasteboard.changedNotification, object: nil)
        controller.sceneSignal(.didActivate)
        #expect(!controller.pasteBringsClipboard)
        paste(rig)
        await drain()
        #expect(await texts(rig) == ["while locked"] && pasteboard.reads == 1)
    }

    /// Share Clipboard off: a paste brings nothing over and ⌘V is two keys
    /// like any other shortcut; the paste control still sends. Turned on, a
    /// paste of what was already sent is only its keystroke and a later copy
    /// is brought over.
    @Test func withSyncAutomaticallyOffAPasteBringsNothingAndSendStillWorks() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: false)
        let controller = rig.controller, view = rig.view

        copy("not automatic", to: pasteboard)
        #expect(!controller.pasteBringsClipboard)
        paste(rig)                                                           // not the Paste command here: nothing
        #expect(view.keyCommands == nil && !view.pastes(characters: "v", modifiers: .command))
        await drain()
        #expect(await arrivals(rig).isEmpty && pasteboard.reads == 0)
        controller.sendClipboard(pasteboard.pasteControlProviders)          // the system paste control
        #expect(await eventually { await texts(rig) == ["not automatic"] })
        #expect(pasteboard.reads == 0)

        controller.setClipboardAutomaticSync(true)
        #expect(controller.pasteBringsClipboard)
        paste(rig)                                                           // already sent: only the keystroke
        #expect(await eventually { await arrivals(rig) == [.clipboard("not automatic")] + Self.chord })
        #expect(pasteboard.reads == 0 && view.pastes(characters: "v", modifiers: .command))
        copy("after turning it on", to: pasteboard)
        paste(rig)
        #expect(await eventually { await texts(rig) == ["not automatic", "after turning it on"] })
        #expect(pasteboard.reads == 1)

        controller.setClipboardAutomaticSync(false)
        #expect(!controller.pasteBringsClipboard)
        await finish(rig)
    }

    /// Every session starts from nothing: what an earlier session sent is
    /// read and sent again by the first paste of the next one.
    @Test func aNewSessionRemembersNothingOfWhatTheLastOneSent() async throws {
        let peers = FakePeerPool(2), pasteboard = FakePasteboard()
        copy("copied once", to: pasteboard)
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let first = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        paste(first)
        #expect(await eventually { await texts(first) == ["copied once"] })
        paste(first)
        #expect(await eventually { await arrivals(first) == [.clipboard("copied once")] + Self.chord + Self.chord })
        #expect(pasteboard.reads == 1)
        await finish(first)

        try? HostKeyPinStore.forget(host: Self.pinHost)                      // first use again, as the first time
        let second = try await live(port: port, peers: peers, peerIndex: 1, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        paste(second)
        #expect(await eventually { await arrivals(second) == [.clipboard("copied once")] + Self.chord })
        #expect(pasteboard.reads == 2)
        await finish(second)
    }

    /// A Mac copy written here is pasted without being read or sent back,
    /// whatever the change count does; a later copy made here is brought over.
    @Test func aMacCopyAppliedHereIsPastedWithoutBeingSentBack() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)

        try await rig.peer.send(Self.pasteboardChanged)                    // the Mac copied
        #expect(await eventually { await rig.peer.received.dropFirst(rig.base).contains(ClipboardWire.request) })
        try await rig.peer.send(ClipboardFixture.message(archive: ClipboardFixture.archive([ClipboardFixture.macText("from the Mac")])))
        #expect(await eventually { pasteboard.items == [[ClipboardFormats.text: Data("from the Mac".utf8)]] })
        #expect(pasteboard.writes == 1)
        pasteboard.advanceChangeCount(by: 2)                                 // the count moves on without a copy
        paste(rig)
        #expect(await eventually { await arrivals(rig) == Self.chord })
        #expect(pasteboard.reads == 0)
        copy("later, on this device", to: pasteboard)
        paste(rig)
        #expect(await eventually { await arrivals(rig) == Self.chord + [.clipboard("later, on this device")] + Self.chord })
        #expect(pasteboard.reads == 1)
        await finish(rig)
    }

    /// A pasteboard that counts every time it is looked at or written.
    @MainActor private final class WatchedPasteboard: LocalPasteboard {
        let board = FakePasteboard()
        private(set) var looks = 0
        var changeCount: Int { looks += 1; return board.changeCount }
        var mayHaveShareableContent: Bool { looks += 1; return board.mayHaveShareableContent }
        var holdsMacContent: Bool { looks += 1; return board.holdsMacContent }
        func itemProviders() -> [NSItemProvider] { looks += 1; return board.itemProviders() }
        func write(_ items: [ClipboardItem]) { looks += 1; board.write(items) }
    }

    /// The Mac copies while the session's scene is in the background and the
    /// session goes on. Nothing is granted there: this device's clipboard is
    /// not looked at and the Mac is asked for nothing. This device still
    /// holds the Mac's earlier copy, so nothing was copied here meanwhile,
    /// whatever the change count did: once the scene is active again the new
    /// copy is fetched, and a paste pastes it without a read.
    @Test func aMacCopyAnnouncedInTheBackgroundIsFetchedOnceTheSceneIsActive() async throws {
        let peers = FakePeerPool(1), watched = WatchedPasteboard(), pasteboard = watched.board
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: watched, slot: LiveSessionSlot(), automatic: true)
        let controller = rig.controller
        func requests() async -> Int { await rig.peer.received.dropFirst(rig.base).filter { $0 == ClipboardWire.request }.count }

        try await rig.peer.send(Self.pasteboardChanged)                    // the Mac copied
        #expect(await eventually { await requests() == 1 })
        try await rig.peer.send(ClipboardFixture.message(archive: ClipboardFixture.archive([ClipboardFixture.macText("first")])))
        #expect(await eventually { pasteboard.items == [[ClipboardFormats.text: Data("first".utf8)]] })

        controller.sceneSignal(.willDeactivate)
        controller.sceneSignal(.didEnterBackground)
        try #require(controller.clipboard?.isAuthorized == false && controller.phase == .streaming)
        let looks = watched.looks
        try await rig.peer.send(Self.pasteboardChanged)                    // the Mac copied again
        try await Task.sleep(for: Self.quiet)
        #expect(watched.looks == looks)
        #expect(await requests() == 1)
        pasteboard.advanceChangeCount(by: 2)                                 // the count moves on without a copy
        controller.sceneSignal(.willEnterForeground)
        #expect(watched.looks == looks)                                      // not yet active: nothing is granted
        controller.sceneSignal(.didActivate)
        #expect(await eventually { await requests() == 2 })
        try await rig.peer.send(ClipboardFixture.message(archive: ClipboardFixture.archive([ClipboardFixture.macText("second")])))
        #expect(await eventually { pasteboard.items == [[ClipboardFormats.text: Data("second".utf8)]] })
        #expect(pasteboard.writes == 2)
        paste(rig)
        #expect(await eventually { await arrivals(rig) == Self.chord })
        #expect(pasteboard.reads == 0)
        await finish(rig)
    }

    /// The Mac copies while the session's scene is in the background, and
    /// something is copied on this device, in another app, before the scene
    /// is active again. Which copy is the later one cannot be known: the
    /// Mac's is not fetched over this device's, which is neither sent nor
    /// pasted over the Mac's unasked. The paste says that the Mac's
    /// clipboard may be newer, and pasted again it pastes the Mac's.
    @Test func aMacCopyAnnouncedInTheBackgroundIsNotFetchedOverACopyMadeHereMeanwhile() async throws {
        let peers = FakePeerPool(1), watched = WatchedPasteboard(), pasteboard = watched.board
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: watched, slot: LiveSessionSlot(), automatic: true)
        let controller = rig.controller

        controller.sceneSignal(.willDeactivate)
        controller.sceneSignal(.didEnterBackground)
        try #require(controller.clipboard?.isAuthorized == false && controller.phase == .streaming)
        let looks = watched.looks
        try await rig.peer.send(Self.pasteboardChanged)                    // the Mac copied
        try await Task.sleep(for: Self.quiet)
        #expect(watched.looks == looks)
        copy("copied in another app", to: pasteboard)
        controller.sceneSignal(.willEnterForeground)
        controller.sceneSignal(.didActivate)
        try #require(controller.clipboard?.isAuthorized == true)
        try await Task.sleep(for: Self.quiet)
        #expect(!(await rig.peer.received.dropFirst(rig.base).contains(ClipboardWire.request)))
        #expect(pasteboard.writes == 0 && pasteboard.reads == 0)
        #expect(pasteboard.items == [[ClipboardFormats.text: Data("copied in another app".utf8)]])

        paste(rig)
        #expect(await eventually { controller.clipboard?.notice == .macMayBeNewer })
        #expect(pasteboard.reads == 1)
        #expect(await arrivals(rig).isEmpty)                                 // nothing sent, nothing pasted
        paste(rig)
        #expect(await eventually { await arrivals(rig) == Self.chord })      // the Mac's own clipboard
        #expect(pasteboard.reads == 1 && pasteboard.writes == 0)
        await finish(rig)
    }

    /// One transfer at a time: a paste made while another copy is still in
    /// flight is refused without a read or a keystroke; the first one pastes
    /// once its copy is handed to the network.
    @Test func aPasteDuringAnotherTransferIsRefusedAndTheFirstStillPastes() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)

        rig.bulkGate.close()                                                 // parks network sends of 64 KiB or more
        let large = Self.bulkText()
        copy(large, to: pasteboard)
        paste(rig)
        #expect(await eventually(.seconds(3)) { rig.bulkGate.waiting == 1 })   // handed to the network, still in flight
        #expect(pasteboard.reads == 1)
        copy("newer", to: pasteboard)
        paste(rig)
        #expect(rig.controller.clipboard?.notice == .busy && pasteboard.reads == 1)
        #expect(await keys(rig).isEmpty)                                     // nothing pasted yet
        rig.bulkGate.open()
        #expect(await eventually(.seconds(3)) { await texts(rig) == [large] })
        #expect(await eventually { await keys(rig) == Self.chord })
        paste(rig)
        #expect(await eventually(.seconds(3)) { await texts(rig) == [large, "newer"] })
        #expect(await eventually { await keys(rig) == Self.chord + Self.chord })
        #expect(pasteboard.reads == 2)
        await finish(rig)
    }

    /// A synthetic text that stays above one bulk network send when compressed.
    private static func bulkText() -> String {
        String((0..<120_000).map { _ in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/".randomElement()! })
    }

    enum InFlight: String, CaseIterable, Sendable { case background, deviceLock, close, syncOff }

    /// A clipboard already handed to the network when the session is revoked
    /// or closed still arrives, but its paste does not follow it: no key of
    /// the paste reaches the Mac, at the boundary or once input is open
    /// again. Turning Share Clipboard off revokes nothing: the paste
    /// follows its clipboard.
    @Test(arguments: InFlight.allCases)
    func aPasteFollowsAClipboardInFlightOnlyWhileItsSessionIsNotRevoked(_ crossing: InFlight) async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        let controller = rig.controller

        rig.bulkGate.close()                                                 // parks network sends of 64 KiB or more
        let large = Self.bulkText()
        copy(large, to: pasteboard)
        paste(rig)
        try #require(await eventually(.seconds(3)) { rig.bulkGate.waiting == 1 })   // handed to the network, still in flight
        switch crossing {
        case .background:
            controller.sceneSignal(.didEnterBackground)
            controller.sceneSignal(.willEnterForeground)
            controller.sceneSignal(.didActivate)                             // back at once, under a new grant
        case .deviceLock:
            controller.sceneSignal(.protectedDataWillBecomeUnavailable)
            controller.sceneSignal(.protectedDataDidBecomeAvailable)
            controller.sceneSignal(.didActivate)
        case .close: controller.stop()
        case .syncOff: controller.setClipboardAutomaticSync(false)
        }
        rig.bulkGate.open()
        switch crossing {
        case .syncOff:
            #expect(await eventually(.seconds(3)) { await texts(rig) == [large] })
            #expect(await eventually { await keys(rig) == Self.chord })
            #expect(controller.clipboard?.notice == nil && !controller.pasteBringsClipboard)
        case .background, .deviceLock:
            #expect(await eventually(.seconds(3)) { await texts(rig) == [large] })   // possibly delivered, never recalled
            #expect(await eventually { controller.clipboard?.isAuthorized == true && controller.clipboard?.isSending == false })
            await drain()
            rig.view.insertText("x")                                         // input is open again: nothing of the paste precedes this
            #expect(await eventually { await keys(rig).last == .key(0x78, down: false) })
            #expect(await keys(rig) == Self.typed(0x78))
        case .close:
            _ = await eventually(.seconds(3)) { controller.evidence?.value("session.teardown") != nil }
            #expect(await keys(rig).isEmpty)
        }
        await finish(rig)
    }

    /// ⌘ of ⌘V, held on the hardware keyboard and so on the Mac, and a paste
    /// whose clipboard is still being read: its keystroke waits in the queue.
    private func pasteWithCommandHeldAndTheReadParked(_ rig: Rig, _ pasteboard: FakePasteboard) async throws {
        rig.view.keyDown(.keyboardLeftGUI, symbol: Self.command)
        copy("from this device", to: pasteboard)
        pasteboard.probe.hold()
        paste(rig)
        try #require(await clipboardReached { pasteboard.probe.parkedLoads == 1 })
    }
    private static let command: UInt32 = 0xffeb
    private static let commandReleased: [Arrival] = [.key(command, down: true), .key(command, down: false)]

    /// A reset of input while a paste waits for its clipboard is not held up
    /// behind it: what the Mac holds is released at once and later input
    /// flows. The paste's keystroke never follows, though its clipboard
    /// still arrives.
    @Test func aResetOfInputDuringAPasteIsNotHeldUpAndDropsItsKeystroke() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        defer { pasteboard.probe.release() }

        try await pasteWithCommandHeldAndTheReadParked(rig, pasteboard)
        rig.view.cancelInput()                                               // focus lost
        rig.view.insertText("x")
        #expect(await eventually(.seconds(2)) { await arrivals(rig) == Self.commandReleased + Self.typed(0x78) })
        #expect(pasteboard.probe.parkedLoads == 1 && rig.controller.clipboard?.isSending == true)   // the read is still held
        pasteboard.probe.release()
        let sent = Self.commandReleased + Self.typed(0x78) + [.clipboard("from this device")]      // not taken back
        #expect(await eventually { await arrivals(rig) == sent })
        await drain()
        rig.view.insertText("y")                                             // behind anything the paste could still send
        #expect(await eventually { await arrivals(rig) == sent + Self.typed(0x79) })
        #expect(rig.controller.phase == .streaming)
        await finish(rig)
    }

    /// Input that overflows its queue while a paste waits for its clipboard
    /// recovers at once, with its trusted release: neither waits for the
    /// transfer. The paste's keystroke is gone with the rest of the queue.
    @Test func anOverflowOfInputDuringAPasteRecoversAtOnceAndDropsItsKeystroke() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        let controller = rig.controller
        defer { pasteboard.probe.release() }

        try await pasteWithCommandHeldAndTheReadParked(rig, pasteboard)
        for _ in 0..<300 { controller.escape() }                             // one main-actor turn: more than the queue takes
        #expect(controller.inputOverflowNotice == .recovering && !controller.inputReady)
        #expect(await eventually(.seconds(2)) { controller.inputOverflowNotice == .recovered && controller.inputReady })
        #expect(pasteboard.probe.parkedLoads == 1 && controller.clipboard?.isSending == true)      // the read is still held
        #expect(await eventually { await arrivals(rig) == Self.commandReleased })                  // released by the recovery
        pasteboard.probe.release()
        let sent = Self.commandReleased + [.clipboard("from this device")]
        #expect(await eventually { await arrivals(rig) == sent })
        await drain()
        rig.view.insertText("x")
        #expect(await eventually { await arrivals(rig) == sent + Self.typed(0x78) })
        #expect(controller.phase == .streaming)
        await finish(rig)
    }

    /// A paste's keys still queued behind a slow connection are not sent once
    /// input is reset or the scene revoked, though the paste was allowed; a
    /// key typed before them goes as before. `reset` false: the scene is
    /// revoked and the view's release does not reach the queue, so nothing
    /// removes the keys before their turn comes.
    @Test(arguments: [true, false])
    func aPastesKeysStillQueuedAtAResetOrARevocationAreNotSent(_ reset: Bool) async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        let controller = rig.controller

        copy("already sent", to: pasteboard)
        paste(rig)
        let first = [.clipboard("already sent")] + Self.chord
        try #require(await eventually { await arrivals(rig) == first })
        pasteboard.advanceChangeCount(by: 1)                                 // the count moves without a copy: the next paste reads
        rig.gate.close()                                                     // the connection stalls
        rig.view.insertText("a")
        try #require(await eventually { rig.gate.waiting == 1 })             // its key-down is in flight, its key-up queued
        paste(rig)                                                           // read, found already sent: allowed without a transfer
        try #require(await eventually { pasteboard.reads == 2 && controller.clipboard?.isSending == false })
        await drain()                                                        // the paste's keys are allowed, and still queued
        if reset {
            rig.view.cancelInput()                                           // focus lost
        } else {
            rig.view.onInput = nil
            controller.sceneSignal(.didEnterBackground)
        }
        rig.gate.open()
        await controller.inputTask?.value
        #expect(await eventually { await arrivals(rig) == first + Self.typed(0x61) })
        try await Task.sleep(for: .milliseconds(200))
        #expect(await arrivals(rig) == first + Self.typed(0x61))
        await finish(rig)
    }

    /// Scroll momentum that a paste's first key stops is ended on the Mac
    /// whatever becomes of the paste: its end does not wait for the
    /// clipboard, and is sent when the transfer fails and the keys are dropped.
    @Test func momentumStoppedByAPasteIsEndedOnTheMacWhenThePasteFails() async throws {
        let peers = FakePeerPool(1, serverName: ServerNameFixtures.precision), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot(), automatic: true)
        let view = rig.view
        /// Momentum phases of the scroll-wheel events the Mac received: 1 began, 2 changed, 3 ended.
        func momentum() async -> [UInt32] {
            await rig.peer.precisionEvents(from: rig.base).filter { ScrollWireReader.subtype($0) == 11 }
                .map { ScrollWireReader.u32($0, 42) }.filter { $0 != 0 }
        }

        // Two fingers flick and lift: the scroll carries on as momentum, on the Mac too.
        let uptime = TestUptime()
        view.uptime = { uptime.now }
        let pan = FingerPanSample()
        pan.fingers = FingerSet([CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 300)])
        let touches = [land(view, pan.fingers, 0), land(view, pan.fingers, 1)]
        pan.send(to: view, .began, CGPoint(x: 0, y: -5))
        for _ in 0..<6 { uptime.now += 1.0 / 120; pan.send(to: view, .changed, CGPoint(x: 0, y: -10)) }
        pan.send(to: view, .ended, touches: 0)
        touches.forEach { $0.touchPhase = .ended }
        uptime.now += 1.0 / 60
        view.advanceMomentum()
        try #require(await eventually { await momentum() == [1] })

        copy("unreadable", to: pasteboard)
        pasteboard.probe.fail([ClipboardFormats.text])
        paste(rig)                                                           // its first key stops the momentum
        #expect(await eventually { rig.controller.clipboard?.notice == .unreadableLocal })
        #expect(await eventually { await momentum() == [1, 3] })
        #expect(await rig.peer.keyEvents(from: rig.base).isEmpty)            // nothing was pasted
        await finish(rig)
    }

    enum ClipboardBoundary: Sendable { case inactive, background, lock, disconnect, failure, close }

    @Test(arguments: [ClipboardBoundary.inactive, .background, .lock, .disconnect, .failure, .close])
    func clipboardReadRespectsTheSessionBoundary(_ boundary: ClipboardBoundary) async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard,
                                 slot: LiveSessionSlot(), automatic: true)
        let controller = rig.controller
        defer { controller.stop(); pasteboard.probe.release() }
        let bridge = try #require(controller.clipboard)
        controller.sceneSignal(.didActivate)
        pasteboard.probe.hold()
        copy("old provider", to: pasteboard)
        paste(rig)
        try #require(await clipboardReached { pasteboard.probe.parkedLoads == 1 })
        controller.sceneSignal(.willDeactivate)
        switch boundary {
        case .inactive:
            #expect(bridge.isAuthorized && bridge.isSending)
            pasteboard.probe.release()
            #expect(await eventually { await arrivals(rig) == [.clipboard("old provider")] + Self.chord })
        case .background, .lock:
            if boundary == .background {
                controller.sceneSignal(.didEnterBackground)
            } else {
                controller.sceneSignal(.protectedDataWillBecomeUnavailable)
            }
            #expect(!bridge.isAuthorized && !bridge.isSending)
            if boundary == .background {
                controller.sceneSignal(.willEnterForeground)
            } else {
                controller.sceneSignal(.protectedDataDidBecomeAvailable)
            }
            controller.sceneSignal(.didActivate)
            try #require(bridge.isAuthorized)
            controller.sendClipboard(pasteboard.pasteControlProviders)
            try #require(await clipboardReached { pasteboard.probe.parkedLoads == 2 })
            #expect(bridge.isSending && pasteboard.reads == 1)
            pasteboard.probe.release()
            #expect(await eventually { await texts(rig) == ["old provider"] && bridge.notice == .sentToMac })
            // The paste abandoned at the boundary never reaches the Mac as a keystroke.
            #expect(await rig.peer.keyEvents(from: rig.base).allSatisfy { $0.key != 0x76 })
        case .disconnect, .failure, .close:
            if boundary == .disconnect {
                await rig.session.disconnect()
            } else if boundary == .failure {
                let token = try #require(controller.lifetime?.authorization).accessoryToken
                rig.fault.arm(minimumBytes: 64 << 10)
                let outcome = await rig.session.sendAccessory([UInt8](repeating: 0x1F, count: 100 << 10),
                                                              token: token, producer: .clipboard)
                #expect(outcome == .failed)
            } else {
                controller.stop()
            }
            #expect(await clipboardReached { !bridge.isAuthorized && !bridge.isSending })
            pasteboard.probe.release()
            await drain()
            #expect(await texts(rig).isEmpty)
        }
        await finish(rig)
    }

    // MARK: Accessory budget and terminal write failures

    @Test func anAccessoryWriteInFlightStillCountsAgainstTheAccessoryBudget() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot())
        let session = rig.session
        let token = try #require(rig.controller.lifetime?.authorization).accessoryToken
        rig.bulkGate.close()
        let first = Task { await session.sendAccessory([UInt8](repeating: 0x1F, count: 700 << 10), token: token, producer: .init(name: "bulk-1")) }
        #expect(await eventually { rig.bulkGate.waiting == 1 })             // sealed, out of the queue, in the network send
        #expect(await session.queuedAccessories == 0)
        // 700 KiB in flight + 100 KiB is over the 768 KiB budget, although the queue is empty.
        let second = Task { await session.sendAccessory([UInt8](repeating: 0x1F, count: 100 << 10), token: token, producer: .init(name: "bulk-2")) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(await session.queuedAccessories == 0)                        // never admitted behind it
        rig.bulkGate.open()
        #expect(await first.value == .submitted)
        #expect(await second.value == .busy)
        #expect(await session.sendAccessory([UInt8](repeating: 0x1F, count: 100 << 10), token: token, producer: .init(name: "bulk-2")) == .submitted)
        #expect(rig.controller.phase == .streaming && rig.controller.evidence?.value("session.failure") == nil)
        await finish(rig)
    }

    @Test func aFailedAccessoryWriteTakesTheSessionFailurePathButAdmissionRefusalsDoNot() async throws {
        let peers = FakePeerPool(1), pasteboard = FakePasteboard()
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let rig = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: LiveSessionSlot())
        let session = rig.session
        let token = try #require(rig.controller.lifetime?.authorization).accessoryToken
        // Admission refusals are limitations, never failures.
        #expect(await session.sendAccessory([UInt8](repeating: 0x1F, count: HPSSSession.accessoryBudget + 1), token: token,
                                            producer: .clipboard) == .tooLarge(limit: HPSSSession.accessoryBudget))
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.controller.phase == .streaming && rig.controller.evidence?.value("session.failure") == nil)
        // A failed network handoff of a sealed accessory record, with the read side still up: terminal.
        rig.fault.arm(minimumBytes: 64 << 10)
        let outcome = await session.sendAccessory([UInt8](repeating: 0x1F, count: 100 << 10), token: token, producer: .clipboard)
        #expect(outcome == .failed)
        #expect(await eventually { rig.controller.phase == .failed })
        #expect(rig.controller.evidence?.value("session.failure")?.contains("injected write fault") == true)
        #expect(!rig.controller.holdsIdleTimer)                               // the lost session lets the screen sleep before Close
        await finish(rig)
    }

    // MARK: Ownership at the session boundary

    @Test func aStartupFailureBeforeAnySessionReleasesTheSlotAtOnce() async throws {
        let slot = LiveSessionSlot(), pasteboard = FakePasteboard(), defaults = TestDefaults()
        defer { defaults.remove() }
        let (controller, wiring) = await controller(port: 9, pasteboard: pasteboard, slot: slot, defaults: defaults)
        controller.attach(DesktopView(frame: .zero))                          // no geometry: display setup fails
        controller.start(source(automatic: false), window: nil)
        #expect(slot.isLive)
        #expect(await eventually { controller.phase == .failed })
        #expect(controller.session == nil && controller.status.contains("Display setup is unavailable"))
        #expect(!slot.isLive && !slot.isTearingDown)                          // without waiting for Close
        let next = try #require(slot.claim())
        slot.finish(next)
        controller.stop()
        await wiring.channel.close()
    }

    /// An ended session shows only its end. Progress that reaches the
    /// controller late, from a step still in flight when the session failed or
    /// was closed, changes nothing of what is shown and offered.
    @Test(arguments: [false, true])
    func progressReportedAfterTheEndChangesNothing(_ closed: Bool) async throws {
        let slot = LiveSessionSlot(), pasteboard = FakePasteboard(), defaults = TestDefaults()
        defer { defaults.remove() }
        let (controller, wiring) = await controller(port: 9, pasteboard: pasteboard, slot: slot, defaults: defaults)
        controller.start(source(automatic: false), window: nil)       // no view: display setup fails
        if closed { controller.stop() } else { #expect(await eventually { controller.phase == .failed }) }
        let phase = controller.phase, title = controller.terminalTitle, progress = controller.connectionProgress
        let status = controller.status
        #expect(controller.hasEnded && (closed || title == "Session failed"))
        let progressing: [SessionPhase] = [.connecting, .rfbHandshake, .authenticating, .encryptedControl, .virtualDisplayReady,
                                           .awaitingMediaInit, .mediaNegotiating, .awaitingRandomAccess, .streaming,
                                           .resizing, .hostReconfiguring]
        for late in progressing {
            controller.phaseChanged(late)
            #expect(controller.phase == phase && controller.terminalTitle == title && controller.connectionProgress == progress
                    && controller.status == status && controller.hasEnded && !controller.hasPresentedDesktop,
                    "after a late \(late.rawValue)")
        }
        controller.stop()
        await wiring.channel.close()
    }

    /// A session keeps the screen awake only until it ends, by itself or by
    /// Close, whichever comes first. One that failed lets the screen sleep
    /// while its failure is still shown, and closing it later, more than
    /// once, never undoes the setting of the session that came after it.
    @Test func aFailedSessionLetsTheScreenSleepAndNeverUndoesItsSuccessorsSetting() async throws {
        let slot = LiveSessionSlot(), pasteboard = FakePasteboard(), defaults = TestDefaults()
        defer { defaults.remove() }
        let (failed, wiringA) = await controller(port: 9, pasteboard: pasteboard, slot: slot, defaults: defaults)
        let (successor, wiringB) = await controller(port: 9, pasteboard: pasteboard, slot: slot, defaults: defaults)
        failed.start(source(automatic: false), window: nil)                   // no view, so no geometry: display setup fails
        #expect(failed.holdsIdleTimer)
        #expect(await eventually { failed.phase == .failed })
        // The setting is the app's, shared with parallel suites: nothing is awaited from here to the last check of it.
        #expect(!failed.holdsIdleTimer)                                       // its failure is still shown
        successor.start(source(automatic: false), window: nil)
        #expect(successor.phase == .connecting && successor.holdsIdleTimer && UIApplication.shared.isIdleTimerDisabled)
        failed.stop()
        failed.stop()
        #expect(successor.holdsIdleTimer && UIApplication.shared.isIdleTimerDisabled)
        successor.stop()
        #expect(!successor.holdsIdleTimer && !UIApplication.shared.isIdleTimerDisabled)
        for wiring in [wiringA, wiringB] { await wiring.channel.close() }
    }

    /// Two sessions that both keep the screen awake, as when one's end freed
    /// the single session before its own controller heard of it: only the
    /// one that took the setting last gives it back.
    @Test func onlyTheSessionThatLastKeptTheScreenAwakeLetsItSleep() async throws {
        let pasteboard = FakePasteboard(), defaults = TestDefaults()
        defer { defaults.remove() }
        let (earlier, wiringA) = await controller(port: 9, pasteboard: pasteboard, slot: LiveSessionSlot(), defaults: defaults)
        let (later, wiringB) = await controller(port: 9, pasteboard: pasteboard, slot: LiveSessionSlot(), defaults: defaults)
        // Nothing is awaited from here to the last check of the app's setting.
        earlier.start(source(automatic: false), window: nil)
        later.start(source(automatic: false), window: nil)
        #expect(earlier.holdsIdleTimer && later.holdsIdleTimer)
        earlier.stop()
        #expect(!earlier.holdsIdleTimer && later.holdsIdleTimer && UIApplication.shared.isIdleTimerDisabled)
        later.stop()
        #expect(!later.holdsIdleTimer && !UIApplication.shared.isIdleTimerDisabled)
        for wiring in [wiringA, wiringB] { await wiring.channel.close() }
    }

    @Test func aSuccessorGivesUpExplicitlyWhenThePredecessorsTeardownDoesNotComplete() async throws {
        let peers = FakePeerPool(2), pasteboard = FakePasteboard(), slot = LiveSessionSlot(predecessorTimeout: .milliseconds(600))
        let (host, port) = try await host(peers: peers)
        defer { host.stop(); try? HostKeyPinStore.forget(host: Self.pinHost) }
        let first = try await live(port: port, peers: peers, peerIndex: 0, pasteboard: pasteboard, slot: slot)
        await first.session.dispatchInput(.key(0x64, true), epoch: first.controller.inputEpoch)
        #expect(await eventually { await first.peer.keyEvents(from: first.base) == [.init(key: 0x64, down: true)] })
        first.gate.close()                                                    // the trusted release parks: teardown cannot complete
        first.controller.stop()
        #expect(slot.isTearingDown && !slot.isLive)

        let defaults = TestDefaults()
        defer { defaults.remove() }
        let (second, secondWiring) = await controller(port: port, pasteboard: pasteboard, slot: slot, defaults: defaults)
        let view = DesktopView(frame: .zero)
        second.attach(view)
        Self.landscape(view)
        second.start(source(automatic: false), window: nil)
        #expect(await eventually(.seconds(5)) { second.phase == .failed })
        #expect(second.status.contains("still closing") && second.session == nil && host.proofs.all.count == 1)
        #expect(!slot.isLive && slot.isTearingDown)                           // its own claim released; the predecessor still owns the ports
        // A wait closed before it ends returns at once and frees its claim.
        let (third, thirdWiring) = await controller(port: port, pasteboard: pasteboard, slot: slot, defaults: defaults)
        let thirdView = DesktopView(frame: .zero)
        third.attach(thirdView)
        Self.landscape(thirdView)
        third.start(source(automatic: false), window: nil)
        #expect(slot.isLive)
        third.stop()
        #expect(!slot.isLive)

        first.gate.open()
        #expect(await eventually { !slot.isTearingDown })
        second.stop()
        await secondWiring.channel.close()
        await thirdWiring.channel.close()
        _ = await eventually(.seconds(3)) { first.controller.evidence?.value("session.teardown") != nil }
        await first.channel.close()
        first.toolbarDefaults.remove()
    }

    @Test func theSessionBoundaryAdoptsOnlyAClaimTheSlotStillHolds() async throws {
        let slot = LiveSessionSlot(), pasteboard = FakePasteboard(), defaults = TestDefaults()
        defer { defaults.remove() }
        // Reserved where the request was made: adopted, not claimed again.
        let reserved = try #require(slot.claim())
        let (adopting, wiringA) = await controller(port: 9, pasteboard: pasteboard, slot: slot, defaults: defaults)
        adopting.attach(DesktopView(frame: .zero))
        adopting.start(source(automatic: false, claim: reserved), window: nil)
        #expect(adopting.phase == .connecting && adopting.holdsIdleTimer && slot.holds(reserved))
        adopting.stop()
        #expect(!slot.isLive && !slot.isTearingDown)                          // no session was created: released at once
        // A claim the slot no longer holds is refused at the boundary, before any side effect.
        let stale = try #require(slot.claim())
        slot.finish(stale)
        let (refused, wiringB) = await controller(port: 9, pasteboard: pasteboard, slot: slot, defaults: defaults)
        refused.attach(DesktopView(frame: .zero))
        refused.start(source(automatic: false, claim: stale), window: nil)
        #expect(refused.phase == .failed && !refused.holdsIdleTimer && refused.session == nil && refused.clipboard == nil)
        #expect(!slot.isLive)
        refused.stop()
        // A reserved request whose view closed before it started gives its claim back.
        let early = try #require(slot.claim())
        let (closed, wiringC) = await controller(port: 9, pasteboard: pasteboard, slot: slot, defaults: defaults)
        closed.stop()
        closed.start(source(automatic: false, claim: early), window: nil)
        #expect(!slot.isLive && !slot.isTearingDown)
        for wiring in [wiringA, wiringB, wiringC] { await wiring.channel.close() }
    }

    @Test func requestsAreReservedInTheirOwnWindowBeforeAnySideEffect() throws {
        // The app's controllers and requests share one owner.
        #expect(SessionController().slot === LiveSessionSlot.shared)
        let slot = LiveSessionSlot()
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let requesting = UIWindow(windowScene: scene), other = UIWindow(windowScene: scene)
        requesting.rootViewController = UIViewController()
        other.rootViewController = UIViewController()
        defer { requesting.windowScene = nil; other.windowScene = nil }
        // The presenter is the requesting window's own, never another one's.
        #expect(SessionPresenter.presenter(in: requesting) === requesting.rootViewController)
        #expect(SessionPresenter.presenter(in: other) === other.rootViewController)
        #expect(SessionPresenter.presenter(in: nil) == nil)
        guard case .reserved(let first) = RootView.reserveLiveSession(in: requesting, slot: slot) else {
            Issue.record("the first request must be reserved"); return
        }
        #expect(slot.holds(first))
        guard case .refused(let reason) = RootView.reserveLiveSession(in: other, slot: slot) else {
            Issue.record("a second request must be refused"); return
        }
        #expect(reason.contains("Another Mac session is open") && slot.holds(first))
        slot.finish(first)
        // No window to present in: refused before claiming anything.
        guard case .refused = RootView.reserveLiveSession(in: nil, slot: slot) else { Issue.record("expected a refusal"); return }
        #expect(!slot.isLive)
    }
}
