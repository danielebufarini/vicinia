// Vicinia tests — ClipboardBridge policy with a fake local pasteboard and a
// fake accessory writer: sending by a paste or by Send only, freshness, echo,
// revocation, lock reset and host switch.
// SPDX-License-Identifier: MIT

import Foundation
import Synchronization
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Vicinia

/// Item providers whose loads are counted per type; a type can fail to load,
/// and loads can be held (still loading) until released.
final class ProviderProbe: Sendable {
    private struct State {
        var loads: [String: Int] = [:]
        var failing: Set<String> = []
        var held = false
        var parked: [@Sendable () -> Void] = []
    }
    private let state = Mutex(State())

    func loads(_ type: String) -> Int { state.withLock { $0.loads[type, default: 0] } }
    var parkedLoads: Int { state.withLock { $0.parked.count } }
    func fail(_ types: Set<String>) { state.withLock { $0.failing = types } }
    func hold() { state.withLock { $0.held = true } }
    func release() {
        let parked = state.withLock { s in
            s.held = false
            defer { s.parked.removeAll() }
            return s.parked
        }
        for deliver in parked { deliver() }
    }

    /// One provider registering `entries` in this order (highest fidelity first).
    func provider(_ entries: [(String, Data)]) -> NSItemProvider {
        let provider = NSItemProvider()
        for (type, data) in entries {
            provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { [self] completion in
                let (failing, park) = self.state.withLock { s in
                    s.loads[type, default: 0] += 1
                    return (s.failing.contains(type), s.held)
                }
                let deliver: @Sendable () -> Void = {
                    if failing { completion(nil, CocoaError(.fileReadUnknown)) } else { completion(data, nil) }
                }
                if park { self.state.withLock { $0.parked.append(deliver) } } else { deliver() }
                return nil
            }
        }
        return provider
    }
}

/// A provider that cannot make file representations (its data loads normally).
final class NoFileProvider: NSItemProvider, @unchecked Sendable {
    private let attempts = Mutex(0)
    var fileAttempts: Int { attempts.withLock { $0 } }
    override func loadFileRepresentation(forTypeIdentifier typeIdentifier: String,
                                         completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void) -> Progress {
        attempts.withLock { $0 += 1 }
        completionHandler(nil, CocoaError(.fileReadUnknown))
        return Progress(totalUnitCount: 0)
    }
}

/// The general pasteboard as the bridge sees it; another app copies with `copy`.
@MainActor final class FakePasteboard: LocalPasteboard {
    private(set) var items: [ClipboardItem] = []
    private(set) var changeCount = 0
    /// The content is what `write` put there: a copy removes the mark.
    private(set) var holdsMacContent = false
    /// false: the system hands nothing over to a read (the paste was not allowed).
    var allowsRead = true
    /// What a read hands over in place of the items' own providers.
    var readProviders: [NSItemProvider]?
    private(set) var reads = 0
    private(set) var writes = 0
    let probe = ProviderProbe()

    /// As UIKit's detection: true when a shareable type is present, without reading it.
    var mayHaveShareableContent: Bool {
        items.contains { $0.keys.contains { ClipboardFormats.shareable.contains($0) || ClipboardFormats.localText.contains($0) } }
    }
    func itemProviders() -> [NSItemProvider] {
        reads += 1
        return allowsRead ? (readProviders ?? providers) : []
    }
    func write(_ items: [ClipboardItem]) { self.items = items; changeCount += 1; writes += 1; holdsMacContent = true }
    func copy(_ items: [ClipboardItem]) { self.items = items; changeCount += 1; holdsMacContent = false }
    /// The count moves and nothing is copied, as the system's count does.
    func advanceChangeCount(by amount: Int) { changeCount += amount }

    /// What the system paste control would hand over for the current content.
    var pasteControlProviders: [NSItemProvider] { providers }
    private var providers: [NSItemProvider] {
        items.map { item in probe.provider(item.keys.sorted().map { ($0, item[$0]!) }) }
    }
}

/// The session's accessory writer as the bridge sees it; can hold writes in flight.
@MainActor final class FakeAccessoryWire {
    private(set) var sent: [[UInt8]] = []
    var outcome: AccessoryOutcome = .submitted
    var held = false
    private var parked: [CheckedContinuation<Void, Never>] = []

    func send(_ message: [UInt8], _ authorization: FeatureAuthorization) async -> AccessoryOutcome {
        if held { await withCheckedContinuation { parked.append($0) } }
        sent.append(message)
        if let observer, message.first == observer.type {
            self.observer = nil
            switch observer.moment {
            case .inside: observer.body()
            case .after: Task { @MainActor in observer.body() }
            }
        }
        return outcome
    }

    /// Where a later operation first meets the next 0x1f write's completion:
    /// `.inside` before the writer returns its outcome (a Mac event read first);
    /// `.after` as the first main-actor job once it has returned (jobs run in
    /// the order they were enqueued, so this is deterministic, not a delay).
    enum Moment: Sendable { case inside, after }
    private var observer: (type: UInt8, moment: Moment, body: @MainActor () -> Void)?
    func atNextClipboardWrite(_ moment: Moment, _ body: @escaping @MainActor () -> Void) { observer = (0x1F, moment, body) }
    /// The same, at the next 0x0b request.
    func atNextRequest(_ moment: Moment, _ body: @escaping @MainActor () -> Void) {
        observer = (ClipboardWire.request[0], moment, body)
    }
    func release() {
        held = false
        let resumed = parked
        parked.removeAll()
        for c in resumed { c.resume() }
    }
    var waiting: Int { parked.count }
    var requests: Int { sent.filter { $0 == ClipboardWire.request }.count }
    var enables: Int { sent.filter { $0 == ClipboardWire.autoPasteboardEnable }.count }
    /// Texts of the 0x1f messages sent, in order.
    var texts: [String] {
        sent.filter { $0.first == 0x1F }.compactMap { message in
            guard let items = try? ClipboardWire.decode(message),
                  let text = items.first?.flavors.first(where: { $0.type == ClipboardFormats.text }) else { return nil }
            return String(decoding: text.data, as: UTF8.self)
        }
    }
}

@Suite("Clipboard bridge policy", .serialized)
@MainActor
struct ClipboardBridgeTests {
    let pasteboard = FakePasteboard()
    let wire = FakeAccessoryWire()
    private let session = SessionToken(profileID: UUID(), generation: 900)

    private func grant(_ operation: UInt64) -> FeatureAuthorization { FeatureAuthorization(session: session, operation: operation) }

    private func bridge(automatic: Bool = true, saved: @escaping @MainActor (Bool) -> Void = { _ in }) -> ClipboardBridge {
        let wire = self.wire
        return ClipboardBridge(automaticSync: automatic, pasteboard: pasteboard,
                               send: { await wire.send($0, $1) }, saveAutomaticSync: saved)
    }

    /// A paste on the desktop: the read behind it, if it makes one, is the pasteboard's.
    @discardableResult private func paste(_ bridge: ClipboardBridge) -> ClipboardBridge.Paste {
        bridge.paste { pasteboard.itemProviders() }
    }
    /// The same, to its end: whether the Mac's paste keystroke follows.
    private func pastes(_ bridge: ClipboardBridge) async -> Bool {
        switch paste(bridge) {
        case .now: true
        case .after(let transfer): await transfer.value
        case .declined: false
        }
    }

