// Vicinia tests — the reception statistics of receiver reports (RFC 3550) and
// the report blocks a media leg sends for its video stripe group and its audio.
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import Vicinia

private let ms: UInt64 = 1_000_000
private let wait = ReceptionStatistics.reorderWaitNanos

@Suite("Receiver report statistics")
struct ReceptionStatisticsTests {
    private func note(_ s: inout ReceptionStatistics, _ sequence: UInt16, ts: UInt32 = 0, at nanos: UInt64 = 0) {
        s.note(sequence: sequence, timestamp: ts, arrivalNanos: nanos, clockHz: 24_000)
    }

    @Test func lossIsCountedOverTheStreamAndPerReport() {
        var s = ReceptionStatistics()
        #expect(s.report(ssrc: 9) == ReceptionReport(ssrc: 9, extendedSeq: 0))    // nothing received
        for sequence: UInt16 in [100, 101, 103, 104] { note(&s, sequence) }
        #expect(s.expected == 5 && s.received == 4 && s.lost == 1)
        #expect(s.report(ssrc: 9) == ReceptionReport(ssrc: 9, fractionLost: 51, cumulativeLost: 1, extendedSeq: 104))   // 256 / 5
        #expect(s.report(ssrc: 9).fractionLost == 0)                               // nothing expected since
        note(&s, 102)                                                               // a late packet fills its hole
        for sequence: UInt16 in 105...108 { note(&s, sequence) }
        #expect(s.report(ssrc: 9) == ReceptionReport(ssrc: 9, extendedSeq: 108))
        note(&s, 118)                                                               // nine lost in a row
        #expect(s.report(ssrc: 9) == ReceptionReport(ssrc: 9, fractionLost: 230, cumulativeLost: 9, extendedSeq: 118))   // 9 × 256 / 10
        note(&s, 99)                                                                // before the first packet: never expected
        #expect(s.received == 10 && s.expected == 19)
    }

    @Test func sequenceWrapExtendsTheHighestNumber() {
        var s = ReceptionStatistics()
        for sequence: UInt16 in [65_534, 65_535, 0, 1, 4] { note(&s, sequence) }
        #expect(s.report(ssrc: 1) == ReceptionReport(ssrc: 1, fractionLost: 73, cumulativeLost: 2, extendedSeq: 0x1_0004))   // 2 × 256 / 7
        note(&s, 2); note(&s, 3)                                                    // late packets fill their holes
        #expect(s.lost == 0 && s.received == 7 && s.highest == 0x1_0004)
    }

    /// Jitter is the smoothed change of (arrival − RTP timestamp), sampled at the
    /// first packet of each picture: the spread of one picture's burst and a
    /// reordered packet say nothing about the path, and a jump of the sender's
    /// clock only moves the baseline.
    @Test func jitterIsSampledOncePerPicture() {
        var s = ReceptionStatistics()
        var sequence: UInt16 = 0
        func picture(_ index: UInt32, lateMs: UInt64 = 0, ts offset: UInt32 = 0) {
            let first = UInt64(index) * 10 * ms + lateMs * ms
            for packet in 0..<4 {                                                   // a burst spread over 3 ms
                note(&s, sequence, ts: 1000 + index * 240 + offset, at: first + UInt64(packet) * ms)
                sequence &+= 1
            }
        }
        for index: UInt32 in 0..<5 { picture(index) }
        #expect(s.jitter < 1e-6)                                                    // steady pictures: none
        picture(5, lateMs: 2)                                                       // 2 ms late: 48 ticks at 24 kHz
        #expect(abs(s.jitter - 3) < 1e-6)                                           // 48 / 16
        picture(6)                                                                  // back on time: another 48
        #expect(abs(s.jitter - 5.8125) < 1e-6)                                      // 3 + (48 − 3) / 16
        note(&s, sequence &- 6, ts: 99, at: 500 * ms)                               // out of order: not a sample
        picture(7, ts: 20 * 24_000)                                                 // the sender's clock jumps by 20 s
        picture(8, ts: 20 * 24_000)
        #expect(abs(s.jitter - 5.8125 * 15 / 16) < 1e-6)                            // only picture 8 is a sample (no change)
        #expect(s.report(ssrc: 1).jitter == 5)
    }

