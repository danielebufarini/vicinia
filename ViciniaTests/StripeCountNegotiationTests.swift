// Vicinia tests — the stripe count of the video answer: an answer settles the
// offered stream (four stripes, or one picture for an Internet connection)
// only by confirming its count or by naming none.
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import Vicinia

@Suite("Stripe count negotiation")
struct StripeCountNegotiationTests {
    private typealias A = SyntheticAnswer

    /// An answer settles the offered stream only by confirming its count or by
    /// naming none; every other count is refused instead of being taken for
    /// the offered structure.
    @Test func anAnswerMustConfirmTheOfferedCountOrNameNone() {
        #expect(MediaOffer.answerConfirms(tiles: 4, offered: 4) && MediaOffer.answerConfirms(tiles: nil, offered: 4))
        for answered in [0, 1, 2, 3, 5, 8, -1, Int.max] {
            #expect(!MediaOffer.answerConfirms(tiles: answered, offered: 4), "answered \(answered)")
        }
    }

    /// Each field of the video answer's stream description is read by itself:
    /// the count does not depend on the canvas or the LTRP flag being there.
    @Test func theAnswersCountIsReadWithoutItsOtherFields() throws {
        func answer(_ stream: [UInt8]) throws -> [UInt8] {
            let video = A.field(1, 1) + A.field(2, 1) + A.message(5, stream) + A.field(14, 2)
            return A.body(audio: try A.plist(A.audioBlob(), mode: 8), video: try A.plist(video, mode: 7))
        }
        typealias V = MediaOffer.VideoAnswer
        let source = A.field(1, 1_461_739_152), canvas = A.field(4, 2752) + A.field(5, 2024)
        let whole = try answer(source + canvas + A.field(6, 4) + A.field(7, 1))
        #expect(MediaOffer.videoAnswer(whole) == V(tiles: 4, ltrp: .enabled))
        #expect(MediaOffer.videoLTRP(inAnswer: whole) == .enabled)
        let bare = try answer(A.field(6, 1))                                        // no canvas
        #expect(MediaOffer.canvas(inAnswer: bare) == nil)
        #expect(MediaOffer.videoAnswer(bare) == V(tiles: 1, ltrp: .absent("no field 5.7")))
        #expect(MediaOffer.videoAnswer(try answer(source + canvas)).tiles == nil)   // no count is not a count of zero
        #expect(MediaOffer.videoAnswer(try answer(source + canvas + A.field(6, 0))).tiles == 0)
        #expect(MediaOffer.videoAnswer(try answer(canvas + A.field(6, UInt64.max))).tiles == Int.max)
        var message = [UInt8](repeating: 0, count: 16); message[1] = 2              // an answer without blobs
        #expect(MediaOffer.videoAnswer(message) == V(tiles: nil, ltrp: .unparseable("answer layout")))
    }
}

@Suite("Stripe count negotiation in a session", .serialized)
struct StripeCountSessionTests {
    private typealias A = SyntheticAnswer
    private static let pinHost = "127.0.0.83"

    private func eventually(_ timeout: Duration = .seconds(8), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private struct Outcome {
        let phases: [SessionPhase], issue: ConnectionIssue?
        /// The session's failure, and what it recorded about the stripe count of offer 1 and about that offer.
        let failure: String?, tiles: String?, offer: String?
    }

    /// A session with a host whose video answer carries `stream`, run to the
    /// end of the media negotiation.
    private func negotiate(stream: [UInt8], mode: ConnectionMode = .localNetwork,
                           afterAnswer: ((HPSSSession, DesktopUpdateMailbox, FakeControlPeer, Recorder<SessionPhase>) async -> Void)? = nil) async throws -> Outcome {
        try? HostKeyPinStore.forget(host: Self.pinHost)
        defer { try? HostKeyPinStore.forget(host: Self.pinHost) }
        let video = A.field(1, 1) + A.field(2, 1) + A.message(5, stream) + A.field(14, 2)
        let peer = FakeControlPeer(answer: A.body(audio: try A.plist(A.audioBlob(), mode: 8), video: try A.plist(video, mode: 7)))
        let host = try FakeHost(behavior: .valid)
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await host.start()
        defer { host.stop() }
        var config = SessionConfiguration(host: Self.pinHost, port: ConnectionEndpoint.defaultPort, username: "tester",
                                          logicalWidth: FakeControlPeer.logical.width, logicalHeight: FakeControlPeer.logical.height,
                                          hardwareModel: "test", osBuild: "test", osVersion: (27, 2, 1))
        config.mode = mode
        let evidence = EvidenceLog(), phases = Recorder<SessionPhase>(), issues = Recorder<ConnectionIssue>()
        let mailbox = DesktopUpdateMailbox()
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: mailbox, evidence: evidence)
        let session = HPSSSession(config: config, password: SecretBytes("correct horse"), pipeline: pipeline, evidence: evidence,
                                  channel: ControlChannel(host: "127.0.0.1", port: port),
                                  onPhase: { phase, _, issue in phases.add(phase); if let issue { issues.add(issue) } })
        await session.bindInput(epoch: { _, _ in }, cursor: { _, _ in })
        let run = Task { await session.run() }
        #expect(await eventually { phases.all.contains(.awaitingRandomAccess) || phases.all.contains(.failed) })
        if let afterAnswer {
            #expect(await eventually { evidence.value("media.canvas") != nil })
            await afterAnswer(session, mailbox, peer, phases)
        }
        let outcome = Outcome(phases: phases.all, issue: issues.all.last, failure: evidence.value("session.failure"),
                              tiles: evidence.value("media.tiles.offer1"), offer: evidence.value("media.offer.1"))
        await session.disconnect()
        await run.value
        return outcome
    }