    private func eventually(_ timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// Lets queued main-actor work and background decoding run.
    private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    private func text(_ s: String) -> [ClipboardItem] { [[ClipboardFormats.text: Data(s.utf8)]] }
    private func mac(_ s: String, extra: Bool = false) -> [UInt8] {
        var flavors = [ClipboardFixture.Flavor(type: ClipboardFormats.text, tags: [], data: Array(s.utf8))]
        if extra { flavors.append(.init(type: "com.apple.traditional-mac-plain-text", tags: [], data: Array(s.utf8))) }
        return ClipboardFixture.message(archive: ClipboardFixture.archive([flavors]))
    }
    /// A Mac clipboard of a kind that is never applied here.
    private var macFile: [UInt8] {
        ClipboardFixture.message(archive: ClipboardFixture.archive([[.init(type: "public.file-url", tags: [], data: Array("file:///x".utf8))]]))
    }
    /// The Mac copies something that cannot be applied here, and says so.
    private func macCopiesAFile(_ bridge: ClipboardBridge) async {
        let requests = wire.requests
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == requests + 1 })
        bridge.handle(.content(macFile))
        #expect(await eventually { bridge.notice == .unsupportedFromMac && !bridge.hasRequestInFlight })
    }
    /// The Mac reports the copy this device just sent: fetched, recognised, not applied.
    private func macReportsOurCopy(_ bridge: ClipboardBridge, _ s: String) async {
        let requests = wire.requests
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == requests + 1 })
        bridge.handle(.content(mac(s, extra: true)))
        #expect(await eventually { !bridge.hasRequestInFlight && bridge.outstandingEchoCount == 0 })
    }

    // MARK: Paste on the desktop

    /// No grant, toggle, return or change of the count reads or sends: the
    /// first paste does, and takes what the clipboard holds for the newer copy.
    @Test func nothingLeavesThisDeviceUntilAPasteAndTheFirstPasteSendsTheCopy() async {
        pasteboard.copy(text("copied before connecting"))
        let bridge = bridge()
        bridge.grant(grant(1))
        bridge.setAutomaticSync(false)
        bridge.setAutomaticSync(true)
        bridge.revoke(.background)
        bridge.grant(grant(2))
        pasteboard.advanceChangeCount(by: 2)
        #expect(await eventually { wire.enables == 1 })
        await settle()
        #expect(wire.texts.isEmpty && pasteboard.reads == 0)
        #expect(await pastes(bridge))
        #expect(wire.texts == ["copied before connecting"] && pasteboard.reads == 1 && bridge.notice == nil)
    }

    /// The count advancing is no copy: it leads to a read, and the same
    /// content is not sent again. An unchanged count is not even read.
    @Test func aCopyIsSentOnceAndTheCountAloneNeverSendsItAgain() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy(text("same"))
        #expect(await pastes(bridge))
        #expect(wire.texts == ["same"] && pasteboard.reads == 1)
        #expect(paste(bridge).isNow && pasteboard.reads == 1)              // unchanged: the Mac pastes what it has
        pasteboard.advanceChangeCount(by: 3)                               // the count moves without a copy
        #expect(await pastes(bridge))
        #expect(wire.texts == ["same"] && pasteboard.reads == 2)           // read, found the same, not sent
        #expect(paste(bridge).isNow && pasteboard.reads == 2)              // and settled again
        pasteboard.copy(text("same"))                                      // an identical copy cannot be told from that
        #expect(await pastes(bridge))
        #expect(wire.texts == ["same"])
        pasteboard.copy(text("another"))
        #expect(await pastes(bridge))
        #expect(wire.texts == ["same", "another"] && bridge.outstandingEchoCount == 2)
    }

    /// The Mac's paste follows only content handed to the network. A transfer
    /// that did not go through pastes nothing and is made again by the next paste.
    @Test(arguments: [AccessoryOutcome.submitted] + notSubmitted)
    func aPasteWaitsForItsTransferAndFollowsOnlyWhatWasSubmitted(_ outcome: AccessoryOutcome) async throws {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.outcome = outcome
        wire.held = true
        pasteboard.copy(text("A"))
        guard case .after(let transfer) = paste(bridge) else { Issue.record("the paste did not wait for a transfer"); return }
        try #require(await eventually { wire.waiting == 1 })               // read, encoded, being written
        wire.release()
        #expect(await transfer.value == (outcome == .submitted))
        #expect(wire.texts == ["A"] && !bridge.isSending)
        guard outcome != .submitted else { return }
        wire.outcome = .submitted
        let said = bridge.notice                                           // of the transfer that did not go through
        #expect(await pastes(bridge))
        #expect(wire.texts == ["A", "A"] && pasteboard.reads == 2 && bridge.notice == said)
    }

    /// A paste that brought the whole clipboard over is not announced: it
    /// shows on the Mac. Images left out are said, as for Send, and Send is
    /// always confirmed.
    @Test func aPasteThatGoesThroughSaysNothingUnlessImagesWereLeftOut() async {
        let bridge = ClipboardBridge(automaticSync: true, pasteboard: pasteboard, maxMessage: 64 << 10,
                                     send: { [wire] in await wire.send($0, $1) }, saveAutomaticSync: { _ in })
        bridge.grant(grant(1))
        pasteboard.copy(text("whole"))
        #expect(await pastes(bridge))
        #expect(wire.texts == ["whole"] && bridge.notice == nil)
        pasteboard.copy([["public.png": ClipboardFixture.noisePNG(side: 200), ClipboardFormats.text: Data("caption".utf8)]])
        #expect(await pastes(bridge))
        #expect(wire.texts == ["whole", "caption"] && bridge.notice == .sentWithoutImages)
        pasteboard.copy(text("by Send"))
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.texts == ["whole", "caption", "by Send"] && bridge.notice == .sentToMac })
    }

    enum Crossing: String, CaseIterable, Sendable { case background, deviceLock, end, syncOff }

    /// A write already handed to the network completes across a revocation
    /// or the session's end, and is never recalled; the Mac's paste does not
    /// follow it, because the grant the paste was made with is gone. Under
    /// the same grant it follows, also with automatic sync turned off meanwhile.
    @Test(arguments: Crossing.allCases)
    func theMacsPasteFollowsAWriteInFlightOnlyUnderTheGrantItWasMadeWith(_ crossing: Crossing) async throws {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.held = true
        pasteboard.copy(text("in flight"))
        guard case .after(let transfer) = paste(bridge) else { Issue.record("the paste did not wait for a transfer"); return }
        try #require(await eventually { wire.waiting == 1 })               // handed to the writer: it will complete
        switch crossing {
        case .background:
            bridge.revoke(.background)
            bridge.grant(grant(2))                                         // back at once, under a new grant
        case .deviceLock: bridge.revoke(.deviceLock)
        case .end: bridge.end()
        case .syncOff: bridge.setAutomaticSync(false)
        }
        wire.release()
        #expect(await transfer.value == (crossing == .syncOff))
        #expect(wire.texts == ["in flight"] && bridge.notice == nil)
    }

    /// Nothing is read when this device cannot hold a newer copy: automatic
    /// sync off, no grant, nothing that can be shared, or content the app
    /// wrote from the Mac, whatever the count has done since.
    @Test func aPasteReadsNothingWhenThisDeviceCannotHoldANewerCopy() async {
        pasteboard.copy(text("local"))
        let off = bridge(automatic: false)
        #expect(paste(off).isNow)                                          // no grant yet
        off.grant(grant(1))
        #expect(paste(off).isNow && !off.pasteBringsClipboard)             // Share Clipboard off
        off.end()
        let bridge = bridge()
        #expect(paste(bridge).isNow && !bridge.pasteBringsClipboard)       // on, no grant yet
        bridge.grant(grant(2))
        #expect(bridge.pasteBringsClipboard)
        pasteboard.copy([["com.adobe.pdf": Data("%PDF-1.7".utf8)]])
        #expect(paste(bridge).isNow)                                       // nothing that can be shared
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("from the Mac")))
        #expect(await eventually { pasteboard.writes == 1 })
        pasteboard.advanceChangeCount(by: 4)
        #expect(paste(bridge).isNow)                                       // written from the Mac, whatever the count
        bridge.revoke(.background)
        #expect(paste(bridge).isNow && !bridge.pasteBringsClipboard)
        #expect(pasteboard.reads == 0 && wire.texts.isEmpty && bridge.notice == nil)
    }

    /// A copy shortcut sent to the Mac is announced only later: until then
    /// what this device holds is the older copy, and a paste sends nothing.
    @Test func aCopyShortcutSentToTheMacKeepsAnOlderCopyHereFromOverwritingIt() async {
        pasteboard.copy(text("older, on this device"))
        let bridge = bridge()
        bridge.grant(grant(1))
        bridge.copyingOnMac()
        #expect(paste(bridge).isNow && pasteboard.reads == 0)
        pasteboard.copy(text("newer, on this device"))
        #expect(await pastes(bridge))
        #expect(wire.texts == ["newer, on this device"])
    }

    /// The Mac announced a clipboard that this device does not hold, and what
    /// this device held then was never read. Unchanged since, it is the older
    /// copy. Once the count has moved nothing tells which is newer: nothing
    /// is sent and nothing pasted, said once; then the Mac pastes what it has.
    @Test func whenTheMacMayHoldTheNewerCopyAPasteSendsNothingAndSaysSoOnce() async {
        pasteboard.copy(text("of unknown age"))
        let bridge = bridge()
        bridge.grant(grant(1))
        await macCopiesAFile(bridge)
        #expect(paste(bridge).isNow && pasteboard.reads == 0)              // unchanged since the announcement
        pasteboard.advanceChangeCount(by: 1)                               // a copy, or nothing: it cannot be told
        #expect(await !pastes(bridge))
        #expect(bridge.notice == .macMayBeNewer && wire.texts.isEmpty && pasteboard.reads == 1)
        #expect(paste(bridge).isNow && pasteboard.reads == 1)              // said once
        pasteboard.advanceChangeCount(by: 1)
        #expect(await pastes(bridge))                                      // the same content: still the Mac's paste
        #expect(wire.texts.isEmpty && pasteboard.reads == 2)
        pasteboard.copy(text("copied after that"))                         // different from what was read: a later copy
        #expect(await pastes(bridge))
        #expect(wire.texts == ["copied after that"])
    }

    /// Explicit Send is the user's decision and is not held back.
    @Test func explicitSendStillSendsWhenTheMacMayHoldTheNewerCopy() async {
        pasteboard.copy(text("of unknown age"))
        let bridge = bridge()
        bridge.grant(grant(1))
        await macCopiesAFile(bridge)
        pasteboard.advanceChangeCount(by: 1)
        #expect(await !pastes(bridge) && bridge.notice == .macMayBeNewer)
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.texts == ["of unknown age"] && bridge.notice == .sentToMac })
        pasteboard.copy(text("next"))
        #expect(await pastes(bridge))
        #expect(wire.texts == ["of unknown age", "next"])
    }

    /// What this device held when the Mac announced its copy was known (sent
    /// before, or written from the Mac): the same content found later is the
    /// older copy and is not sent; different content was copied later and is.
    @Test(arguments: ["sent before", "written from the Mac"])
    func aCopyMadeAfterAMacCopyThatWasNotAppliedIsSent(_ known: String) async {
        let bridge = bridge()
        bridge.grant(grant(1))
        if known == "sent before" {
            pasteboard.copy(text("A"))
            #expect(await pastes(bridge))
            await macReportsOurCopy(bridge, "A")
        } else {
            bridge.handle(.remoteChanged)
            #expect(await eventually { wire.requests == 1 })
            bridge.handle(.content(mac("A")))
            #expect(await eventually { pasteboard.writes == 1 })
        }
        let sent = wire.texts
        await macCopiesAFile(bridge)
        pasteboard.advanceChangeCount(by: 2)
        #expect(await pastes(bridge))                                      // still A: the Mac pastes its own, newer copy
        #expect(wire.texts == sent)
        pasteboard.copy(text("B"))
        #expect(await pastes(bridge))
        #expect(wire.texts == sent + ["B"])
    }

    /// A paste whose content is not sent pastes nothing and says why, once: a
    /// paste repeated on the unchanged clipboard is the Mac's own, and the
    /// next copy is sent as usual.
    @Test(arguments: ["not allowed", "unreadable", "too large", "too many items"])
    func aPasteWhoseContentCannotBeSentPastesNothingAndSaysWhyOnce(_ kind: String) async {
        let wire = self.wire
        let bridge = ClipboardBridge(automaticSync: true, pasteboard: pasteboard, maxMessage: 4 << 10,
                                     send: { await wire.send($0, $1) }, saveAutomaticSync: { _ in })
        bridge.grant(grant(1))
        var seed: UInt32 = 7
        let noise = String((0..<(64 << 10)).map { _ -> Character in
            seed = seed &* 1_103_515_245 &+ 12_345
            return Character(UnicodeScalar(UInt8(33 + (seed >> 16) % 90)))
        })
        let limit = ClipboardLimits.standard.items
        switch kind {
        case "not allowed": pasteboard.allowsRead = false; pasteboard.copy(text("refused"))
        case "unreadable": pasteboard.probe.fail([ClipboardFormats.text]); pasteboard.copy(text("refused"))
        case "too large": pasteboard.copy(text(noise))
        default: pasteboard.copy(Array(repeating: [ClipboardFormats.text: Data("x".utf8)], count: limit + 1))
        }
        #expect(await !pastes(bridge))
        switch kind {
        case "too large": #expect({ if case .tooLargeToSend(_, 4 << 10) = bridge.notice { true } else { false } }())
        case "too many items": #expect(bridge.notice == .tooManyItemsToSend(limit: limit))
        default: #expect(bridge.notice == .unreadableLocal)
        }
        #expect(wire.texts.isEmpty && pasteboard.reads == 1 && !bridge.isSending)
        #expect(paste(bridge).isNow && pasteboard.reads == 1)              // told once: now the Mac pastes what it has
        pasteboard.allowsRead = true
        pasteboard.probe.fail([])
        pasteboard.copy(text("next"))
        #expect(await pastes(bridge))
        #expect(wire.texts == ["next"] && pasteboard.reads == 2)
    }

    /// One transfer at a time: a paste made while another copy is being sent
    /// is refused, reads nothing and pastes nothing.
    @Test func aPasteDuringAnotherTransferIsRefusedAndReadsNothing() async throws {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.held = true
        pasteboard.copy(text("A"))
        guard case .after(let transfer) = paste(bridge) else { Issue.record("the paste did not wait for a transfer"); return }
        try #require(await eventually { wire.waiting == 1 })
        pasteboard.copy(text("B"))
        #expect(paste(bridge).isDeclined && bridge.notice == .busy && pasteboard.reads == 1)
        wire.release()
        #expect(await transfer.value)
        #expect(await pastes(bridge))
        #expect(wire.texts == ["A", "B"] && pasteboard.reads == 2)
    }

    @Test func macCopiesAreAppliedAndTheBridgesOwnWriteIsNotSentBack() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("from the Mac")))
        #expect(await eventually { pasteboard.items == text("from the Mac") })
        pasteboard.advanceChangeCount(by: 3)               // the count moves on; the content is still the Mac's
        #expect(paste(bridge).isNow)
        #expect(wire.texts.isEmpty && pasteboard.reads == 0 && pasteboard.writes == 1)
    }

    @Test func theMacsEchoOfOurOwnCopyIsNotApplied() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy(text("mine"))
        paste(bridge)
        #expect(await eventually { wire.texts == ["mine"] })
        bridge.handle(.remoteChanged)                       // the Mac reports the change we caused
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("mine", extra: true)))   // with a representation of its own
        #expect(await eventually { !bridge.hasRequestInFlight })
        #expect(pasteboard.writes == 0)
        // A later identical Mac copy is a real one and is applied.
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 2 })
        bridge.handle(.content(mac("mine", extra: true)))
        #expect(await eventually { pasteboard.writes == 1 })
    }

    @Test func manualCommandsWorkWithAutomaticSyncOff() async {
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        pasteboard.copy(text("local"))
        #expect(paste(bridge).isNow)                       // a paste is only its keystroke
        bridge.handle(.remoteChanged)
        await settle()
        #expect(wire.texts.isEmpty && wire.requests == 0 && pasteboard.reads == 0)
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.texts == ["local"] && bridge.notice == .sentToMac })
        bridge.receiveManual()
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("remote")))
        #expect(await eventually { pasteboard.items == text("remote") && bridge.notice == .copiedFromMac })
    }

    /// A paste that was not allowed leaves the system paste control as the explicit path.
    @Test func afterAPasteThatWasNotAllowedThePasteControlStillSends() async {
        pasteboard.allowsRead = false
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy(text("secret"))
        #expect(paste(bridge).isDeclined && bridge.notice == .unreadableLocal && pasteboard.reads == 1)
        bridge.grant(grant(2))                              // a re-grant reads nothing
        await settle()
        #expect(pasteboard.reads == 1 && wire.texts.isEmpty)
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.texts == ["secret"] })
    }

    @Test(arguments: ["empty", "unsupported", "malformed", "oversize", "bomb"])
    func invalidMacContentNeverReplacesTheLocalClipboard(_ kind: String) async {
        pasteboard.copy(text("keep me"))
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        bridge.receiveManual()
        #expect(await eventually { wire.requests == 1 })
        switch kind {
        case "empty": bridge.handle(.content(ClipboardFixture.message(archive: [])))
        case "unsupported":
            bridge.handle(.content(ClipboardFixture.message(archive: ClipboardFixture.archive([[
                .init(type: "public.file-url", tags: [], data: Array("file:///x".utf8))]]))))
        case "malformed": bridge.handle(.content([0x1F] + [UInt8](repeating: 0xAB, count: 40)))
        case "oversize": bridge.handle(.oversize(compressed: 9 << 20))
        default:
            bridge.handle(.content(ClipboardFixture.message(archive: [], compressed: ClipboardFixture.deflate([UInt8](repeating: 0, count: 1 << 20)), declared: 64)))
        }
        let expected: ClipboardBridge.Notice = switch kind {
        case "empty": .macEmpty
        case "unsupported": .unsupportedFromMac
        case "oversize": .tooLargeToReceive(bytes: 9 << 20, limit: ClipboardLimits.standard.inboundCompressed)
        default: .unreadableFromMac
        }
        #expect(await eventually { bridge.notice == expected })
        #expect(pasteboard.items == text("keep me") && pasteboard.writes == 0 && !bridge.hasRequestInFlight)
    }

    @Test(arguments: [0, 2], [false, true])
    func manualReceiveWritesTheMacClipboard(_ advance: Int, _ empty: Bool) async throws {
        if !empty { pasteboard.copy(text("local")) }
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        bridge.receiveManual()
        try #require(await eventually { wire.requests == 1 })
        pasteboard.advanceChangeCount(by: advance)
        bridge.handle(.content(mac("remote")))
        try #require(await eventually { !bridge.hasRequestInFlight })
        #expect(pasteboard.items == text("remote"))
        #expect(pasteboard.writes == 1)
        #expect(bridge.notice == .copiedFromMac)
        #expect(pasteboard.reads == 0 && wire.requests == 1)
    }

    @Test(arguments: [false, true])
    func onlyExplicitReceiveReplacesAnInterveningCopy(_ manual: Bool) async throws {
        let bridge = bridge()
        bridge.grant(grant(1))
        if manual { bridge.receiveManual() } else { bridge.handle(.remoteChanged) }
        try #require(await eventually { wire.requests == 1 })
        pasteboard.copy(text("newer here"))
        bridge.handle(.content(mac("older on the Mac")))
        try #require(await eventually { !bridge.hasRequestInFlight })
        #expect(pasteboard.items == text(manual ? "older on the Mac" : "newer here"))
        #expect(pasteboard.writes == (manual ? 1 : 0))
        #expect(pasteboard.reads == 0 && wire.requests == 1)
    }

    @Test func repeatedMacContentIsWrittenAgainOnlyAfterTheLocalCountChanges() async throws {
        let bridge = bridge()
        bridge.grant(grant(1))
        for request in 1...3 {
            bridge.receiveManual()
            try #require(await eventually { wire.requests == request })
            if request == 3 { pasteboard.copy(text("intervening")) }
            bridge.handle(.content(mac("same")))
            try #require(await eventually { !bridge.hasRequestInFlight })
            #expect(pasteboard.items == text("same"))
            #expect(pasteboard.writes == (request == 3 ? 2 : 1))
            #expect(bridge.notice == (request == 2 ? .alreadyHere : .copiedFromMac))
            #expect(paste(bridge).isNow)
            #expect(pasteboard.reads == 0 && wire.texts.isEmpty && wire.requests == request)
        }
    }

    @Test func anAnswerOlderThanANewerMacCopyIsRequestedAgain() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.remoteChanged)                       // announced while the first is pending
        bridge.handle(.content(mac("first")))
        #expect(await eventually { wire.requests == 2 })
        #expect(pasteboard.writes == 0)
        bridge.handle(.content(mac("second")))
        #expect(await eventually { pasteboard.items == text("second") })
    }

    @Test func unsolicitedAndRevokedAnswersAreIgnored() async {
        let bridge = bridge()
        bridge.handle(.content(mac("before any grant")))
        bridge.grant(grant(1))
        bridge.handle(.content(mac("unsolicited")))
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        bridge.revoke(.background)
        bridge.handle(.content(mac("late")))
        await settle()
        #expect(pasteboard.writes == 0 && !bridge.hasRequestInFlight && !bridge.isAuthorized)
        // A command while revoked has no effect beyond the notice.
        bridge.receiveManual()
        bridge.sendManual(pasteboard.pasteControlProviders)
        await settle()
        #expect(wire.requests == 1 && bridge.notice == .unavailable)
    }

    @Test func aSendHeldAcrossARevocationIsNotRepeatedAndStaysAnExpectedEcho() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.held = true
        pasteboard.copy(text("held"))
        paste(bridge)
        #expect(await eventually { wire.waiting == 1 })    // handed to the writer: possibly delivered
        bridge.revoke(.background)
        wire.release()
        #expect(await eventually { wire.texts == ["held"] })
        // Background revocation keeps the memory epoch, so the submitted echo is still expected.
        #expect(await eventually { !bridge.isSending } && bridge.outstandingEchoCount == 1)
        bridge.grant(grant(2))
        await settle()
        // Not repeated on the new grant, and the enable is not sent twice.
        #expect(wire.texts == ["held"] && wire.enables == 1)
    }

    /// The return to the session sends nothing by itself, after the
    /// background or after a lock: the paste that follows does.
    @Test func aCopyMadeAwayFromTheSessionIsSentOnlyByAPasteAfterTheReturn() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        bridge.revoke(.background)
        pasteboard.copy(text("while away"))
        bridge.grant(grant(2))
        await settle()
        #expect(wire.texts.isEmpty && pasteboard.reads == 0)
        #expect(await pastes(bridge))
        #expect(wire.texts == ["while away"])
        bridge.revoke(.deviceLock)
        pasteboard.copy(text("while locked"))
        bridge.grant(grant(3))
        await settle()
        #expect(wire.texts == ["while away"] && pasteboard.reads == 1)
        #expect(await pastes(bridge))
        #expect(wire.texts == ["while away", "while locked"])
    }

    /// A device lock forgets what was sent (the same clipboard is read and
    /// sent again) and keeps that the Mac announced a copy not held here.
    @Test func aDeviceLockForgetsWhatWasSentAndKeepsWhatTheMacAnnounced() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy(text("A"))
        #expect(await pastes(bridge))
        bridge.revoke(.deviceLock)
        bridge.grant(grant(2))
        #expect(await pastes(bridge))
        #expect(wire.texts == ["A", "A"] && pasteboard.reads == 2)
        await macCopiesAFile(bridge)
        bridge.revoke(.deviceLock)
        bridge.grant(grant(3))
        #expect(await !pastes(bridge))
        #expect(bridge.notice == .macMayBeNewer && wire.texts == ["A", "A"])
    }

    @Test func aNewSessionForAnotherMacStartsWithNoSharedMemory() async {
        let first = bridge()
        first.grant(grant(1))
        first.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        first.handle(.content(mac("from Mac A")))
        #expect(await eventually { pasteboard.writes == 1 })
        first.end()
        first.handle(.remoteChanged)
        #expect(paste(first).isNow)
        // Host B: nothing is uploaded at start, and Mac A's content is not "already applied".
        let second = bridge()
        second.grant(FeatureAuthorization(session: SessionToken(profileID: UUID(), generation: 901), operation: 9))
        await settle()
        #expect(wire.texts.isEmpty && wire.requests == 1)
        // Content written from a Mac is not brought to another by a paste: only by Send.
        #expect(paste(second).isNow && pasteboard.reads == 0)
        second.receiveManual()
        #expect(await eventually { wire.requests == 2 })
        second.handle(.content(mac("from Mac A")))
        #expect(await eventually { pasteboard.writes == 2 && second.notice == .copiedFromMac })
    }

    /// A session knows nothing of what an earlier one sent: the same
    /// clipboard is read and sent again by its first paste.
    @Test func noCountOrContentCrossesSessions() async {
        let first = bridge()
        first.grant(grant(1))
        pasteboard.copy(text("A"))
        #expect(await pastes(first))
        first.end()
        let second = bridge()
        second.grant(FeatureAuthorization(session: SessionToken(profileID: UUID(), generation: 902), operation: 1))
        #expect(await pastes(second))
        #expect(wire.texts == ["A", "A"] && pasteboard.reads == 2)
    }

    @Test func automaticSyncIsSavedAndTurningItOnSendsNothingByItself() async {
        var saved: [Bool] = []
        pasteboard.copy(text("before enabling"))
        let bridge = bridge(automatic: false) { saved.append($0) }
        bridge.grant(grant(1))
        bridge.setAutomaticSync(true)
        await settle()
        #expect(saved == [true] && wire.texts.isEmpty && pasteboard.reads == 0 && bridge.pasteBringsClipboard)
        bridge.setAutomaticSync(false)
        #expect(saved == [true, false] && !bridge.pasteBringsClipboard)
    }

    @Test func anImageTooLargeForTheSessionIsSentAsItsTextAndSaidSo() async {
        let bridge = ClipboardBridge(automaticSync: false, pasteboard: pasteboard, maxMessage: 64 << 10,
                                     send: { [wire] in await wire.send($0, $1) }, saveAutomaticSync: { _ in })
        bridge.grant(grant(1))
        pasteboard.copy([["public.png": ClipboardFixture.noisePNG(side: 200), ClipboardFormats.text: Data("caption".utf8)]])
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.texts == ["caption"] && bridge.notice == .sentWithoutImages })
    }

    @Test func tooLargeLocalContentIsAnExplicitLimitNotATruncation() async {
        let bridge = ClipboardBridge(automaticSync: false, pasteboard: pasteboard, maxMessage: 4 << 10,
                                     send: { [wire] in await wire.send($0, $1) }, saveAutomaticSync: { _ in })
        bridge.grant(grant(1))
        let noise = String((0..<(64 << 10)).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement()! })
        pasteboard.copy(text(noise))
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually {
            if case .tooLargeToSend(_, 4 << 10) = bridge.notice { return true } else { return false }
        })
        #expect(wire.texts.isEmpty)
    }

    // MARK: Stale echoes and answers

    /// The flavors of each 0x1f sent, in order.
    private var sentItems: [[ClipboardWire.Item]] {
        wire.sent.filter { $0.first == 0x1F }.compactMap { try? ClipboardWire.decode($0) }
    }

    @Test func aDelayedEchoNeverOverwritesANewerCopyThatCouldNotBeSent() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { wire.texts == ["A"] })
        let unsupported: [ClipboardItem] = [["public.file-url": Data("file:///private/b".utf8)]]
        pasteboard.copy(unsupported)                                   // B: nothing shareable, never sent
        #expect(paste(bridge).isNow)
        bridge.handle(.remoteChanged)                                  // the Mac's late notice of A
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("A", extra: true)))
        #expect(await eventually { !bridge.hasRequestInFlight })
        await settle()
        #expect(pasteboard.items == unsupported && pasteboard.writes == 0)
        // Resolved, not remembered: an explicit Receive still takes the Mac clipboard.
        #expect(bridge.outstandingEchoCount == 0)
        bridge.receiveManual()
        #expect(await eventually { wire.requests == 2 })
        bridge.handle(.content(mac("A")))
        #expect(await eventually { pasteboard.items == text("A") && bridge.notice == .copiedFromMac })
    }

    @Test func aDelayedEchoNeverOverwritesANewerCopyTooLargeToSend() async {
        let bridge = ClipboardBridge(automaticSync: true, pasteboard: pasteboard, maxMessage: 4 << 10,
                                     send: { [wire] in await wire.send($0, $1) }, saveAutomaticSync: { _ in })
        bridge.grant(grant(1))
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { wire.texts == ["A"] })
        var seed: UInt32 = 3
        let noise = String((0..<(64 << 10)).map { _ -> Character in
            seed = seed &* 1_103_515_245 &+ 12_345
            return Character(UnicodeScalar(UInt8(33 + (seed >> 16) % 90)))
        })
        pasteboard.copy(text(noise))                                   // B: too large for the session
        #expect(await !pastes(bridge))
        #expect({ if case .tooLargeToSend = bridge.notice { true } else { false } }())
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("A")))
        #expect(await eventually { !bridge.hasRequestInFlight })
        await settle()
        #expect(pasteboard.items == text(noise) && pasteboard.writes == 0 && wire.texts == ["A"])
    }

    @Test func aDelayedEchoNeverOverwritesANewerCopyStillBeingRead() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { wire.texts == ["A"] })
        pasteboard.probe.hold()
        pasteboard.copy(text("B"))
        paste(bridge)
        #expect(await eventually { pasteboard.probe.parkedLoads == 1 })   // B is still being read
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("A")))
        #expect(await eventually { !bridge.hasRequestInFlight })
        await settle()
        #expect(pasteboard.items == text("B") && pasteboard.writes == 0)              // B still being read: kept
        pasteboard.probe.release()
        #expect(await eventually { wire.texts == ["A", "B"] })
    }

    @Test(arguments: [false, true])
    func anAnswerRequestedBeforeANewerLocalSendIsNotApplied(_ promote: Bool) async throws {
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy(text("B"))
        if promote { bridge.handle(.remoteChanged) } else { bridge.receiveManual() }
        try #require(await eventually { wire.requests == 1 })
        bridge.sendManual(pasteboard.pasteControlProviders)            // after the request, before its answer
        try #require(await eventually { wire.texts == ["B"] && !bridge.isSending })
        if promote { bridge.receiveManual() }                          // retains the work captured by the request
        bridge.handle(.content(mac("X: what the Mac had before B")))
        try #require(await eventually { !bridge.hasRequestInFlight })
        #expect(bridge.notice?.message == String(localized: "Another clipboard operation occurred while receiving. Your clipboard was kept."))
        #expect(pasteboard.items == text("B") && pasteboard.writes == 0)
        #expect(wire.requests == 1 && pasteboard.reads == 0)
    }

    @Test func aManualReceiveKeepsLocalContentWhileASendIsStillLoading() async throws {
        pasteboard.copy(text("sending"))
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        pasteboard.probe.hold()
        defer { pasteboard.probe.release() }
        bridge.sendManual(pasteboard.pasteControlProviders)
        try #require(await eventually { pasteboard.probe.parkedLoads == 1 })
        bridge.receiveManual()                                        // work already started before this request
        try #require(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("remote")))
        try #require(await eventually { !bridge.hasRequestInFlight })
        #expect(bridge.isSending && bridge.notice == .busy)
        #expect(pasteboard.items == text("sending") && pasteboard.writes == 0)
        #expect(wire.requests == 1 && pasteboard.reads == 0)
        pasteboard.probe.release()
        #expect(await eventually { wire.texts == ["sending"] && !bridge.isSending })
    }

    @Test func echoMemoryIsBoundedAndALaterIdenticalMacCopyIsApplied() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        for i in 0..<12 {
            pasteboard.copy(text("n\(i)"))
            paste(bridge)
            #expect(await eventually { wire.texts.count == i + 1 })
        }
        #expect(bridge.outstandingEchoCount == ClipboardBridge.outstandingEchoLimit)
        // The Mac's own newer copy resolves every earlier send.
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("from the Mac")))
        #expect(await eventually { pasteboard.writes == 1 })
        #expect(bridge.outstandingEchoCount == 0)
        // Identical to one of the sends, but a real copy on the Mac: applied.
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 2 })
        bridge.handle(.content(mac("n11")))
        #expect(await eventually { pasteboard.items == text("n11") && pasteboard.writes == 2 })
    }

    // MARK: 0x15 monitoring activation

    @Test func monitoringIsTurnedOnAcrossARapidGrantRevokeGrant() async {
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        bridge.revoke(.background)
        bridge.grant(grant(2))                                         // before the first enable could be sent
        #expect(await eventually { wire.enables == 1 })
        // Revoked with no grant after it: sent at the next grant.
        let other = ClipboardBridge(automaticSync: false, pasteboard: pasteboard, send: { [wire] in await wire.send($0, $1) },
                                    saveAutomaticSync: { _ in })
        other.grant(grant(3))
        other.revoke(.background)
        await settle()
        #expect(wire.enables == 1)
        other.grant(grant(4))
        #expect(await eventually { wire.enables == 2 })
        await settle()
        #expect(wire.enables == 2)
    }

    // MARK: One representation of each kind

    @Test func oneImageIsLoadedPerItemThePreferredCompressedOneInFidelityOrder() async {
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        let tiff = ClipboardFixture.image(.tiff), jpeg = ClipboardFixture.image(.jpeg), png = ClipboardFixture.image(.png)
        let probe = ProviderProbe()
        bridge.sendManual([probe.provider([(UTType.tiff.identifier, tiff), (UTType.jpeg.identifier, jpeg), (UTType.png.identifier, png)])])
        #expect(await eventually { bridge.notice == .sentToMac })
        #expect(sentItems.last == [.init(flavors: [.init(type: UTType.jpeg.identifier, data: [UInt8](jpeg))])])
        #expect(probe.loads(UTType.jpeg.identifier) == 1 && probe.loads(UTType.tiff.identifier) == 0
                && probe.loads(UTType.png.identifier) == 0)
        // TIFF only when there is no compressed representation.
        let only = ProviderProbe()
        bridge.sendManual([only.provider([(UTType.tiff.identifier, tiff)])])
        #expect(await eventually { sentItems.count == 2 })
        #expect(sentItems.last == [.init(flavors: [.init(type: UTType.tiff.identifier, data: [UInt8](tiff))])])
        // HEIC first: its own bytes, never a conversion.
        let heic = ProviderProbe()
        bridge.sendManual([heic.provider([(UTType.heic.identifier, ClipboardFixture.heic), (UTType.png.identifier, png)])])
        #expect(await eventually { sentItems.count == 3 })
        #expect(sentItems.last == [.init(flavors: [.init(type: UTType.heic.identifier, data: [UInt8](ClipboardFixture.heic))])])
        #expect(heic.loads(UTType.png.identifier) == 0)
    }

    @Test func oneTextSpellingIsLoadedAndDistinctRichRepresentationsAreKept() async {
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        let rtf = Data("{\\rtf1\\ansi bold}".utf8), html = Data("<b>bold</b>".utf8), plain = Data("bold".utf8)
        let link = Data("https://example.com/a?b=c".utf8)
        let probe = ProviderProbe()
        bridge.sendManual([probe.provider([(ClipboardFormats.text, plain), (UTType.plainText.identifier, plain),
                                           (UTType.text.identifier, plain), (ClipboardFormats.url, link),
                                           (ClipboardFormats.rtf, rtf), (ClipboardFormats.html, html)])])
        #expect(await eventually { bridge.notice == .sentToMac })
        #expect(probe.loads(ClipboardFormats.text) == 1 && probe.loads(UTType.plainText.identifier) == 0
                && probe.loads(UTType.text.identifier) == 0)
        #expect(probe.loads(ClipboardFormats.rtf) == 1 && probe.loads(ClipboardFormats.html) == 1 && probe.loads(ClipboardFormats.url) == 1)
        #expect(sentItems.last.map { $0.map { $0.flavors.map(\.type) } }
                == [[ClipboardFormats.html, ClipboardFormats.rtf, ClipboardFormats.url, ClipboardFormats.text]])
        #expect(sentItems.last?.first?.flavors.first { $0.type == ClipboardFormats.url }?.data == [UInt8](link))
        // Another spelling alone is the text.
        let other = ProviderProbe()
        bridge.sendManual([other.provider([(UTType.plainText.identifier, plain)])])
        #expect(await eventually { sentItems.count == 2 })
        #expect(sentItems.last == [.init(flavors: [.init(type: ClipboardFormats.text, data: [UInt8](plain))])])
    }

    @Test func richTextWithAnImageTooLargeToLoadIsSentWithoutTheImage() async {
        var limits = ClipboardLimits.standard
        limits.archive = 32 << 10
        let bridge = ClipboardBridge(automaticSync: false, pasteboard: pasteboard, limits: limits,
                                     send: { [wire] in await wire.send($0, $1) }, saveAutomaticSync: { _ in })
        bridge.grant(grant(1))
        let big = ClipboardFixture.noisePNG(side: 200), rtf = Data("{\\rtf1\\ansi caption}".utf8)
        #expect(big.count > limits.archive)
        bridge.sendManual([ProviderProbe().provider([(UTType.png.identifier, big), (ClipboardFormats.rtf, rtf),
                                                     (ClipboardFormats.text, Data("caption".utf8))])])
        #expect(await eventually { bridge.notice == .sentWithoutImages })
        #expect(sentItems.last.map { $0.map { $0.flavors.map(\.type) } } == [[ClipboardFormats.rtf, ClipboardFormats.text]])
        // The image alone: an explicit size limit, nothing sent.
        bridge.sendManual([ProviderProbe().provider([(UTType.png.identifier, big)])])
        #expect(await eventually { bridge.notice == .tooLargeToSend(bytes: big.count, limit: HPSSSession.accessoryBudget) })
        #expect(sentItems.count == 1)
    }

    // MARK: Failures, denial and unsupported types

    @Test func aRepresentationThatFailsToLoadIsReportedNotTakenForAnEmptyClipboard() async {
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        let probe = ProviderProbe()
        probe.fail([ClipboardFormats.text])
        bridge.sendManual([probe.provider([(ClipboardFormats.text, Data("x".utf8))])])
        #expect(await eventually { bridge.notice == .unreadableLocal })
        #expect(sentItems.isEmpty)
        // One failed representation among others: what loaded is sent.
        let partial = ProviderProbe()
        partial.fail([ClipboardFormats.html])
        bridge.sendManual([partial.provider([(ClipboardFormats.html, Data("<b>x</b>".utf8)), (ClipboardFormats.text, Data("x".utf8))])])
        #expect(await eventually { bridge.notice == .sentToMac })
        #expect(sentItems.last == [.init(flavors: [.init(type: ClipboardFormats.text, data: Array("x".utf8))])])
    }

    @Test func unsupportedLocalContentIsNotReadByAPasteAndIsExplicitWhenSent() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy([["com.adobe.pdf": Data("%PDF-1.7".utf8)]])
        #expect(paste(bridge).isNow)
        #expect(pasteboard.reads == 0 && sentItems.isEmpty && bridge.notice == nil)
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { bridge.notice == .unsupportedToSend })
        #expect(sentItems.isEmpty)
    }

    @Test func itemCountsBeyondTheLimitAreReportedAsCounts() async {
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        let limit = ClipboardLimits.standard.items
        bridge.sendManual((0...limit).map { _ in ProviderProbe().provider([(ClipboardFormats.text, Data("x".utf8))]) })
        #expect(await eventually { bridge.notice == .tooManyItemsToSend(limit: limit) })
        #expect(bridge.notice?.message.contains("\(limit) items") == true && sentItems.isEmpty)
        bridge.receiveManual()
        #expect(await eventually { wire.requests == 1 })
        let one = [ClipboardFixture.Flavor(type: ClipboardFormats.text, tags: [], data: Array("x".utf8))]
        bridge.handle(.content(ClipboardFixture.message(archive: ClipboardFixture.archive(Array(repeating: one, count: limit + 1)))))
        #expect(await eventually { bridge.notice == .tooManyItemsFromMac(limit: limit) })
        #expect(pasteboard.writes == 0)
    }

    @Test func anImageWhoseFileCannotBeMadeIsReadAsDataUnderTheSameBounds() async throws {
        let png = ClipboardFixture.image(.png), type = UTType.png.identifier
        let provider = NoFileProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type, visibility: .all) { completion in
            completion(png, nil)
            return nil
        }
        #expect(try await LocalClipboardReader.image(of: provider, type: type, budget: 1 << 20, limits: .standard) == .loaded(png))
        #expect(provider.fileAttempts == 1)                              // the file path was tried first and failed
        #expect(try await LocalClipboardReader.image(of: provider, type: type, budget: png.count - 1, limits: .standard) == .tooLarge(png.count))
        var tight = ClipboardLimits.standard
        tight.imagePixels = 1
        #expect(try await LocalClipboardReader.image(of: provider, type: type, budget: 1 << 20, limits: tight) == .invalid)
    }

    // MARK: Send completion ordering and revocation
    //
    // Interleavings are forced with `FakeAccessoryWire.atNextClipboardWrite`
    // and held writes, never with delays: `eventually` only waits for an
    // outcome that is already determined.

    nonisolated static let notSubmitted: [AccessoryOutcome] = [.busy, .tooLarge(limit: 4), .unavailable, .cancelled, .failed]

    /// The Mac announces a copy just as our send completes (before or after the
    /// writer returns): the request follows the send in wire order, so its answer
    /// reflects the send, and a different Mac copy is applied, not dropped.
    @Test(arguments: [FakeAccessoryWire.Moment.inside, .after])
    func aMacCopyAnnouncedAsOurSendCompletesIsApplied(_ moment: FakeAccessoryWire.Moment) async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.atNextClipboardWrite(moment) { bridge.handle(.remoteChanged) }
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { wire.requests == 1 })
        #expect(wire.texts == ["A"] && wire.sent.last == ClipboardWire.request)       // the request after the send
        bridge.handle(.content(mac("B, copied on the Mac after A")))
        #expect(await eventually { pasteboard.items == text("B, copied on the Mac after A") })
        #expect(pasteboard.writes == 1 && bridge.outstandingEchoCount == 0)
    }

    /// The same announcement, but the answer is the Mac's echo of our copy: not
    /// applied, and resolved, so a later identical Mac copy is applied.
    @Test(arguments: [FakeAccessoryWire.Moment.inside, .after])
    func anEchoAnnouncedAsOurSendCompletesIsSuppressedAndResolved(_ moment: FakeAccessoryWire.Moment) async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.atNextClipboardWrite(moment) { bridge.handle(.remoteChanged) }
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("A", extra: true)))
        #expect(await eventually { !bridge.hasRequestInFlight })
        #expect(pasteboard.writes == 0 && bridge.outstandingEchoCount == 0)
        bridge.handle(.remoteChanged)                                   // a real, identical Mac copy
        #expect(await eventually { wire.requests == 2 })
        bridge.handle(.content(mac("A", extra: true)))
        #expect(await eventually { pasteboard.writes == 1 })
    }

    /// The delayed echo of our copy answers a request the Mac has since
    /// overtaken with a newer copy: the echo is never applied, the newer copy is.
    @Test func aNewerMacCopyWinsOverTheDelayedEchoOfOurOwn() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { wire.texts == ["A"] })
        bridge.handle(.remoteChanged)                                   // the Mac applied A
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.remoteChanged)                                   // then copied B
        bridge.handle(.content(mac("A", extra: true)))                  // the answer: A, older than B
        #expect(await eventually { wire.requests == 2 })
        #expect(pasteboard.writes == 0)
        bridge.handle(.content(mac("B")))
        #expect(await eventually { pasteboard.items == text("B") && pasteboard.writes == 1 })
        #expect(bridge.outstandingEchoCount == 0)
    }

    /// Submitted, then the scene went to the background before the outcome
    /// arrived: no notice, still an expected echo (same memory), and the Mac's
    /// late echo after the return is not applied.
    @Test func aSendSubmittedAcrossABackgroundRevocationStaysAnExpectedEcho() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.held = true
        pasteboard.copy(text("A"))
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.waiting == 1 })                 // being written: possibly delivered
        bridge.revoke(.background)
        wire.release()
        #expect(await eventually { wire.texts == ["A"] && !bridge.isSending })
        #expect(bridge.outstandingEchoCount == 1 && bridge.notice == nil)
        bridge.grant(grant(2))
        bridge.handle(.remoteChanged)                                   // the Mac's late notice of A
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("A", extra: true)))
        #expect(await eventually { !bridge.hasRequestInFlight })
        await settle()
        #expect(pasteboard.writes == 0 && pasteboard.items == text("A") && bridge.outstandingEchoCount == 0)
    }

    /// A newer copy made in the background after a submitted send: the late
    /// echo of the earlier send never overwrites it, and the Mac reporting
    /// that send does not make the newer copy the older one. The next paste
    /// sends it; one that cannot be shared leaves the paste to the Mac.
    @Test(arguments: [false, true])
    func theLateEchoOfASendSubmittedBeforeTheBackgroundNeverOverwritesANewerCopy(_ newerIsSendable: Bool) async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.held = true
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { wire.waiting == 1 })
        bridge.revoke(.background)
        wire.release()
        #expect(await eventually { wire.texts == ["A"] && !bridge.isSending })
        let newer: [ClipboardItem] = newerIsSendable ? text("B") : [["public.file-url": Data("file:///private/b".utf8)]]
        pasteboard.copy(newer)                                          // B, while in the background
        bridge.grant(grant(2))
        bridge.handle(.remoteChanged)
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("A", extra: true)))                  // the Mac's late echo of A
        #expect(await eventually { !bridge.hasRequestInFlight })
        await settle()
        #expect(pasteboard.items == newer && pasteboard.writes == 0 && wire.texts == ["A"])
        #expect(await pastes(bridge))
        #expect(wire.texts == (newerIsSendable ? ["A", "B"] : ["A"]))
    }

    /// A memory reset (lock, end) while a send is being written: its outcome
    /// belongs to the earlier memory and is neither recorded nor reported.
    @Test(arguments: ["lock", "background then lock", "end"])
    func aSendCompletingAfterAMemoryResetIsNotRecorded(_ path: String) async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.held = true
        pasteboard.copy(text("A"))
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.waiting == 1 })
        switch path {
        case "lock": bridge.revoke(.deviceLock)
        case "background then lock": bridge.revoke(.background); bridge.revoke(.deviceLock)
        default: bridge.end()
        }
        wire.release()
        #expect(await eventually { wire.texts == ["A"] && !bridge.isSending })
        #expect(bridge.outstandingEchoCount == 0 && bridge.notice == nil)
    }

    /// Recorded across a background revocation, then forgotten at the lock.
    @Test func aLockAfterTheOutcomeForgetsTheExpectedEcho() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.held = true
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { wire.waiting == 1 })
        bridge.revoke(.background)
        #expect(!bridge.isSending)
        wire.release()
        #expect(await eventually { bridge.outstandingEchoCount == 1 })
        bridge.revoke(.deviceLock)
        #expect(bridge.outstandingEchoCount == 0)
    }

    /// Not submitted: reported, not an expected echo, and the send is over; the
    /// Mac's identical clipboard is then copied, not taken for an echo.
    @Test(arguments: notSubmitted)
    func aSendThatWasNotSubmittedIsNotAnExpectedEcho(_ outcome: AccessoryOutcome) async {
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.outcome = outcome
        pasteboard.copy(text("A"))
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.texts == ["A"] && !bridge.isSending })
        let expected: ClipboardBridge.Notice? = switch outcome {
        case .busy: .busy
        case .tooLarge(let limit): .tooLargeToSend(bytes: wire.sent.last?.count ?? 0, limit: limit)
        case .unavailable: .unavailable
        default: nil
        }
        #expect(bridge.notice == expected && bridge.outstandingEchoCount == 0)
        wire.outcome = .submitted
        bridge.receiveManual()
        #expect(await eventually { wire.requests == 1 })
        bridge.handle(.content(mac("A", extra: true)))
        #expect(await eventually { bridge.notice == .copiedFromMac })
        #expect(pasteboard.writes == 1)
    }

    /// Back-to-back Sends: refused while the first is still being written,
    /// accepted from the moment it has completed, never a spurious "busy".
    @Test func aManualSendRightAfterTheLastOneCompletesIsAccepted() async {
        let bridge = bridge(automatic: false)
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        let seen = NoticeLog()
        pasteboard.copy(text("A"))
        wire.atNextClipboardWrite(.inside) {
            bridge.sendManual([ProviderProbe().provider([(ClipboardFormats.text, Data("early".utf8))])])
            seen.notices.append(bridge.notice)
        }
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { bridge.notice == .sentToMac })
        #expect(seen.notices == [.busy] && wire.texts == ["A"])
        wire.atNextClipboardWrite(.after) {
            seen.sending.append(bridge.isSending)
            bridge.sendManual([ProviderProbe().provider([(ClipboardFormats.text, Data("C".utf8))])])
            seen.notices.append(bridge.notice)
        }
        bridge.sendManual([ProviderProbe().provider([(ClipboardFormats.text, Data("B".utf8))])])
        #expect(await eventually { wire.texts == ["A", "B", "C"] })
        #expect(seen.sending == [false] && seen.notices == [.busy, .sentToMac])
        #expect(await eventually { !bridge.isSending } && bridge.outstandingEchoCount == 3)
    }

    /// Whatever the outcome, the send is over in the step that learns it.
    @Test(arguments: [AccessoryOutcome.submitted] + notSubmitted)
    func noSendStaysInProgressOnceItsOutcomeIsKnown(_ outcome: AccessoryOutcome) async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.outcome = outcome
        let seen = NoticeLog()
        wire.atNextClipboardWrite(.after) { seen.sending.append(bridge.isSending) }
        pasteboard.copy(text("A"))
        paste(bridge)
        #expect(await eventually { seen.sending.count == 1 })
        #expect(seen.sending == [false])
    }

    /// Queued behind another write, then revoked before its turn: never sent,
    /// the send is over, and its paste pastes nothing.
    @Test func aSendCancelledInTheQueueEndsTheSend() async {
        let bridge = bridge()
        wire.held = true
        bridge.grant(grant(1))                                          // the 0x15 enable is held
        #expect(await eventually { wire.waiting == 1 })
        pasteboard.copy(text("A"))
        guard case .after(let transfer) = paste(bridge) else { Issue.record("the paste did not wait for a transfer"); return }
        #expect(await eventually { bridge.messagesQueued == 2 })        // read, encoded, queued behind the enable
        #expect(bridge.isSending)
        bridge.revoke(.background)
        wire.release()
        #expect(await eventually { !bridge.isSending })
        #expect(await !transfer.value)
        #expect(wire.texts.isEmpty && bridge.outstandingEchoCount == 0)
    }

    // MARK: Answers before request dispatch
    //
    // Answers carry no request identity. Interleavings are forced with held
    // writes and `atNextClipboardWrite`/`atNextRequest`, never with delays.

    /// Request #1 is submitted, then abandoned; A is copied and its write is
    /// held; #2 is queued behind it. Returns once #2 is queued, not dispatched.
    private func abandonARequestThenQueueAnotherBehindAHeldSend(_ abandon: String) async -> ClipboardBridge {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        bridge.handle(.remoteChanged)                                   // #1: the Mac has X
        #expect(await eventually { wire.requests == 1 })
        wire.held = true
        switch abandon {
        case "background":
            bridge.revoke(.background)                                  // #1 abandoned; its answer still to come
            pasteboard.copy(text("A"))
            bridge.grant(grant(2))                                      // A, copied in the background
        default:
            bridge.setAutomaticSync(false)                              // #1 abandoned
            bridge.setAutomaticSync(true)
            pasteboard.copy(text("A"))
        }
        // Sent with Send: a paste would not send A while the Mac's announced copy is unknown here.
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { wire.waiting == 1 })                 // A is being written
        bridge.handle(.remoteChanged)                                   // #2, queued behind A: the Mac now has A
        #expect(bridge.hasRequestInFlight && wire.requests == 1)
        return bridge
    }

    /// The only notices these sequences may show: none, or that of the send of A.
    private static let ownNotices: [ClipboardBridge.Notice?] = [nil, .sentToMac]

    /// #2's own answer (the Mac's echo of A) after #2 is dispatched: taken by
    /// #2, resolving A; A is never overwritten.
    private func answerTheQueuedRequest(_ bridge: ClipboardBridge, requests: Int = 2) async {
        #expect(await eventually { wire.requests == requests && !bridge.isSending })
        #expect(bridge.hasRequestInFlight)                              // #2 still waits for its own answer
        bridge.handle(.content(mac("A", extra: true)))
        #expect(await eventually { !bridge.hasRequestInFlight })
        #expect(pasteboard.items == text("A") && pasteboard.writes == 0 && bridge.outstandingEchoCount == 0)
    }

    /// The abandoned request's answer (X, older than A) arrives before #2 is
    /// dispatched: while A is written, as A completes, or after A completes and
    /// before #2 leaves the queue. It is not #2's answer and is ignored.
    @Test(arguments: ["background", "automatic sync off"], ["while A is written", "as A completes", "after A completes"])
    func aStaleAnswerBeforeTheNewRequestIsDispatchedIsIgnored(_ abandon: String, _ moment: String) async {
        let bridge = await abandonARequestThenQueueAnotherBehindAHeldSend(abandon)
        let stale: @MainActor () -> Void = { bridge.handle(.content(mac("X: the Mac before A"))) }
        switch moment {
        case "while A is written": stale()
        case "as A completes": wire.atNextClipboardWrite(.inside, stale)
        default: wire.atNextClipboardWrite(.after, stale)
        }
        wire.release()
        await answerTheQueuedRequest(bridge)
    }

    /// The same for a stale oversize notice: neither reported nor taken as #2's answer.
    @Test(arguments: ["while A is written", "as A completes", "after A completes"])
    func aStaleOversizeNoticeBeforeTheNewRequestIsDispatchedIsIgnored(_ moment: String) async {
        let bridge = await abandonARequestThenQueueAnotherBehindAHeldSend("background")
        let seen = NoticeLog()
        let stale: @MainActor () -> Void = {
            bridge.handle(.oversize(compressed: 9 << 20))
            seen.notices.append(bridge.notice)
        }
        switch moment {
        case "while A is written": stale()
        case "as A completes": wire.atNextClipboardWrite(.inside, stale)
        default: wire.atNextClipboardWrite(.after, stale)
        }
        wire.release()
        #expect(await eventually { seen.notices.count == 1 })
        #expect(seen.notices.allSatisfy(Self.ownNotices.contains))      // never the oversize notice
        await answerTheQueuedRequest(bridge)
        #expect(Self.ownNotices.contains(bridge.notice))
    }

    /// A request's own answer can be read before its outcome reaches the bridge:
    /// from dispatch on, it is taken.
    @Test func anAnswerReadBeforeTheRequestsOutcomeIsTaken() async {
        let bridge = bridge()
        bridge.grant(grant(1))
        #expect(await eventually { wire.enables == 1 })
        wire.atNextRequest(.inside) { bridge.handle(.content(mac("B, from the Mac"))) }
        bridge.handle(.remoteChanged)
        #expect(await eventually { pasteboard.items == text("B, from the Mac") })
        #expect(pasteboard.writes == 1 && !bridge.hasRequestInFlight)
    }

    /// A request that was not submitted ends its fetch in the step that learns
    /// it: a late answer or oversize notice read right after is not taken for it.
    /// The request waits behind the held enable, so its outcome is awaited
    /// before it is known: the late events run before that awaiter resumes.
    @Test(arguments: notSubmitted)
    func aRequestThatWasNotSubmittedTakesNoAnswer(_ outcome: AccessoryOutcome) async {
        let bridge = bridge(automatic: false)
        wire.held = true
        bridge.grant(grant(1))                                          // the 0x15 enable is held
        #expect(await eventually { wire.waiting == 1 })
        let seen = NoticeLog()
        wire.atNextRequest(.inside) {
            wire.outcome = outcome                                      // this request's outcome only
            Task { @MainActor in                                        // the first job once it is returned
                bridge.handle(.content(mac("X")))
                bridge.handle(.oversize(compressed: 9 << 20))
                seen.notices.append(bridge.notice)
            }
        }
        bridge.receiveManual()
        wire.release()
        #expect(await eventually { seen.notices.count == 1 })
        let expected: ClipboardBridge.Notice = outcome == .busy ? .busy : .unavailable
        #expect(seen.notices == [expected] && !bridge.hasRequestInFlight)
        #expect(pasteboard.writes == 0 && bridge.notice == expected)
    }

    // MARK: Abandoned queued requests

    /// The first fetch remains queued behind the monitoring write when it
    /// is abandoned (Sync off, then on, same
    /// grant); A and then #2 queue behind it. #1's request is cancelled at its
    /// turn and never sent, so no answer to it can exist: the Mac receives the
    /// enable, A and #2, in that order. An unsolicited answer before #2 leaves
    /// is still ignored, #1's cancellation is silent, and #2 (automatic or a
    /// manual Receive) takes its own answer.
    @Test(arguments: ["automatic", "manual"], [FakeAccessoryWire.Moment.inside, .after])
    func anAbandonedQueuedRequestIsNeverSentAndTheNewerFetchTakesItsOwnAnswer(_ newer: String,
                                                                            _ moment: FakeAccessoryWire.Moment) async {
        let bridge = bridge()
        wire.held = true
        bridge.grant(grant(1))                                          // the 0x15 enable is held
        #expect(await eventually { wire.waiting == 1 })
        bridge.handle(.remoteChanged)                                   // #1, queued behind the enable
        bridge.setAutomaticSync(false)                                  // #1 abandoned in the queue, same grant
        bridge.setAutomaticSync(true)
        pasteboard.copy(text("A"))
        bridge.sendManual(pasteboard.pasteControlProviders)
        #expect(await eventually { bridge.messagesQueued == 3 })        // A, queued behind #1
        if newer == "manual" { bridge.receiveManual() } else { bridge.handle(.remoteChanged) }   // #2, behind A
        #expect(bridge.hasRequestInFlight && bridge.messagesQueued == 4)
        let seen = NoticeLog()
        wire.atNextClipboardWrite(moment) {                             // as A is written, or right after: before #2 leaves
            bridge.handle(.content(mac("X: unsolicited, older than A")))
            bridge.handle(.oversize(compressed: 9 << 20))
            seen.notices.append(bridge.notice)
        }
        wire.release()
        #expect(await eventually { wire.requests == 1 && !bridge.isSending })
        #expect(wire.sent.map { $0[0] } == [0x15, 0x1F, 0x0B])          // wire order: #1 never left
        // Silent cancellation, nothing taken early: no notice but that of the send of A.
        #expect(seen.notices.count == 1 && seen.notices.allSatisfy(Self.ownNotices.contains))
        #expect(Self.ownNotices.contains(bridge.notice))
        await answerTheQueuedRequest(bridge, requests: 1)
        #expect(newer == "manual" ? bridge.notice == .alreadyHere : Self.ownNotices.contains(bridge.notice))
        #expect(wire.sent.map { $0[0] } == [0x15, 0x1F, 0x0B])
    }

    /// A request queued behind another write and revoked before its turn
    /// (background, lock) is cancelled, never sent, silently. After the new
    /// grant, a new request leaves after it and takes its own answer.
    @Test(arguments: [RevocationReason.background, .deviceLock])
    func aQueuedRequestRevokedBeforeItsTurnIsNeverSent(_ reason: RevocationReason) async {
        let bridge = bridge(automatic: false)
        wire.held = true
        bridge.grant(grant(1))                                          // the 0x15 enable is held
        #expect(await eventually { wire.waiting == 1 })
        bridge.receiveManual()                                          // #1, queued behind the enable
        bridge.revoke(reason)
        wire.release()
        bridge.grant(grant(2))
        bridge.receiveManual()                                          // #2, queued behind #1
        #expect(await eventually { wire.requests == 1 })                // #2 left: #1's turn is over
        #expect(wire.sent.map { $0[0] } == [0x15, 0x0B] && bridge.messagesQueued == 3 && bridge.notice == nil)
        bridge.handle(.content(mac("from the Mac")))
        #expect(await eventually { bridge.notice == .copiedFromMac })
        #expect(pasteboard.items == text("from the Mac") && wire.requests == 1)
    }
}