    /// A loss burst is a run of consecutive numbers still missing after the
    /// reorder wait. A rate report takes the longest once; the receiver
    /// report's own counts are not touched by it.
    @Test func lossBurstIsTheLongestMissingRunAndIsTakenOnce() {
        var s = ReceptionStatistics()
        for sequence: UInt16 in 1...50 { note(&s, sequence) }
        #expect(s.takeLossBurst(now: wait) == 0)                                    // contiguous: none
        for sequence: UInt16 in [52, 54, 56] { note(&s, sequence, at: 1 * ms) }     // three losses, each alone
        #expect(s.takeLossBurst(now: 1 * ms + wait) == 1)
        #expect(s.takeLossBurst(now: 2 * ms + wait) == 0)                           // taken once
        note(&s, 60, at: 100 * ms)                                                  // 57–59
        note(&s, 66, at: 101 * ms)                                                  // 61–65
        note(&s, 68, at: 102 * ms)                                                  // 67
        #expect(s.takeLossBurst(now: 102 * ms + wait) == 5)                         // the longest of several
        #expect(s.takeLossBurst(now: 200 * ms) == 0)
        #expect(s.report(ssrc: 9) == ReceptionReport(ssrc: 9, fractionLost: 45, cumulativeLost: 12, extendedSeq: 68))   // 12 × 256 / 68
    }

    /// A report sent before the wait is over leaves the run to a later one,
    /// whole: a run is found when the packet after it arrives, so no report
    /// boundary can cut it.
    @Test func aMissingRunIsALossOnlyAfterTheReorderWait() {
        var s = ReceptionStatistics()
        note(&s, 1); note(&s, 5, at: 10 * ms)                                       // 2–4
        #expect(s.takeLossBurst(now: 10 * ms + wait - 1) == 0)                      // they may still arrive
        note(&s, 7, at: 15 * ms)                                                    // 6, found later
        #expect(s.takeLossBurst(now: 10 * ms + wait) == 3)                          // 6 is not final yet
        #expect(s.takeLossBurst(now: 15 * ms + wait) == 1)
        #expect(s.takeLossBurst(now: 15 * ms + 2 * wait) == 0)
    }

    @Test func lateArrivalsShrinkAndSplitAMissingRun() {
        var s = ReceptionStatistics()
        note(&s, 1); note(&s, 3, at: 1 * ms); note(&s, 2, at: 2 * ms)               // swapped on the way: nothing lost
        #expect(s.takeLossBurst(now: 2 * ms + wait) == 0)
        note(&s, 10, at: 30 * ms)                                                   // 4–9
        note(&s, 6, at: 31 * ms)                                                    // 4–5 and 7–9
        note(&s, 9, at: 32 * ms); note(&s, 4, at: 33 * ms)                          // 5 and 7–8
        #expect(s.takeLossBurst(now: 30 * ms + wait) == 2)
        note(&s, 7, at: 60 * ms)                                                    // after its run was reported: only received
        #expect(s.takeLossBurst(now: 200 * ms) == 0)
        #expect(s.received == 8 && s.lost == 2)                                     // 5 and 8 never arrived
    }

    @Test func lossBurstsFollowTheSequenceAcrossItsWrap() {
        var s = ReceptionStatistics()
        note(&s, 65_533); note(&s, 2, at: 1 * ms)                                   // 65534, 65535, 0, 1
        note(&s, 0, at: 2 * ms)                                                     // late: 65534–65535 and 1
        #expect(s.takeLossBurst(now: 1 * ms + wait) == 2)
        #expect(s.highest == 0x1_0002 && s.lost == 3)
        note(&s, 1, at: 30 * ms)                                                    // too late for the burst, not for the count
        #expect(s.takeLossBurst(now: 100 * ms) == 0 && s.lost == 2)
    }

    /// An outage is one run however long (the report's field saturates), and
    /// the runs awaited at one time are bounded: one more makes the oldest final.
    @Test func aLongOutageIsOneRunAndTheAwaitedRunsAreBounded() {
        var s = ReceptionStatistics()
        note(&s, 0); note(&s, 3000, at: 1 * ms)
        #expect(s.takeLossBurst(now: 1 * ms + wait) == 2999)
        note(&s, 3004, at: 50 * ms)                                                 // 3001–3003, the oldest
        for i in 1...ReceptionStatistics.maxGaps { note(&s, UInt16(3004 + 2 * i), at: 50 * ms) }
        #expect(s.takeLossBurst(now: 50 * ms) == 3)                                 // pushed out before its wait
        #expect(s.takeLossBurst(now: 50 * ms + wait) == 1)
        #expect(s.takeLossBurst(now: 50 * ms + 2 * wait) == 0)
    }