    /// The host's answer: its video source and, when asked, the canvas of the fake display (`extraRows` taller), with `count` as its stripe count.
    private func stream(count: UInt64?, canvas: Bool = true, extraRows: Int = 0) -> [UInt8] {
        A.field(1, 0x60) + (canvas ? A.field(4, UInt64(FakeControlPeer.backing.width))
                                + A.field(5, UInt64(FakeControlPeer.backing.height + extraRows)) : [])
            + (count.map { A.field(6, $0) } ?? []) + A.field(7, 1)
    }

    /// A complete dependent picture starts the real media queue's recovery timer.
    private func sendDependentPicture(_ pipeline: MediaPipeline) {
        pipeline.queue.sync {
            pipeline.updateStripeMap([0x60: 0])
            var packet = ByteWriter()
            packet.u8(0x80); packet.u8(0x80 | 100); packet.u16(1); packet.u32(800); packet.u32(0x60)
            packet.append([0x02, 0x01, 0x80])
            pipeline.ingest(Data(packet.bytes), arrival: DispatchTime.now().uptimeNanoseconds)
        }
    }

    @Test func anInternetDesktopCanArriveDuringRecoveryAfterTheOrdinaryTransitionLimit() async throws {
        let result = try await negotiate(stream: stream(count: 1), mode: .internet) { session, mailbox, _, _ in
            sendDependentPicture(session.pipeline)
            try? await Task.sleep(for: .milliseconds(4400))
            #expect(session.pipeline.counters.snapshot.recoveryRetries > 0)
            #expect(await session.phase == .awaitingRandomAccess)
            let layout = StripeLayout(rule: .codedStack, stripeCount: 1, canvasWidth: 2328, canvasHeight: 1200,
                                      pictureWidth: 2328, pictureHeight: 1200, cropTop: 0, visibleHeight: 1200)
            mailbox.reset(generation: 77, layout: layout)
            for offer: UInt64 in [2, 1] {
                await session.markPresented(DesktopPresentation(generation: 77, offerID: offer, geometry: FakeControlPeer.geometry,
                                                                nanos: DispatchTime.now().uptimeNanoseconds))
                if offer == 2 { #expect(await session.phase == .awaitingRandomAccess) }
            }
        }
        #expect(result.phases.last == .streaming && result.issue == nil)
    }

    @Test func aSilentInternetStreamFailsAsVideoAtTheOrdinaryLimit() async throws {
        let result = try await negotiate(stream: stream(count: 1), mode: .internet) { session, _, _, phases in
            let start = ContinuousClock.now
            #expect(await eventually(.seconds(5)) { phases.all.last == .failed })
            #expect(ContinuousClock.now - start > .seconds(3))
            #expect(session.pipeline.counters.snapshot.recoveryRequests == 0)
        }
        #expect(result.issue == .mediaPathFailed)
    }

    @Test func replacingAnInternetOfferCannotRenewTheFirstPictureBudget() async throws {
        let result = try await negotiate(stream: stream(count: 1), mode: .internet) { session, _, peer, phases in
            let start = ContinuousClock.now
            sendDependentPicture(session.pipeline)
            try? await Task.sleep(for: .seconds(2))
            do { try await peer.sendMediaInit() } catch { Issue.record("media init failed: \(error)") }
            #expect(await eventually { session.pipeline.counters.snapshot.recoveryRequests == 1 })
            #expect(await eventually { phases.all.filter { $0 == .awaitingRandomAccess }.count == 2 })
            sendDependentPicture(session.pipeline)
            try? await Task.sleep(until: start + .milliseconds(6400), clock: .continuous)
            #expect(await session.phase == .awaitingRandomAccess)
            try? await Task.sleep(until: start + .milliseconds(7600), clock: .continuous)
            #expect(await session.phase == .failed)
        }
        #expect(result.issue == .mediaPathFailed && result.phases.filter { $0 == .failed }.count == 1)
    }

    @Test func theFirstPictureLimitStillAppliesWhileTheHostReconfigures() async throws {
        let result = try await negotiate(stream: stream(count: 1), mode: .internet) { session, _, peer, phases in
            let start = ContinuousClock.now
            sendDependentPicture(session.pipeline)
            try? await Task.sleep(for: .milliseconds(4400))
            do { try await peer.sendChangedLayout() } catch { Issue.record("layout change failed: \(error)") }
            #expect(await eventually { phases.all.last == .hostReconfiguring })
            try? await Task.sleep(until: start + .milliseconds(7600), clock: .continuous)
            #expect(await session.phase == .failed)
        }
        #expect(result.issue == .mediaPathFailed)
    }

    @Test func exhaustedInternetRecoveryEndsTheSessionOnce() async throws {
        let result = try await negotiate(stream: stream(count: 1), mode: .internet) { session, _, _, phases in
            sendDependentPicture(session.pipeline)
            #expect(await eventually { phases.all.last == .failed })
            #expect(session.pipeline.counters.snapshot.recoveryGiveUps == 1)
        }
        #expect(result.issue == .mediaPathFailed && result.phases.filter { $0 == .failed }.count == 1)
    }

    @Test func cancelledInternetRecoveryIgnoresThePreviousOffersFailure() async throws {
        let result = try await negotiate(stream: stream(count: 1), mode: .internet) { session, _, peer, phases in
            let pipeline = session.pipeline
            let previous = pipeline.queue.sync { pipeline.onFailure }
            #expect(previous != nil)
            do { try await peer.sendMediaInit() } catch { Issue.record("media init failed: \(error)") }
            #expect(await eventually { phases.all.filter { $0 == .awaitingRandomAccess }.count == 2 })
            sendDependentPicture(pipeline)
            #expect(await eventually { pipeline.counters.snapshot.recoveryRequests > 0 })
            previous?("no random-access picture")
            #expect(await eventually { pipeline.counters.snapshot.recoveryRetries > 0 })
            #expect(await session.phase == .awaitingRandomAccess)
            await session.disconnect()
            #expect(pipeline.queue.sync { pipeline.nextDeadline == nil && pipeline.onFailure == nil })
        }
        #expect(result.phases.last == .idle && result.issue == nil)
    }

    /// An answer that confirms the four stripes, or names no count, is
    /// accepted, with or without a canvas of its own.
    @Test func anAnswerConfirmingTheOfferIsAccepted() async throws {
        for (count, canvas, recorded) in [(UInt64?(4), true, "offered 4 answered 4"), (4, false, "offered 4 answered 4"),
                                          (nil, true, "offered 4 answered none")] {
            let outcome = try await negotiate(stream: stream(count: count, canvas: canvas))
            #expect(outcome.phases.contains(.awaitingRandomAccess) && !outcome.phases.contains(.failed), "\(recorded): \(outcome)")
            #expect(outcome.tiles == recorded && outcome.failure == nil)
        }
    }

    /// Any other answered count ends the negotiation with a readable reason:
    /// the stream is never received as if it were the offered one.
    @Test func anAnswerOfAnotherCountIsRefused() async throws {
        for count: UInt64 in [1, 2, 0, 5] {
            let outcome = try await negotiate(stream: stream(count: count))
            #expect(outcome.phases.contains(.failed) && !outcome.phases.contains(.awaitingRandomAccess), "\(count): \(outcome)")
            #expect(outcome.issue == .unsupportedHost && outcome.tiles == "offered 4 answered \(count) rejected")
            #expect(outcome.failure?.hasSuffix("the Mac answered \(count) stripe pictures per update to an offer of 4") == true)
        }
    }

    /// An Internet connection offers one picture per update in its own
    /// negotiator mode. An answer that names no count, or one, settles it,
    /// also with a canvas the host rounded up beyond the display.
    @Test func anInternetConnectionNegotiatesOnePicture() async throws {
        for (count, extraRows, recorded) in [(UInt64?.none, 0, "offered 1 answered none"), (1, 0, "offered 1 answered 1"),
                                             (nil, 16, "offered 1 answered none")] {
            let outcome = try await negotiate(stream: stream(count: count, extraRows: extraRows), mode: .internet)
            #expect(outcome.phases.contains(.awaitingRandomAccess) && !outcome.phases.contains(.failed), "\(recorded): \(outcome)")
            #expect(outcome.tiles == recorded && outcome.failure == nil)
            #expect(outcome.offer?.contains("mode 5, flags 0x4, tiles 1,") == true)
        }
        let local = try await negotiate(stream: stream(count: 4))
        #expect(local.offer?.contains("mode 7, flags 0x5, tiles 4,") == true)
    }

    /// Four stripes are not the one picture an Internet connection asked for,
    /// and a canvas is the display's: padded only for a single picture, and
    /// then by less than the padding limit.
    @Test func anInternetAnswerOfAnotherStructureIsRefused() async throws {
        let stripes = try await negotiate(stream: stream(count: 4), mode: .internet)
        #expect(stripes.phases.contains(.failed) && !stripes.phases.contains(.awaitingRandomAccess))
        #expect(stripes.issue == .unsupportedHost && stripes.tiles == "offered 1 answered 4 rejected")
        for (mode, count, extraRows) in [(ConnectionMode.internet, UInt64?.none, ConnectionMode.paddingLimit), (.localNetwork, 4, 16)] {
            let outcome = try await negotiate(stream: stream(count: count, extraRows: extraRows), mode: mode)
            #expect(outcome.phases.contains(.failed) && !outcome.phases.contains(.awaitingRandomAccess), "\(mode): \(outcome)")
            #expect(outcome.failure?.hasSuffix("media canvas disagrees with authoritative single-display layout") == true)
        }
    }
}
