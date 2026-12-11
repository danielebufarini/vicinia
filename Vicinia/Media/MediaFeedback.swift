// Vicinia — MediaFeedback packet builders and rate-control state.
// SPDX-License-Identifier: MIT
//
// RTCP feedback: RR with report blocks filled from per-source reception
// statistics (RFC 3550), empty SR, AVPF FIR + PLI + legacy FIR (PT 192)
// compound, standalone RTCP APP "RCTL" every 50 ms (layout per remotex
// rate-control protocol notes), and the RCTL relative-delay estimator.
// No fields are invented.

import Foundation

/// One report block of a receiver report (RFC 3550 §6.4.1).
struct ReceptionReport: Equatable, Sendable {
    var ssrc: UInt32
    /// Share of the packets expected since the previous report that did not arrive, in 1/256.
    var fractionLost: UInt8 = 0
    /// Packets expected since the first one that did not arrive (24 bits on the wire).
    var cumulativeLost: UInt32 = 0
    var extendedSeq: UInt32
    /// Interarrival jitter in RTP timestamp units.
    var jitter: UInt32 = 0
    var lsr: UInt32 = 0, dlsr: UInt32 = 0
}

/// Reception statistics of one RTP source for its report blocks (RFC 3550
/// appendix A.3 and A.8). Every packet noted here passed SRTP authentication
/// and its replay window, so each sequence number counts once: a late packet
/// fills the hole it left, and no more packets are received than expected.
/// Jitter is sampled once per RTP timestamp, at its first packet in sequence
/// order: the packets of one picture share a timestamp and leave the host as a
/// burst, so the spacing inside it is the sender's pacing, not the path's.
/// A forward step in the sequence leaves a run of numbers that may still arrive
/// out of order: the run counts as a loss burst once it has stayed missing for
/// the wait the assembler grants a sequence gap, which is as much as this
/// transport can know of a loss.
struct ReceptionStatistics: Sendable {
    static let reorderWaitNanos = HEVCAssembler.Limits().gapWaitNanos
    /// Missing runs kept per source; one more makes the oldest final at once.
    static let maxGaps = 64
    private(set) var received: UInt32 = 0
    private var base: UInt32 = 0                    // sequence number of the first packet
    /// Extended highest sequence number received: cycles << 16 | sequence.
    private(set) var highest: UInt32 = 0
    private var expectedPrior: UInt32 = 0, receivedPrior: UInt32 = 0
    private var jitterTimestamp: UInt32?
    private var transit: Double?                    // arrival − RTP timestamp of the last sample, in RTP units
    /// Interarrival jitter in RTP timestamp units.
    private(set) var jitter = 0.0
    /// Runs of numbers below the highest that have not arrived, oldest first: the first
    /// (extended) number, how many, and when the packet after them arrived.
    private var gaps: [(first: UInt32, count: UInt32, since: UInt64)] = []
    private var burst: UInt32 = 0                   // longest final run no rate report has taken yet

    var expected: UInt32 { received == 0 ? 0 : highest &- base &+ 1 }
    var lost: UInt32 { expected > received ? expected - received : 0 }

    mutating func note(sequence: UInt16, timestamp: UInt32, arrivalNanos: UInt64, clockHz: Double) {
        var inOrder = true
        if received == 0 {
            base = UInt32(sequence); highest = base
        } else {
            let ahead = Int64(Int16(bitPattern: sequence &- UInt16(truncatingIfNeeded: highest)))
            let extended = Int64(highest) + ahead
            guard extended >= Int64(base) else { return }       // before the first packet: never expected
            inOrder = ahead > 0
            let number = UInt32(truncatingIfNeeded: extended)
            if inOrder {
                if ahead > 1 { gaps.append((highest &+ 1, UInt32(ahead - 1), arrivalNanos)) }
                highest = number
            } else if let i = gaps.firstIndex(where: { number &- $0.first < $0.count }) {
                // A late packet is no longer missing: its run shrinks or splits around it.
                let gap = gaps.remove(at: i), before = number &- gap.first, after = gap.count - before - 1
                if after > 0 { gaps.insert((number &+ 1, after, gap.since), at: i) }
                if before > 0 { gaps.insert((gap.first, before, gap.since), at: i) }
            }
            if gaps.count > Self.maxGaps { burst = max(burst, gaps.removeFirst().count) }
        }
        received &+= 1
        guard inOrder, timestamp != jitterTimestamp else { return }
        jitterTimestamp = timestamp
        let now = Double(arrivalNanos) / 1e9 * clockHz - Double(timestamp)
        // A change of ten seconds or more is a jump of the sender's clock (or
        // the 32-bit timestamp wrapping), not jitter: it only moves the baseline.
        if let transit, abs(now - transit) < 10 * clockHz { jitter += (abs(now - transit) - jitter) / 16 }
        transit = now
    }