    @Test func reportBlockLayout() {
        let block = ReceptionReport(ssrc: 0x0A0B_0C0D, fractionLost: 0x33, cumulativeLost: 0x01_2345, extendedSeq: 0x0001_0005,
                                    jitter: 0x0102, lsr: 0x1122_3344, dlsr: 0x5566_7788)
        #expect(RTCPBuild.rr(sender: 0x0102_0304, sources: [block])
                == [0x81, 201, 0, 7, 1, 2, 3, 4, 0x0A, 0x0B, 0x0C, 0x0D, 0x33, 0x01, 0x23, 0x45, 0, 1, 0, 5, 0, 0, 1, 2,
                    0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88])
        let saturated = ReceptionReport(ssrc: 1, cumulativeLost: 0x0100_0000, extendedSeq: 0)
        #expect(Array(RTCPBuild.rr(sender: 2, sources: [saturated])[12..<16]) == [0, 0x7F, 0xFF, 0xFF])    // 24 bits, signed
        #expect(RTCPBuild.rr(sender: 2, sources: []) == [0x80, 201, 0, 1, 0, 0, 0, 2])
        // A recovery request leads with the same report, then FIR, PLI and the legacy FIR.
        let request = RTCPBuild.recoveryRequest(sender: 0x0102_0304, target: 0x0A0B_0C0D, firSequence: 9, reports: [block])
        #expect(Array(request.prefix(32)) == RTCPBuild.rr(sender: 0x0102_0304, sources: [block]))
        #expect(Array(request[32...]) == [0x84, 206, 0, 4, 1, 2, 3, 4, 0, 0, 0, 0, 0x0A, 0x0B, 0x0C, 0x0D, 9, 0, 0, 0,
                                          0x81, 206, 0, 2, 1, 2, 3, 4, 0x0A, 0x0B, 0x0C, 0x0D,
                                          0x80, 192, 0, 1, 0x0A, 0x0B, 0x0C, 0x0D])
    }
}