/// Main-actor observations made inside a forced interleaving.
@MainActor final class NoticeLog {
    var notices: [ClipboardBridge.Notice?] = []
    var sending: [Bool] = []
}

@Suite("Pasteboard mark of content written from a Mac")
@MainActor struct PasteboardMarkTests {
    /// On a pasteboard of the test's own, never the general one: what is
    /// written from a Mac carries the mark and keeps its content, and the
    /// next copy removes the mark.
    @Test func contentWrittenFromAMacIsMarkedUntilTheNextCopy() {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let pasteboard = SystemPasteboard(board)
        #expect(!pasteboard.holdsMacContent && !pasteboard.mayHaveShareableContent)
        let count = pasteboard.changeCount
        pasteboard.write([[ClipboardFormats.text: Data("synthetic, from the Mac".utf8)],
                          [ClipboardFormats.text: Data("second item".utf8)]])
        #expect(pasteboard.holdsMacContent && pasteboard.mayHaveShareableContent && pasteboard.changeCount != count)
        #expect(board.strings == ["synthetic, from the Mac", "second item"])
        board.string = "synthetic, copied here"
        #expect(!pasteboard.holdsMacContent && pasteboard.mayHaveShareableContent)
    }
}

private extension ClipboardBridge.Paste {
    var isNow: Bool { if case .now = self { true } else { false } }
    var isDeclined: Bool { if case .declined = self { true } else { false } }
}