    /// The block for the next report. Its loss fraction covers the packets
    /// expected since the previous call, so every call must be sent.
    mutating func report(ssrc: UInt32, lsr: UInt32 = 0, dlsr: UInt32 = 0) -> ReceptionReport {
        let expected = self.expected
        let expectedInterval = expected &- expectedPrior, receivedInterval = received &- receivedPrior
        expectedPrior = expected; receivedPrior = received
        let lostInterval = expectedInterval > receivedInterval ? expectedInterval - receivedInterval : 0
        let fraction = expectedInterval == 0 ? 0 : min(255, UInt64(lostInterval) * 256 / UInt64(expectedInterval))
        return ReceptionReport(ssrc: ssrc, fractionLost: UInt8(fraction), cumulativeLost: lost, extendedSeq: highest,
                               jitter: UInt32(min(jitter, Double(UInt32.max))), lsr: lsr, dlsr: dlsr)
    }

    /// The longest run of consecutive packets that became a loss burst since the
    /// previous call, for the rate report about to be sent: each run is taken once.
    mutating func takeLossBurst(now: UInt64) -> Int {
        while let gap = gaps.first, now >= gap.since, now - gap.since >= Self.reorderWaitNanos {
            burst = max(burst, gaps.removeFirst().count)
        }
        defer { burst = 0 }
        return Int(burst)
    }
}

enum RTCPBuild {
    static func rr(sender: UInt32, sources: [ReceptionReport]) -> [UInt8] {
        var w = ByteWriter()
        let rc = min(sources.count, 31)
        w.u8(0x80 | UInt8(rc)); w.u8(201); w.u16(UInt16(1 + 6 * rc)); w.u32(sender)
        for s in sources.prefix(rc) {
            w.u32(s.ssrc); w.u32(UInt32(s.fractionLost) << 24 | min(s.cumulativeLost, 0x7F_FFFF)); w.u32(s.extendedSeq)
            w.u32(s.jitter); w.u32(s.lsr); w.u32(s.dlsr)
        }
        return w.bytes
    }

    static func emptySR(sender: UInt32, now: Date = Date()) -> [UInt8] {
        let t = now.timeIntervalSince1970
        let ntpSec = UInt32(truncatingIfNeeded: Int64(t) + 2_208_988_800)
        let ntpFrac = UInt32(truncatingIfNeeded: Int64((t - floor(t)) * 4_294_967_296))
        var w = ByteWriter()
        w.u8(0x80); w.u8(200); w.u16(6); w.u32(sender); w.u32(ntpSec); w.u32(ntpFrac)
        w.u32(UInt32(truncatingIfNeeded: Int64(t * 90000))); w.u32(0); w.u32(0)
        return w.bytes
    }

    /// Compound recovery request: RR + AVPF FIR (PT 206 FMT 4) + PLI (FMT 1) + legacy FIR (PT 192).
    /// The host reads a report block out of every receiver report, so the
    /// leading one carries the same blocks as a periodic report.
    static func recoveryRequest(sender: UInt32, target: UInt32, firSequence: UInt8, reports: [ReceptionReport]) -> [UInt8] {
        var w = ByteWriter()
        w.append(rr(sender: sender, sources: reports))
        w.u8(0x80 | 4); w.u8(206); w.u16(4); w.u32(sender); w.u32(0); w.u32(target); w.u8(firSequence); w.zeros(3)
        w.u8(0x80 | 1); w.u8(206); w.u16(2); w.u32(sender); w.u32(target)
        w.u8(0x80); w.u8(192); w.u16(1); w.u32(target)
        return w.bytes
    }

    /// `lossBurst` (the longest run of consecutive video packets lost since the
    /// previous report) fills the four bits above the 12-bit packet count.
    static func rctl(sender: UInt32, echoTimestamp: UInt32, holdMs: Double, clockSeconds: Double,
                     delaySeconds: Double, received: Int, lossBurst: Int, bandwidthKbps: Int) -> [UInt8] {
        var w = ByteWriter(capacity: 32)
        w.u8(0x80); w.u8(204); w.u16(7); w.u32(sender); w.append(Array("RCTL".utf8))
        w.u8(0x85); w.u8(0); w.u16(4)
        w.u16(UInt16((echoTimestamp >> 8) & 0xFFFF)); w.u32(0)
        w.u16(UInt16(max(0, min(holdMs, 65535))))
        w.u16(UInt16(truncatingIfNeeded: Int64(clockSeconds * 1024)))
        w.u16(UInt16(max(0, min(delaySeconds * 8192, 65535))))
        w.u16(UInt16(max(0, min(lossBurst, 15))) << 12 | UInt16(received & 0x0FFF))
        w.u16(UInt16(max(0, min(bandwidthKbps, 65535))))
        return w.bytes
    }

