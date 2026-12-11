// Vicinia tests — the stripe count of the video answer: an answer settles the
// offered four-stripe stream only by confirming its count or by naming none.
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
        #expect(MediaOffer.answerConfirms(tiles: 4) && MediaOffer.answerConfirms(tiles: nil))
        for answered in [0, 1, 2, 3, 5, 8, -1, Int.max] {
            #expect(!MediaOffer.answerConfirms(tiles: answered), "answered \(answered)")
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
        /// The session's failure, and what it recorded about the stripe count of offer 1.
        let failure: String?, tiles: String?
    }

    /// A session with a host whose video answer carries `stream`, run to the
    /// end of the media negotiation.
    private func negotiate(stream: [UInt8]) async throws -> Outcome {
        try? HostKeyPinStore.forget(host: Self.pinHost)
        defer { try? HostKeyPinStore.forget(host: Self.pinHost) }
        let video = A.field(1, 1) + A.field(2, 1) + A.message(5, stream) + A.field(14, 2)
        let peer = FakeControlPeer(answer: A.body(audio: try A.plist(A.audioBlob(), mode: 8), video: try A.plist(video, mode: 7)))
        let host = try FakeHost(behavior: .valid)
        host.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await host.start()
        defer { host.stop() }
        let config = SessionConfiguration(host: Self.pinHost, port: ConnectionEndpoint.defaultPort, username: "tester",
                                          logicalWidth: FakeControlPeer.logical.width, logicalHeight: FakeControlPeer.logical.height,
                                          hardwareModel: "test", osBuild: "test", osVersion: (27, 2, 1))
        let evidence = EvidenceLog(), phases = Recorder<SessionPhase>(), issues = Recorder<ConnectionIssue>()
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: DesktopUpdateMailbox(), evidence: evidence)
        let session = HPSSSession(config: config, password: SecretBytes("correct horse"), pipeline: pipeline, evidence: evidence,
                                  channel: ControlChannel(host: "127.0.0.1", port: port),
                                  onPhase: { phase, _, issue in phases.add(phase); if let issue { issues.add(issue) } })
        await session.bindInput(epoch: { _, _ in }, cursor: { _, _ in })
        let run = Task { await session.run() }
        #expect(await eventually { phases.all.contains(.awaitingRandomAccess) || phases.all.contains(.failed) })
        let outcome = Outcome(phases: phases.all, issue: issues.all.last, failure: evidence.value("session.failure"),
                              tiles: evidence.value("media.tiles.offer1"))
        await session.disconnect()
        await run.value
        return outcome
    }

    /// The host's answer: its video source and, when asked, the canvas of the fake display, with `count` as its stripe count.
    private func stream(count: UInt64?, canvas: Bool = true) -> [UInt8] {
        A.field(1, 0x60) + (canvas ? A.field(4, UInt64(FakeControlPeer.backing.width)) + A.field(5, UInt64(FakeControlPeer.backing.height)) : [])
            + (count.map { A.field(6, $0) } ?? []) + A.field(7, 1)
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
}