@Suite("Receiver reports of a media leg", .serialized)
struct MediaLegReportTests {
    private struct Leg {
        let transport: MediaTransport, evidence: EvidenceLog
        let sender: UInt32                              // the viewer's video SSRC
        let video: SRTPSession, audio: SRTPSession      // the host's side of the two legs
        func ingest(_ packet: Data, at t: UInt64) throws { transport.ingestVideo(try video.protectRTP([UInt8](packet)), now: t) }
        var group: String? { evidence.value("media.ssrcGroup.offer1") }
    }
    /// A configured transport (offer 1) for the four stripes; `body` runs on the media queue.
    private func leg(evidence: EvidenceLog = EvidenceLog(), _ body: (Leg) throws -> Void) throws {
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: DesktopUpdateMailbox(), evidence: evidence)
        let transport = MediaTransport(pipeline: pipeline, evidence: evidence, tiles: ConnectionMode.localNetwork.tilesPerFrame)
        let offer = try MediaOffer.make(clientName: "test", hardwareModel: "test", osBuild: "test")
        try pipeline.queue.sync {
            defer { transport.stop(); pipeline.resetStream() }
            try transport.configure(keys: offer.keys, videoSSRC: offer.videoSSRC, audioSSRC: offer.audioSSRC, offerID: 1)
            try body(Leg(transport: transport, evidence: evidence, sender: offer.videoSSRC,
                         video: try SRTPSession(keySalt: offer.keys.videoFromHost, inbound: false),
                         audio: try SRTPSession(keySalt: offer.keys.audioFromHost, inbound: false)))
        }
    }

    /// One stripe packet of `source`: a picture unit behind its DONL.
    private func stripe(_ source: UInt32, seq: UInt16, ts: UInt32 = 1000) -> Data {
        var w = ByteWriter()
        w.u8(0x80); w.u8(100); w.u16(seq); w.u32(ts); w.u32(source)
        w.append([1 << 1, 0x01, 0, 0, 0xAF, 0x09, 0x40, 0xC0, 0x5A, 0x3C, 0x11, 0x80])
        return Data(w.bytes)
    }

    /// Each stripe source has its own report block, and every report (periodic
    /// or leading a recovery request) covers what was expected since the last.
    @Test func fourStripeReportsAreMeasuredPerSourceAndEachTakesItsInterval() throws {
        try leg { leg in
            #expect(leg.transport.videoReports(now: 0).isEmpty)                     // no group yet: a report without blocks
            let received: [(UInt32, [UInt16])] = [(0x50, [1, 2, 3, 4]), (0x51, [1, 3, 4]), (0x52, [1, 4]), (0x53, [7])]
            for (source, sequences) in received {
                for sequence in sequences { try leg.ingest(stripe(source, seq: sequence), at: UInt64(sequence) * ms) }
            }
            #expect(leg.group == "0x00000050,0x00000051,0x00000052,0x00000053")
            #expect(leg.transport.videoReports(now: 10 * ms) == [
                ReceptionReport(ssrc: 0x50, extendedSeq: 4),
                ReceptionReport(ssrc: 0x51, fractionLost: 64, cumulativeLost: 1, extendedSeq: 4),      // 256 / 4
                ReceptionReport(ssrc: 0x52, fractionLost: 128, cumulativeLost: 2, extendedSeq: 4),     // 2 × 256 / 4
                ReceptionReport(ssrc: 0x53, extendedSeq: 7),
            ])
            try leg.ingest(stripe(0x50, seq: 5), at: 11 * ms)
            try leg.ingest(stripe(0x51, seq: 6), at: 11 * ms)                       // its 5 is lost
            leg.transport.requestRecovery(stripe: 1)
            #expect(leg.transport.counters.firSent == 1)
            // The request's leading report took that loss: the periodic report
            // after it has the loss in its total, not again in its fraction.
            #expect(leg.transport.videoReports(now: 20 * ms) == [
                ReceptionReport(ssrc: 0x50, extendedSeq: 5), ReceptionReport(ssrc: 0x51, cumulativeLost: 2, extendedSeq: 6),
                ReceptionReport(ssrc: 0x52, cumulativeLost: 2, extendedSeq: 4), ReceptionReport(ssrc: 0x53, extendedSeq: 7),
            ])
        }
    }

    /// The replay window is where a repeated packet ends: it never reaches the
    /// statistics, so it neither counts as received nor hides a later loss.
    @Test func replayedPacketsAreRejectedBeforeTheStatistics() throws {
        try leg { leg in
            for source: UInt32 in 0x61...0x63 { try leg.ingest(stripe(source, seq: 1), at: 0) }      // the rest of the group
            let datagrams = try (1...3).map { try leg.video.protectRTP([UInt8](stripe(0x60, seq: UInt16($0)))) }
            for (i, datagram) in datagrams.enumerated() { leg.transport.ingestVideo(datagram, now: UInt64(i) * ms) }
            for datagram in [datagrams[1], datagrams[1], datagrams[2]] { leg.transport.ingestVideo(datagram, now: 5 * ms) }
            #expect(leg.transport.counters.srtpReplays == 3)
            #expect(leg.transport.videoReports(now: 6 * ms).first == ReceptionReport(ssrc: 0x60, extendedSeq: 3))
            try leg.ingest(stripe(0x60, seq: 5), at: 7 * ms)                        // 4 never arrives
            #expect(leg.transport.videoReports(now: 8 * ms).first
                    == ReceptionReport(ssrc: 0x60, fractionLost: 128, cumulativeLost: 1, extendedSeq: 5))
        }
    }

    /// Nothing measured in one media generation is reported in the next.
    @Test func aNewOfferStartsTheStatisticsAfresh() throws {
        try leg { leg in
            for source: UInt32 in 0x50...0x53 {
                try leg.ingest(stripe(source, seq: 1), at: 1 * ms)
                try leg.ingest(stripe(source, seq: 3), at: 2 * ms)
            }
            #expect(leg.transport.videoReports(now: 3 * ms).map(\.cumulativeLost) == [1, 1, 1, 1])
            try audio(leg, leg.audio, 0xA0, seq: 1, ts: 0, at: 1 * ms)
            try audio(leg, leg.audio, 0xA0, seq: 4, ts: 0, at: 2 * ms)
            #expect(leg.transport.audioReports(now: 3 * ms).map(\.cumulativeLost) == [2])
            let fresh = try MediaOffer.make(clientName: "test", hardwareModel: "test", osBuild: "test")
            try leg.transport.configure(keys: fresh.keys, videoSSRC: fresh.videoSSRC, audioSSRC: fresh.audioSSRC, offerID: 2)
            #expect(leg.transport.videoReports(now: 4 * ms).isEmpty && leg.transport.audioReports(now: 4 * ms).isEmpty)
            let video = try SRTPSession(keySalt: fresh.keys.videoFromHost, inbound: false)
            for source: UInt32 in 0x50...0x53 {                                     // the same sources, a new stream
                leg.transport.ingestVideo(try video.protectRTP([UInt8](stripe(source, seq: 100))), now: 5 * ms)
            }
            #expect(leg.transport.videoReports(now: 6 * ms) == (0x50...0x53).map { ReceptionReport(ssrc: $0, extendedSeq: 100) })
            try audio(leg, try SRTPSession(keySalt: fresh.keys.audioFromHost, inbound: false), 0xA0, seq: 200, ts: 0, at: 5 * ms)
            #expect(leg.transport.audioReports(now: 6 * ms) == [ReceptionReport(ssrc: 0xA0, extendedSeq: 200)])
        }
    }

    /// The rate report as the builder lays it out for these values, at `now`,
    /// for a newest update `echo` whose first packet arrived at `arrival`
    /// after `received` others.
    private func rateReport(_ leg: Leg, echo: UInt32 = 1000, received: Int, burst: Int, arrival: UInt64, now: UInt64) -> [UInt8] {
        RTCPBuild.rctl(sender: leg.sender, echoTimestamp: echo, holdMs: (Double(now) / 1e9 - Double(arrival) / 1e9) * 1000,
                       clockSeconds: Double(now) / 1e9, delaySeconds: 0, received: received, lossBurst: burst,
                       bandwidthKbps: 60_000)
    }

    /// A rate report echoes the newest update of the stripe group as its first
    /// packet found it, whichever stripe that packet belongs to: the
    /// timestamp, the time since that packet and the packets received before
    /// it. The rest of the update and a late packet of an older one move
    /// nothing, and newer is reckoned across the wrap of the timestamp.
    @Test func rateReportsEchoTheNewestUpdateAsItsFirstPacketFoundIt() throws {
        try leg { leg in
            leg.transport.canvasKnown(width: 64, height: 64, offerID: 1)
            for source: UInt32 in 0x50...0x53 { try leg.ingest(stripe(source, seq: 1, ts: 0xFFFF_FD00), at: 1 * ms) }
            try leg.ingest(stripe(0x51, seq: 2, ts: 0xFFFF_FE00), at: 10 * ms)
            try leg.ingest(stripe(0x52, seq: 2, ts: 0xFFFF_FF00), at: 12 * ms)      // a newer update begins on stripe 2
            let latched = rateReport(leg, echo: 0xFFFF_FF00, received: 1, burst: 0, arrival: 12 * ms, now: 30 * ms)
            #expect(leg.transport.rateReport(now: 30 * ms) == latched)
            #expect(Array(latched[16..<18]) == [0xFF, 0xFF] && Array(latched[22..<24]) == [0, 18] && Array(latched[28..<30]) == [0, 1])
            try leg.ingest(stripe(0x50, seq: 2, ts: 0xFFFF_FF00), at: 14 * ms)      // the rest of it, stripe 0 included
            try leg.ingest(stripe(0x53, seq: 2, ts: 0xFFFF_FF00), at: 15 * ms)
            try leg.ingest(stripe(0x51, seq: 3, ts: 0xFFFF_FE00), at: 16 * ms)      // a late packet of the older update
            #expect(leg.transport.rateReport(now: 30 * ms) == latched)
            try leg.ingest(stripe(0x53, seq: 3, ts: 0x0000_0100), at: 20 * ms)      // past the wrap: newer, five came before
            let wrapped = rateReport(leg, echo: 0x0000_0100, received: 5, burst: 0, arrival: 20 * ms, now: 30 * ms)
            #expect(leg.transport.rateReport(now: 30 * ms) == wrapped)
            try leg.ingest(stripe(0x50, seq: 3, ts: 0xFFFF_FF00), at: 22 * ms)      // before the wrap: older
            try leg.ingest(stripe(0x50, seq: 4, ts: 0x8000_0100), at: 23 * ms)      // half the range ahead is not newer
            #expect(leg.transport.rateReport(now: 30 * ms) == wrapped)
        }
    }

    /// The relative delay is sampled once per update, at its first packet on
    /// any stripe: updates that begin later and later than their timestamps
    /// say raise it even when stripe 0 sends nothing, and the later packets of
    /// an update, however late, are no samples.
    @Test func theRateReportDelayFollowsTheFirstPacketOfEachUpdateOnAnyStripe() throws {
        try leg { leg in
            leg.transport.canvasKnown(width: 64, height: 64, offerID: 1)
            for source: UInt32 in 0x50...0x53 { try leg.ingest(stripe(source, seq: 1, ts: 0), at: 1 * ms) }
            func delay(at now: UInt64) throws -> [UInt8] { Array(try #require(leg.transport.rateReport(now: now))[26..<28]) }
            // 480 ticks of the 24 kHz clock are 20 ms: two updates on time.
            try leg.ingest(stripe(0x51, seq: 2, ts: 480), at: 20 * ms)
            try leg.ingest(stripe(0x52, seq: 2, ts: 960), at: 40 * ms)
            try leg.ingest(stripe(0x53, seq: 2, ts: 960), at: 135 * ms)             // the rest of an update, 95 ms late
            #expect(try delay(at: 136 * ms) == [0, 0])
            // The next one begins 80 ms late: a tenth of it, less the long-term average, in 1/8192 s.
            try leg.ingest(stripe(0x53, seq: 3, ts: 1440), at: 140 * ms)
            #expect(try delay(at: 141 * ms) == [0, 65])
            try leg.ingest(stripe(0x51, seq: 3, ts: 480), at: 400 * ms)             // a late packet of an older update
            #expect(try delay(at: 401 * ms) == [0, 65])
        }
    }

    /// The rate report's burst is the longest run lost by any one source of
    /// the stripe group: each has its own sequence numbers, so the runs of two
    /// sources never add up, and the audio source is no part of it. Every
    /// other field is what it was without a burst.
    @Test func rateReportsCarryTheLongestLossBurstOfTheStripeGroup() throws {
        try leg { leg in
            leg.transport.canvasKnown(width: 64, height: 64, offerID: 1)
            #expect(leg.transport.rateReport(now: 0) == nil)                        // no timestamp to echo yet
            for source: UInt32 in 0x50...0x53 { try leg.ingest(stripe(source, seq: 1), at: 1 * ms) }
            // 0x50 loses nothing, 0x51 two in a row, 0x52 four in a row, 0x53 two apart.
            let received: [(UInt32, [UInt16])] = [(0x50, [2, 3, 4, 5, 6]), (0x51, [4, 5, 6]), (0x52, [6]), (0x53, [3, 5, 6])]
            for (source, sequences) in received {
                for sequence in sequences { try leg.ingest(stripe(source, seq: sequence), at: 2 * ms) }
            }
            try audio(leg, leg.audio, 0xA0, seq: 1, ts: 0, at: 1 * ms)
            try audio(leg, leg.audio, 0xA0, seq: 40, ts: 0, at: 2 * ms)             // 38 lost, on the other leg
            // Twelve packets of one update since the group was known, none before its first; the bursts are not final yet.
            #expect(leg.transport.rateReport(now: 12 * ms) == rateReport(leg, received: 0, burst: 0, arrival: 2 * ms, now: 12 * ms))
            #expect(leg.transport.rateReport(now: 2 * ms + wait) == rateReport(leg, received: 0, burst: 4, arrival: 2 * ms, now: 2 * ms + wait))
            // Reported once; the receiver reports count the same losses on their own.
            #expect(leg.transport.rateReport(now: 80 * ms) == rateReport(leg, received: 0, burst: 0, arrival: 2 * ms, now: 80 * ms))
            #expect(leg.transport.videoReports(now: 90 * ms).map(\.cumulativeLost) == [0, 2, 4, 2])
            // 33 in a row, more than the field holds, found by the first packet of the next update: twelve came
            // before it. It is on time (2352 ticks of the 24 kHz clock are its 98 ms), so no delay is reported.
            try leg.ingest(stripe(0x51, seq: 40, ts: 3352), at: 100 * ms)
            let report = try #require(leg.transport.rateReport(now: 100 * ms + wait))
            #expect(report == rateReport(leg, echo: 3352, received: 12, burst: 33, arrival: 100 * ms, now: 100 * ms + wait))
            #expect(Array(report[28..<32]) == [0xF0, 12, 0xEA, 0x60])               // burst, count, 60,000 kbit/s
        }
    }

    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Instrumented builds keep when each rate report with a burst was sent,
    /// on the clock of the fault windows, up to a bound; what is left out is counted.
    @Test func sentLossBurstsAreKeptWithTheirTimeUpToABound() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vicinia-burst-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try leg(evidence: EvidenceLog(name: "test", directory: directory)) { leg in
            leg.transport.canvasKnown(width: 64, height: 64, offerID: 1)
            for source: UInt32 in 0x50...0x53 { try leg.ingest(stripe(source, seq: 1), at: 0) }
            var sequence: UInt16 = 1, now: UInt64 = 0
            func lose(_ packets: UInt16) throws -> UInt64 {
                sequence += packets + 1; now += 100 * ms
                try leg.ingest(stripe(0x50, seq: sequence), at: now)
                leg.transport.sendRCTL(now: now + 1 * ms)                           // not final yet: no burst, no event
                leg.transport.sendRCTL(now: now + wait)
                return now + wait
            }
            let first = try lose(3), second = try lose(40)
            let before = Date().timeIntervalSince1970
            var counters = leg.transport.counters
            #expect(counters.rctlSent == 4 && counters.rctlLossBursts[0] == 2 && counters.rctlLossBursts[3] == 1 && counters.rctlLossBursts[15] == 1)
            #expect(counters.rctlLossBurstEvents.map(\.uptimeNanos) == [first, second])
            #expect(counters.rctlLossBurstEvents.map(\.burst) == [3, 15])
            #expect(counters.rctlLossBurstEvents.allSatisfy { abs($0.wallSeconds - before) < 60 })
            for _ in 2..<(MediaTransport.maxLossBurstEvents + 5) { _ = try lose(1) }
            counters = leg.transport.counters
            #expect(counters.rctlLossBurstEvents.count == MediaTransport.maxLossBurstEvents && counters.rctlLossBurstEventsOmitted == 5)
            #expect(counters.rctlLossBurstEvents.first?.uptimeNanos == first)       // the earliest are the ones kept
            leg.transport.publishEvidence()
            leg.evidence.output?.queue.sync {}                                      // formatted on the evidence queue
            let sent = try #require(leg.evidence.value("feedback.rctlLossBurstsSent")).split(separator: ",")
            #expect(sent.count == MediaTransport.maxLossBurstEvents && sent[0].hasPrefix("\(first)/") && sent[0].hasSuffix("=3"))
            #expect(sent[1].hasPrefix("\(second)/") && sent[1].hasSuffix("=15"))
            #expect(leg.evidence.value("feedback.rctlLossBurstsSentOmitted") == "5")
        }
    }
    #endif

    /// Only authenticated packets that passed the replay window count: a
    /// repeated or forged packet neither fills a missing run nor opens one.
    @Test func rejectedPacketsNeitherFillNorOpenALossBurst() throws {
        try leg { leg in
            leg.transport.canvasKnown(width: 64, height: 64, offerID: 1)
            for source: UInt32 in 0x60...0x63 { try leg.ingest(stripe(source, seq: 1), at: 0) }
            let datagrams = try [2, 3, 7].map { try leg.video.protectRTP([UInt8](stripe(0x60, seq: UInt16($0)))) }
            for datagram in datagrams { leg.transport.ingestVideo(datagram, now: 1 * ms) }      // 4–6 are missing
            let other = try MediaOffer.make(clientName: "test", hardwareModel: "test", osBuild: "test")
            let forger = try SRTPSession(keySalt: other.keys.videoFromHost, inbound: false)
            leg.transport.ingestVideo(datagrams[1], now: 2 * ms)                                // 3 again
            leg.transport.ingestVideo(try forger.protectRTP([UInt8](stripe(0x60, seq: 5, ts: 3000))), now: 2 * ms)
            leg.transport.ingestVideo(try forger.protectRTP([UInt8](stripe(0x61, seq: 30))), now: 2 * ms)
            #expect(leg.transport.counters.srtpReplays == 1 && leg.transport.counters.srtpAuthFailures == 2)
            // The next update finds three packets before it, and no forged timestamp ahead of its own.
            try leg.ingest(stripe(0x60, seq: 8, ts: 2000), at: 3 * ms)
            #expect(leg.transport.rateReport(now: 1 * ms + wait) == rateReport(leg, echo: 2000, received: 3, burst: 3, arrival: 3 * ms, now: 1 * ms + wait))
            #expect(try #require(leg.transport.rateReport(now: 100 * ms))[28] == 0)
        }
    }

    /// A loss burst found in one media generation is not reported in the next.
    @Test func aNewOfferForgetsTheLossBurstsOfTheOldStream() throws {
        try leg { leg in
            leg.transport.canvasKnown(width: 64, height: 64, offerID: 1)
            for source: UInt32 in 0x50...0x53 {
                try leg.ingest(stripe(source, seq: 1), at: 1 * ms)
                try leg.ingest(stripe(source, seq: 9), at: 2 * ms)                  // seven in a row, not reported yet
            }
            let fresh = try MediaOffer.make(clientName: "test", hardwareModel: "test", osBuild: "test")
            try leg.transport.configure(keys: fresh.keys, videoSSRC: fresh.videoSSRC, audioSSRC: fresh.audioSSRC, offerID: 2)
            #expect(leg.transport.rateReport(now: 2 * ms + wait) == nil)            // the new stream has sent nothing
            leg.transport.canvasKnown(width: 64, height: 64, offerID: 2)
            let video = try SRTPSession(keySalt: fresh.keys.videoFromHost, inbound: false)
            for sequence: UInt16 in [100, 101] {
                for source: UInt32 in 0x50...0x53 {                                 // the same sources, a new stream with earlier timestamps
                    leg.transport.ingestVideo(try video.protectRTP([UInt8](stripe(source, seq: sequence, ts: 500))), now: 3 * ms)
                }
            }
            leg.transport.ingestVideo(try video.protectRTP([UInt8](stripe(0x50, seq: 102, ts: 600))), now: 4 * ms)
            let report = try #require(leg.transport.rateReport(now: 3 * ms + wait))
            #expect(Array(report[4..<8]) == [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: fresh.videoSSRC >> $0) })
            #expect(Array(report[16..<18]) == [0, 2])                               // its own newest update, not the old stream's 1000
            #expect(Array(report[28..<30]) == [0, 4])                               // no burst; the count starts again
        }
    }

    private func audio(_ leg: Leg, _ host: SRTPSession, _ source: UInt32, seq: UInt16, ts: UInt32, at t: UInt64) throws {
        var w = ByteWriter()
        w.u8(0x80); w.u8(HPSSAudio.payloadType); w.u16(seq); w.u32(ts); w.u32(source); w.append([1, 2, 3])
        leg.transport.ingestAudio(try host.protectRTP(w.bytes), now: t)
    }

    /// The audio leg reports the host's current audio source: loss as on the
    /// video leg, jitter in units of the audio clock, and a source that
    /// replaces it with its own statistics.
    @Test func audioReportsUseTheAudioClockAndFollowTheSource() throws {
        try leg { leg in
            #expect(leg.transport.audioReports(now: 0).isEmpty)
            for i in 0..<4 {                                                        // 10 ms of audio every 10 ms
                try audio(leg, leg.audio, 0xA0, seq: UInt16(i + 1), ts: UInt32(i) * 480, at: UInt64(i) * 10 * ms)
            }
            // 5 is lost; 6 is 5 ms late: 240 ticks at 48 kHz, a sixteenth of which is the jitter.
            try audio(leg, leg.audio, 0xA0, seq: 6, ts: 5 * 480, at: 55 * ms)
            #expect(leg.transport.audioReports(now: 60 * ms)
                    == [ReceptionReport(ssrc: 0xA0, fractionLost: 42, cumulativeLost: 1, extendedSeq: 6, jitter: 15)])   // 256 / 6
            #expect(leg.transport.videoReports(now: 60 * ms).isEmpty)               // audio is no video source
            try audio(leg, leg.audio, 0xB0, seq: 900, ts: 77, at: 70 * ms)
            #expect(leg.transport.audioReports(now: 80 * ms) == [ReceptionReport(ssrc: 0xB0, extendedSeq: 900)])
        }
    }
}