    /// LTRP acknowledgment: standalone RTCP APP, V=2 subtype 0,
    /// PT 204, length 3 (16 bytes), sender = the client's video SSRC, the name
    /// slot = the 32-bit value 5, then the confirmed DONL as a 32-bit value.
    static func referenceAcknowledgment(sender: UInt32, donl: UInt16) -> [UInt8] {
        var w = ByteWriter(capacity: 16)
        w.u8(0x80); w.u8(204); w.u16(3); w.u32(sender); w.u32(5); w.u32(UInt32(donl))
        return w.bytes
    }

    /// (ssrc, middle 32 bits of NTP) for each SR in a compound RTCP packet.
    static func senderReports(_ p: Data) -> [(UInt32, UInt32)] {
        senderReportClocks(p).map { ($0.ssrc, $0.middleNTP) }
    }

    struct SenderReportClock: Sendable {
        let ssrc: UInt32, ntpSeconds: UInt32, ntpFraction: UInt32, rtpTimestamp: UInt32
        var ntp: UInt64 { UInt64(ntpSeconds) << 32 | UInt64(ntpFraction) }
        var middleNTP: UInt32 { UInt32(truncatingIfNeeded: ntp >> 16) }
    }

    /// The sender clocks of each SR in a compound RTCP packet: the NTP wall
    /// clock and the RTP timestamp that corresponds to it (RFC 3550 §6.4.1).
    static func senderReportClocks(_ p: Data) -> [SenderReportClock] {
        let b = [UInt8](p)
        var out: [SenderReportClock] = [], pos = 0
        while pos + 4 <= b.count {
            let words = (Int(b[pos + 2]) << 8) | Int(b[pos + 3])
            let length = (words + 1) * 4
            let flags = b[pos]
            guard flags >> 6 == 2, pos + length <= b.count else { break }
            let pad = flags & 0x20 != 0 ? Int(b[pos + length - 1]) : 0
            if flags & 0x20 != 0, pad == 0 || pad > length - 4 || pos + length != b.count { break }
            let reportCount = Int(flags & 0x1F)
            if b[pos + 1] == 200, length - pad >= 28 + 24 * reportCount {
                var r = ByteReader(b, offset: pos + 4)
                if let ssrc = try? r.u32(), let sec = try? r.u32(), let frac = try? r.u32(), let rtp = try? r.u32() {
                    out.append(SenderReportClock(ssrc: ssrc, ntpSeconds: sec, ntpFraction: frac, rtpTimestamp: rtp))
                }
            }
            pos += length
        }
        return out
    }
}

/// What a rate report says of the video stream: the newest update as its first
/// packet found it, and the RCTL relative one-way delay. The stripes of an
/// update share its RTP timestamp, so one state serves the whole stripe group
/// and the first packet of an update may belong to any stripe.
struct RctlState {
    static let videoClockHz = 24_000.0
    /// The newest update, latched at its first packet: its timestamp, when that
    /// packet arrived and how many packets had arrived before it. The three
    /// describe one instant: a count or an arrival time taken from later packets
    /// would no longer belong to the echoed timestamp. The rest of the update
    /// and a late packet of an older one leave them alone.
    private(set) var newest: (timestamp: UInt32, arrival: Double, received: Int)?
    private(set) var delaySeconds = 0.0
    private var received = 0
    private var base: (Double, UInt32)?
    private var short: Double?, long: Double?

    mutating func onPacket(timestamp: UInt32, arrival: Double) {
        defer { received += 1 }
        // Newer is ahead by less than half the timestamp's range, so the order holds across its wrap.
        if let newest, Int32(bitPattern: timestamp &- newest.timestamp) <= 0 { return }
        newest = (timestamp, arrival, received)
        // The delay is sampled once per update, at the same packet.
        if base == nil { base = (arrival, timestamp) }
        let (a0, t0) = base!
        let lag = (arrival - a0) - Double(timestamp &- t0) / Self.videoClockHz
        if let s = short, let l = long, abs(lag - s) <= 30, abs(lag - l) <= 30 {
            short = 0.9 * s + 0.1 * lag
            long = 0.9999 * l + 0.0001 * lag
        } else {
            short = lag; long = lag
        }
        var d = short! - long!
        if d < 0 { long = short; d = 0 }
        delaySeconds = d
    }
}
