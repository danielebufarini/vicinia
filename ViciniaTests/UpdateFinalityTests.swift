// Vicinia tests — HPSS update trailer and end-of-update finality: trailer
// classification, the observing/established/revoked policy, protected updates,
// the safety horizon, loss and reset boundaries. Injected time, no network.
// SPDX-License-Identifier: MIT

import CoreVideo
import Foundation
import Testing
@testable import Vicinia

private let ms: UInt64 = 1_000_000

/// Synthetic HPSS stripe pictures: slice bytes, then the update trailer
/// `stop 00 00 origin 00 00 flags` at the end of the RBSP, emulation-prevented.
private enum Pictures {
    static let slice: [UInt8] = [0xAF, 0x09, 0x40, 0xC0, 0x5A, 0x3C, 0x11]
    static let vps: [UInt8] = [32 << 1, 1, 0x0C, 0x01]       // too short for a format description: no decoder
    static let pps: [UInt8] = [34 << 1, 1, 0xC1]              // pps_pic_parameter_set_id 0

    static func emulationPrevented(_ rbsp: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [], zeros = 0
        for b in rbsp {
            if zeros >= 2 && b <= 3 { out.append(3); zeros = 0 }
            out.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        return out
    }

    static func trailer(origin: Int, flags: UInt8, stop: UInt8 = 0x80) -> [UInt8] {
        [stop, 0, 0, UInt8((origin >> 8) & 0xFF), UInt8(origin & 0xFF), 0, 0, flags]
    }

    static func nal(irap: Bool = false, rbsp: [UInt8]) -> [UInt8] {
        [irap ? 20 << 1 : 1 << 1, 0x01] + emulationPrevented(rbsp)
    }

    /// An SPS (H.265 §7.3.2.2) for a 64-wide 4:4:4 8-bit picture of `height` coded rows.
    static func sps(height: Int, cropBottom: Int = 0) -> [UInt8] {
        var w = Bits()
        w.u(0, 4); w.u(0, 3); w.u(1, 1)                             // VPS id, max_sub_layers_minus1, nesting
        w.u(0, 2); w.u(0, 1); w.u(4, 5)                             // profile space, tier, profile_idc
        w.u(0x0800_0000, 32); w.u(0b1001, 4); w.u(0, 43); w.u(0, 1); w.u(153, 8)
        w.ue(0); w.ue(3); w.u(0, 1)                                 // SPS id, chroma_format_idc 3, separate planes
        w.ue(64); w.ue(UInt64(height))
        if cropBottom > 0 { w.u(1, 1); w.ue(0); w.ue(0); w.ue(0); w.ue(UInt64(cropBottom)) } else { w.u(0, 1) }
        w.ue(0); w.ue(0); w.ue(4); w.u(1, 1); w.ue(1); w.ue(0); w.ue(0)
        w.u(1, 1)
        while w.count % 8 != 0 { w.u(0, 1) }
        return [33 << 1, 0x01] + emulationPrevented(w.bytes)
    }

    struct Bits {
        private(set) var bytes: [UInt8] = []
        private(set) var count = 0
        mutating func u(_ v: UInt64, _ n: Int) {
            for i in stride(from: n - 1, through: 0, by: -1) {
                if count % 8 == 0 { bytes.append(0) }
                if (v >> UInt64(i)) & 1 == 1 { bytes[bytes.count - 1] |= 0x80 >> UInt8(count % 8) }
                count += 1
            }
        }
        mutating func ue(_ v: UInt64) {
            let x = v + 1, length = 64 - x.leadingZeroBitCount
            u(0, length - 1); u(x, length)
        }
    }
}

/// How a stripe picture ends.
enum Tail: Sendable, Equatable {
    case more                        // valid trailer, the update continues
    case end                         // valid trailer declaring the end of the update
    case none                        // slice data and stop bit only
    case origin(Int, end: Bool)      // valid framing and flags with this origin
    case flags(UInt8)                // the stripe's own origin with these flags
    case twoSlices                   // two VCL NAL units, each with a valid end trailer
}

/// The real pipeline and mailbox. `ingest` runs assembly, decode order and the
/// first part of `submit` for every picture decode order releases: parameter-set
/// harvesting, `rebuildDecoder` (SPS, coded height, layout, mailbox generation)
/// and `notePicture`, up to `guard let decoder` — the simulator has no hardware
/// HEVC decoder, so `submit` stops there. Not exercised: its random-access gate
/// (`awaitingRandomAccess`), the hand-over to `noteHandedToDecoding` and
/// `decode`. A picture is then handed over with `noteSubmitted`, as `submit`
/// does once a picture passes that gate; a test hands over only pictures the gate
/// would admit, except where it says it challenges the mailbox directly.
/// Decoder completions are delivered to the mailbox explicitly.
private final class Rig {
    static let ssrcs: [UInt32] = [0x40, 0x41, 0x42, 0x43]
    let ssrcs = Rig.ssrcs
    let mailbox: DesktopUpdateMailbox
    let evidence: EvidenceLog
    let pipeline: MediaPipeline
    let recoveries = Recorder<Int>()
    let originHeight: Int
    let sps: [UInt8]
    private(set) var taken: [DesktopSnapshot] = []
    private var sequence: [UInt16] = [10, 20, 30, 40]
    private var donl: UInt16 = 0
    private var undecoded: [(stripe: Int, ts: UInt32, generation: UInt64, submitted: UInt64)] = []
    private let buffer: CVPixelBuffer = {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_32BGRA, nil, &pb)
        return pb!
    }()

    /// `codedHeight`/`cropBottom`: the SPS; `originHeight`: the geometry the host's trailers count in.
    /// Records are kept so each snapshot carries how its update became final.
    init(codedHeight: Int = 512, cropBottom: Int = 0, canvasHeight: Int = 1998, originHeight: Int? = nil,
         records: Bool = true, evidence: EvidenceLog = EvidenceLog()) {
        let mailbox = DesktopUpdateMailbox(recordsUpdates: records)
        self.mailbox = mailbox
        self.evidence = evidence
        pipeline = MediaPipeline(ssrcToStripe: Dictionary(uniqueKeysWithValues: Rig.ssrcs.enumerated().map { ($1, $0) }),
                                 canvas: (64, canvasHeight), ruleOverride: nil, mailbox: mailbox, evidence: evidence)
        self.originHeight = originHeight ?? codedHeight
        sps = Pictures.sps(height: codedHeight, cropBottom: cropBottom)
        let recoveries = self.recoveries
        pipeline.queue.sync { pipeline.onRecoveryNeeded = { recoveries.add($0) } }
    }

    var state: (generation: UInt64, codedStripeHeight: Int?, mode: UpdateFinality.Mode,
                contradiction: UpdateFinality.Contradiction?, open: UInt32?, protected: Bool) {
        pipeline.queue.sync { pipeline.updateFinalityState }
    }
    var counters: DesktopUpdateMailbox.Counters { mailbox.counters }
    var recoveryRequests: Int { pipeline.counters.snapshot.recoveryRequests }
    var deadline: UInt64? { pipeline.queue.sync { pipeline.nextDeadline } }
    func taken(_ ts: UInt32) -> [DesktopSnapshot] { taken.filter { $0.rtpTimestamp == ts } }

    func pictures(_ stripe: Int, _ tail: Tail, irap: Bool, parameterSets: Bool) -> [[UInt8]] {
        let sets: UInt8 = parameterSets ? 0x08 : 0
        func valid(_ origin: Int, _ end: Bool) -> [UInt8] {
            Pictures.nal(irap: irap, rbsp: Pictures.slice + Pictures.trailer(origin: origin, flags: 0x10 | sets | (end ? 0x02 : 0)))
        }
        switch tail {
        case .more: return [valid(stripe * originHeight, false)]
        case .end: return [valid(stripe * originHeight, true)]
        case .none: return [Pictures.nal(irap: irap, rbsp: Pictures.slice + [0x80])]
        case .origin(let o, let end): return [valid(o, end)]
        case .flags(let f): return [Pictures.nal(irap: irap, rbsp: Pictures.slice + Pictures.trailer(origin: stripe * originHeight, flags: f))]
        case .twoSlices: return [valid(stripe * originHeight, true), valid(stripe * originHeight, true)]
        }
    }

    private func rtp(_ stripe: Int, _ ts: UInt32, marker: Bool, _ payload: [UInt8]) -> Data {
        var w = ByteWriter()
        w.u8(0x80); w.u8((marker ? 0x80 : 0) | 100); w.u16(sequence[stripe]); w.u32(ts); w.u32(ssrcs[stripe]); w.append(payload)
        sequence[stripe] &+= 1
        return Data(w.bytes)
    }

    /// One stripe picture through assembly and decode order, then handed over.
    /// `sps`: VPS/SPS/PPS precede an IRAP picture (a new decoder generation).
    func send(_ stripe: Int, ts: UInt32, _ tail: Tail = .more, at t: UInt64, sps: [UInt8]? = nil, handOver: Bool = true) {
        let vcl = pictures(stripe, tail, irap: sps != nil, parameterSets: sps != nil)
        let nals = (sps.map { [Pictures.vps, $0, Pictures.pps] } ?? []) + vcl
        let d = donl
        donl &+= 1
        var payload: [UInt8]
        if nals.count == 1 {
            payload = Array(nals[0][0..<2]) + [UInt8(d >> 8), UInt8(d & 0xFF)] + Array(nals[0][2...])
        } else {
            payload = [48 << 1, 1, UInt8(d >> 8), UInt8(d & 0xFF)]
            for n in nals { payload += [UInt8(n.count >> 8), UInt8(n.count & 0xFF)] + n }
        }
        let packet = rtp(stripe, ts, marker: true, payload)
        let au = AccessUnit(stripe: stripe, ssrc: ssrcs[stripe], rtpTimestamp: ts, firstSequence: 0, lastSequence: 0,
                            donl: d, nalUnits: nals.map { Data($0) }, completedNanos: t, firstArrivalNanos: t)
        let generation = pipeline.queue.sync {
            pipeline.ingest(packet, arrival: t)
            if handOver { pipeline.noteSubmitted(au, vclNALs: vcl.map { Data($0) }, now: t) }
            return pipeline.updateFinalityState.generation
        }
        if handOver { undecoded.append((stripe, ts, generation, t)) }
    }

    /// A picture that never arrives: its DONL is never seen.
    func lose(_ stripe: Int) { donl &+= 1; sequence[stripe] &+= 1 }

    /// Defensive checks only: hands a picture to `noteSubmitted` without assembly,
    /// decode order or the random-access gate, which in production would drop it.
    func handOverDirectly(_ stripe: Int, ts: UInt32, _ tail: Tail, at t: UInt64) {
        let vcl = pictures(stripe, tail, irap: false, parameterSets: false)
        let au = AccessUnit(stripe: stripe, ssrc: ssrcs[stripe], rtpTimestamp: ts, firstSequence: 0, lastSequence: 0,
                            donl: nil, nalUnits: vcl.map { Data($0) }, completedNanos: t, firstArrivalNanos: t)
        let generation = pipeline.queue.sync {
            pipeline.noteSubmitted(au, vclNALs: vcl.map { Data($0) }, now: t)
            return pipeline.updateFinalityState.generation
        }
        undecoded.append((stripe, ts, generation, t))
    }

    var lastPicture: UInt64 { pipeline.queue.sync { pipeline.lastPictureNanos } }

    /// The first and last of three fragments of a picture arrive; the middle one never does.
    func sendIncomplete(_ stripe: Int, ts: UInt32, at t: UInt64) {
        let nal = pictures(stripe, .end, irap: false, parameterSets: false)[0]
        let d = donl
        donl &+= 1
        let body = Array(nal[2...]), third = body.count / 3
        func fu(_ chunk: ArraySlice<UInt8>, start: Bool, end: Bool) -> [UInt8] {
            [(nal[0] & 0x81) | (49 << 1), nal[1], (start ? 0x80 : 0) | (end ? 0x40 : 0) | HEVCNAL.type(nal[0]),
             UInt8(d >> 8), UInt8(d & 0xFF)] + chunk
        }
        let first = rtp(stripe, ts, marker: false, fu(body[..<third], start: true, end: false))
        sequence[stripe] &+= 1                                              // the middle fragment is lost
        let last = rtp(stripe, ts, marker: true, fu(body[(2 * third)...], start: false, end: true))
        pipeline.queue.sync {
            pipeline.ingest(first, arrival: t)
            pipeline.ingest(last, arrival: t + ms / 2)
        }
    }

    /// The decoder completes the pictures handed to it (optionally only these stripes).
    func decode(at t: UInt64, only stripes: Set<Int>? = nil) {
        var rest: [(stripe: Int, ts: UInt32, generation: UInt64, submitted: UInt64)] = []
        for u in undecoded {
            guard stripes?.contains(u.stripe) ?? true else { rest.append(u); continue }
            mailbox.deliver(DecodedStripe(pixelBuffer: buffer, stripe: u.stripe, rtpTimestamp: u.ts, generation: u.generation,
                                          auSequence: 0, submitNanos: u.submitted, decodedNanos: t))
        }
        undecoded = rest
        takeNew()
    }

    /// The display link takes what is ready; it is presented.
    @discardableResult func takeNew() -> DesktopSnapshot? {
        guard let s = mailbox.take() else { return nil }
        taken.append(s)
        mailbox.note(s.timing, .presented)
        return s
    }

    func poll(_ t: UInt64) {
        pipeline.queue.sync { pipeline.poll(now: t) }
        takeNew()
    }

    func poll(after a: UInt64, through b: UInt64, every step: UInt64 = ms / 2) {
        var t = a
        while t < b { t = min(t + step, b); poll(t) }
    }

    /// A complete first update with the stream's parameter sets; its last stripe
    /// declares the end. Committed (L); proves the declarations (established).
    func establish(ts: UInt32 = 1000, at t: UInt64 = 0, tails: [Tail] = [.more, .more, .more, .end]) {
        send(0, ts: ts, tails[0], at: t, sps: sps)
        for s in 1..<4 { send(s, ts: ts, tails[s], at: t + UInt64(s) * ms) }
        decode(at: t + 4 * ms)
    }
}

// MARK: - Trailer classification

@Suite("HPSS update trailer")
struct UpdateTrailerTests {
    private func classify(_ rbspTail: [UInt8], stripe: Int, height: Int?, stripes: Int = 4, irap: Bool = false) -> UpdateTrailer {
        UpdateTrailer(vclNALs: [Data(Pictures.nal(irap: irap, rbsp: Pictures.slice + rbspTail))], stripe: stripe,
                      stripeCount: stripes, codedHeight: height)
    }

    /// Every stripe of both raw-proven geometries, with every permitted flag
    /// combination; emulation prevention sits inside each of these trailers.
    @Test(arguments: [512, 304], [UInt8(0x10), 0x12, 0x18, 0x1A])
    func eachStripeOriginIsValidWithEveryPermittedFlag(height: Int, flags: UInt8) {
        for k in 0..<4 {
            let tail = Pictures.trailer(origin: k * height, flags: flags)
            let carried = Pictures.emulationPrevented(Pictures.slice + tail)
            #expect(carried.count > Pictures.slice.count + tail.count)          // an emulation-prevention byte was inserted
            #expect(classify(tail, stripe: k, height: height)
                    == .valid(end: flags & 0x02 != 0, parameterSets: flags & 0x08 != 0))
        }
    }

    /// The bounded tail equals the last eight bytes of a full unescape for any
    /// placement of zero runs and 0x03 bytes, including at the window edges.
    @Test func boundedTailMatchesAFullUnescapeAtEveryBoundary() {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt64 { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return seed >> 33 }
        let alphabet: [UInt8] = [0, 0, 0, 3, 3, 1, 2, 0x80, 0x12]
        var cases = 0
        for length in 0...48 {
            for _ in 0..<120 {
                let payload = (0..<length).map { _ in alphabet[Int(next() % UInt64(alphabet.count))] }
                let nal = Data([0x02, 0x01] + payload)
                #expect(UpdateTrailer.rbspTail(nal) == Array(hevcRBSP(payload).suffix(8)), "payload \(payload)")
                cases += 1
            }
        }
        // Emulation-prevention bytes right at, just before and just after the window start.
        let window = UpdateTrailer.carriedTail
        for shift in -3...3 {
            var payload = [UInt8](repeating: 0x55, count: 40)
            let at = payload.count - window + shift
            payload[at - 2] = 0; payload[at - 1] = 0; payload[at] = 3; payload[at + 1] = 0; payload[at + 2] = 0; payload[at + 3] = 3
            #expect(UpdateTrailer.rbspTail(Data([0x02, 0x01] + payload)) == Array(hevcRBSP(payload).suffix(8)))
        }
        #expect(cases == 49 * 120)
    }

    @Test func missingAndTruncatedTrailers() {
        #expect(classify([0x80], stripe: 0, height: 512) == .missing)                          // slice data only
        #expect(UpdateTrailer(vclNALs: [Data([0x02, 0x01, 0x80, 0, 0, 2, 0, 0, 0])], stripe: 0, stripeCount: 4,
                              codedHeight: 512) == .missing)                                    // seven RBSP bytes
        #expect(UpdateTrailer(vclNALs: [Data([0x02])], stripe: 0, stripeCount: 4, codedHeight: 512) == .missing)
        #expect(classify([0x80, 0, 0, 2, 0, 1, 0, 0x12], stripe: 1, height: 512) == .missing)  // T[5] non-zero
        #expect(classify([0x80, 0, 0, 2, 0, 0, 1, 0x12], stripe: 1, height: 512) == .missing)  // T[6] non-zero
        #expect(classify([0x80, 0, 0, 2, 0, 0, 0, 0x0A], stripe: 1, height: 512) == .missing)  // no 0x10 flag
        #expect(classify([0x80, 1, 0, 2, 0, 1, 0, 0x12], stripe: 1, height: 512) == .missing)  // missing is tested first
    }

    @Test func invalidFramingAndFlags() {
        #expect(classify([0x00, 0, 0, 2, 0, 0, 0, 0x12], stripe: 1, height: 512) == .invalid(.framing))
        #expect(classify([0x80, 1, 0, 2, 0, 0, 0, 0x12], stripe: 1, height: 512) == .invalid(.framing))
        #expect(classify([0x80, 0, 1, 2, 0, 0, 0, 0x12], stripe: 1, height: 512) == .invalid(.framing))
        for flags: UInt8 in [0x11, 0x14, 0x30, 0x50, 0x90, 0xFF] {
            #expect(classify([0x80, 0, 0, 2, 0, 0, 0, flags], stripe: 1, height: 512) == .invalid(.flags))
        }
        #expect(classify([0x00, 0, 0, 2, 0, 0, 0, 0x11], stripe: 1, height: 512) == .invalid(.framing))  // framing first
    }

    /// Only k × coded height is valid; another stripe's origin is a contradiction;
    /// anything else, or no geometry, is unsupported. The band byte alone is not an origin.
    @Test func foreignUnsupportedAndUnknownOrigins() {
        #expect(classify(Pictures.trailer(origin: 1024, flags: 0x12), stripe: 1, height: 512) == .invalid(.foreignOrigin))
        #expect(classify(Pictures.trailer(origin: 0, flags: 0x12), stripe: 3, height: 512) == .invalid(.foreignOrigin))
        #expect(classify(Pictures.trailer(origin: 513, flags: 0x12), stripe: 1, height: 512) == .unsupported(.origin))
        #expect(classify(Pictures.trailer(origin: 2048, flags: 0x12), stripe: 1, height: 512) == .unsupported(.origin))  // a fifth stripe
        #expect(classify(Pictures.trailer(origin: 1, flags: 0x12), stripe: 1, height: 512) == .unsupported(.origin))     // band byte = index
        #expect(classify(Pictures.trailer(origin: 512, flags: 0x12), stripe: 1, height: nil) == .unsupported(.origin))
        #expect(classify(Pictures.trailer(origin: 0, flags: 0x12), stripe: 0, height: 0) == .unsupported(.origin))
        #expect(classify(Pictures.trailer(origin: 2048, flags: 0x12), stripe: 4, height: 512) == .unsupported(.origin))  // stripe ≥ count
        #expect(classify(Pictures.trailer(origin: 0, flags: 0x12), stripe: -1, height: 512) == .unsupported(.origin))
        #expect(classify(Pictures.trailer(origin: 0, flags: 0x12), stripe: 0, height: 512, stripes: 0) == .unsupported(.origin))
        // The product overflows: never equal to a 16-bit origin, never valid.
        let huge = UpdateTrailer(vclNALs: [Data(Pictures.nal(rbsp: Pictures.slice + Pictures.trailer(origin: 0, flags: 0x12)))],
                                 stripe: Int.max / 2, stripeCount: Int.max, codedHeight: 512)
        #expect(!huge.isValid)
        #expect(classify(Pictures.trailer(origin: 0xFFFF, flags: 0x12), stripe: 1, height: 16384) == .unsupported(.origin))
    }

    /// The same bytes are valid only under the coded height they count in.
    @Test func originsAreCountedInCodedRowsOfTheSPSInEffect() {
        let tail = Pictures.trailer(origin: 512, flags: 0x10)
        #expect(classify(tail, stripe: 1, height: 512) == .valid(end: false, parameterSets: false))
        #expect(classify(tail, stripe: 1, height: 500) == .unsupported(.origin))               // visible height
        #expect(classify(Pictures.trailer(origin: 608, flags: 0x10), stripe: 1, height: 304) == .invalid(.foreignOrigin))
        #expect(classify(tail, stripe: 1, height: 304) == .unsupported(.origin))
    }

    @Test func moreThanOneVCLNALUnitIsAnUnsupportedLayout() {
        let picture = Data(Pictures.nal(rbsp: Pictures.slice + Pictures.trailer(origin: 512, flags: 0x12)))
        #expect(UpdateTrailer(vclNALs: [picture, picture], stripe: 1, stripeCount: 4, codedHeight: 512) == .unsupported(.layout))
        #expect(UpdateTrailer(vclNALs: [], stripe: 1, stripeCount: 4, codedHeight: 512) == .unsupported(.layout))
    }
}

// MARK: - Finality through the pipeline

@Suite("End-of-update finality", .serialized)
struct UpdateFinalityTests {
    /// A whole update closed by its last stripe proves the declarations. The
    /// last stripe and the declaration on the same picture close it once (L).
    @Test func aWholeUpdateClosedByItsLastStripeEstablishesTheDeclarations() {
        let rig = Rig(records: true)
        #expect(rig.state.mode == .observing)
        rig.establish()
        #expect(rig.state.mode == .established && rig.state.contradiction == nil && rig.state.codedStripeHeight == 512)
        #expect(rig.taken.map(\.timing.finality) == [.lastStripe] && rig.taken.first?.changedStripes == [0, 1, 2, 3])
        let records = rig.mailbox.drainRecords()
        #expect(records.count == 1 && records.first?.outcome == .presented && records.first?.finality == .lastStripe)
    }

    /// N also proves completeness: a partial update with its declaration on its
    /// final member, closed by the next timestamp, establishes; the next one is protected.
    @Test func aWholeUpdateClosedByANewerTimestampEstablishesTheDeclarations() {
        let rig = Rig()
        rig.establish(tails: [.more, .more, .more, .more])                     // valid, but no declaration
        #expect(rig.state.mode == .observing)
        for s in 0..<3 { rig.send(s, ts: 1400, s == 2 ? .end : .more, at: (20 + UInt64(s)) * ms) }
        #expect(rig.state.mode == .observing && rig.state.open == 1400 && !rig.state.protected)
        rig.send(0, ts: 1800, .more, at: 24 * ms)
        #expect(rig.state.mode == .established && rig.state.open == 1800 && rig.state.protected)
        rig.decode(at: 25 * ms, only: [0, 1, 2])
        #expect(rig.taken(1400).map(\.timing.finality) == [.newerTimestamp])
    }

    /// A complete partial update ends at its declaration: final at submission,
    /// committed as soon as every member is decoded, with no settle wait.
    @Test(arguments: [0, 1, 2])
    func completePartialUpdateIsFinalAtItsDeclaration(finalStripe: Int) throws {
        let rig = Rig()
        rig.establish()
        for s in 0...finalStripe { rig.send(s, ts: 1400, s == finalStripe ? .end : .more, at: (20 + UInt64(s)) * ms) }
        #expect(rig.state.open == nil)
        if finalStripe > 0 {
            rig.decode(at: 21 * ms + UInt64(finalStripe) * ms, only: [0])
            #expect(rig.taken(1400).isEmpty)                                    // waits for every member
        }
        rig.decode(at: (21 + UInt64(finalStripe)) * ms + ms / 2)
        let snapshot = try #require(rig.taken(1400).first)
        #expect(snapshot.timing.finality == .endOfUpdate && snapshot.changedStripes == Array(0...finalStripe))
        #expect(rig.counters.splitCommits == 0 && rig.state.mode == .established)
    }

    /// Partial updates need not be contiguous: a declaration on stripe 1 or 2 ends them.
    @Test(arguments: [[1], [2], [0, 2], [1, 2]])
    func noncontiguousPartialUpdatesEndAtTheirDeclaration(members: [Int]) throws {
        let rig = Rig()
        rig.establish()
        for (i, s) in members.enumerated() { rig.send(s, ts: 1400, s == members.last ? .end : .more, at: (20 + UInt64(i)) * ms) }
        rig.decode(at: 30 * ms)
        let snapshot = try #require(rig.taken(1400).first)
        #expect(snapshot.timing.finality == .endOfUpdate && snapshot.changedStripes == members)
        #expect(snapshot.stripes.map { $0?.rtpTimestamp ?? 0 } == (0..<4).map { members.contains($0) ? UInt32(1400) : 1000 })
    }

    /// Members 0–1, more than 5 ms of nothing, then members 2–3 with the
    /// declaration: one coherent commit, no presentable half, no split.
    @Test func incrementalUpdateAcrossAGapIsCommittedOnce() {
        let rig = Rig(records: true)
        rig.establish()
        rig.send(0, ts: 1400, .more, at: 20 * ms)
        rig.send(1, ts: 1400, .more, at: 21 * ms)
        rig.decode(at: 22 * ms)
        rig.poll(after: 22 * ms, through: 28 * ms)
        #expect(rig.taken(1400).isEmpty && rig.state.open == 1400 && rig.state.protected)
        rig.send(2, ts: 1400, .more, at: 28 * ms)
        rig.send(3, ts: 1400, .end, at: 29 * ms)
        rig.decode(at: 30 * ms)
        rig.poll(30 * ms)
        #expect(rig.taken(1400).map(\.changedStripes) == [[0, 1, 2, 3]])
        #expect(rig.counters.splitCommits == 0 && rig.counters.committedUnique == 2)
        let records = rig.mailbox.drainRecords()                                  // one terminal record per update
        #expect(records.map(\.rtpTimestamp) == [1000, 1400] && records.allSatisfy { $0.outcome == .presented })
    }

    /// Streams that never prove the declarations keep the settle rule exactly:
    /// a partial update is final 5 ms after its last member, and a pause inside
    /// an update still splits it (a limitation of those streams).
    @Test(arguments: [Tail.none, .twoSlices, .origin(7, end: true)])
    func streamsWithoutProvenDeclarationsKeepTheSettleRule(tail: Tail) {
        let rig = Rig()
        rig.establish(tails: [tail, tail, tail, tail])
        #expect(rig.state.mode == .observing && rig.taken(1000).count == 1)
        rig.send(0, ts: 1400, tail, at: 20 * ms)
        rig.decode(at: 21 * ms)
        rig.poll(24_999_999)
        #expect(rig.taken(1400).isEmpty)
        rig.poll(25 * ms)
        #expect(rig.taken(1400).map(\.timing.finality) == [.settled])
        rig.send(0, ts: 1800, tail, at: 40 * ms)
        rig.send(1, ts: 1800, tail, at: 41 * ms)
        rig.decode(at: 42 * ms)
        rig.poll(after: 42 * ms, through: 48 * ms)
        rig.send(2, ts: 1800, tail, at: 48 * ms)
        rig.send(3, ts: 1800, tail, at: 49 * ms)
        rig.decode(at: 50 * ms)
        #expect(rig.taken(1800).map(\.changedStripes) == [[0, 1], [2, 3]] && rig.counters.splitCommits == 1)
        #expect(rig.state.mode == .observing)
    }

    /// The settle rule proves nothing: neither a settled update nor the trailing
    /// part of one (closed by L or N) establishes; a whole update then does.
    @Test func settledUpdatesAndTrailingPartsNeverEstablish() {
        let rig = Rig()
        rig.send(0, ts: 1000, .end, at: 0, sps: rig.sps)                         // complete, but settles
        rig.decode(at: ms)
        rig.poll(after: ms, through: 6 * ms)
        #expect(rig.state.mode == .observing && rig.state.open == nil)
        rig.send(1, ts: 1000, .more, at: 7 * ms)                                 // stripes 1–3 complete coverage
        rig.send(2, ts: 1000, .more, at: 8 * ms)
        rig.send(3, ts: 1000, .end, at: 9 * ms)                                  // trailing part closed by L
        rig.decode(at: 10 * ms)
        #expect(rig.state.mode == .observing)
        rig.send(0, ts: 1400, .more, at: 20 * ms)
        rig.decode(at: 21 * ms)
        rig.poll(after: 21 * ms, through: 26 * ms)                               // settles
        rig.send(1, ts: 1400, .end, at: 27 * ms)                                 // trailing part …
        rig.send(0, ts: 1800, .more, at: 30 * ms)                                // … closed by N
        #expect(rig.state.mode == .observing)
        rig.poll(after: 30 * ms, through: 36 * ms)
        for s in 0..<4 { rig.send(s, ts: 2200, s == 3 ? .end : .more, at: (40 + UInt64(s)) * ms) }
        #expect(rig.state.mode == .established)
    }

    enum Contradicting: String, CaseIterable, Sendable {
        case memberAfterDeclaration, secondDeclaration, noDeclarationAtLastStripe, noDeclarationAtNewerTimestamp, foreignOrigin, missingTrailer
    }

    /// Each contradiction of the proof revokes it for the rest of the generation,
    /// once, and nothing re-establishes it. An update ended too early may already
    /// have been presented; its late member then commits as a split, as after S.
    @Test(arguments: Contradicting.allCases)
    func aContradictionRevokesForTheRestOfTheGeneration(_ kind: Contradicting) {
        let rig = Rig()
        rig.establish()
        let expected: UpdateFinality.Contradiction
        switch kind {
        case .memberAfterDeclaration, .secondDeclaration:
            rig.send(0, ts: 1400, .end, at: 20 * ms)
            rig.decode(at: 21 * ms)
            #expect(rig.taken(1400).count == 1)                                  // presented before anything contradicts it
            rig.send(1, ts: 1400, kind == .secondDeclaration ? .end : .more, at: 22 * ms)
            rig.decode(at: 23 * ms)
            rig.poll(after: 23 * ms, through: 28 * ms)                           // the late part settles
            #expect(rig.taken(1400).map(\.changedStripes) == [[0], [1]] && rig.counters.splitCommits == 1)
            expected = .lateMember
        case .noDeclarationAtLastStripe:
            for s in 0..<4 { rig.send(s, ts: 1400, .more, at: (20 + UInt64(s)) * ms) }
            rig.decode(at: 25 * ms)
            #expect(rig.taken(1400).map(\.timing.finality) == [.lastStripe])     // L stays sound
            expected = .missingEnd
        case .noDeclarationAtNewerTimestamp:
            rig.send(0, ts: 1400, .more, at: 20 * ms)
            rig.send(1, ts: 1400, .more, at: 21 * ms)
            rig.send(0, ts: 1800, .end, at: 36 * ms)
            rig.decode(at: 37 * ms)
            #expect(rig.taken(1400).map(\.timing.finality) == [.newerTimestamp])
            #expect(rig.state.open == 1800 && !rig.state.protected)              // opened after revocation: settles
            rig.poll(after: 37 * ms, through: 41 * ms)
            #expect(rig.taken(1800).map(\.timing.finality) == [.settled])        // its declaration is not used
            expected = .missingEnd
        case .foreignOrigin, .missingTrailer:
            rig.send(1, ts: 1400, kind == .foreignOrigin ? .origin(1024, end: true) : .none, at: 20 * ms)
            rig.decode(at: 21 * ms)
            expected = .trailer
        }
        #expect(rig.state.mode == .revoked && rig.state.contradiction == expected)
        for s in 0..<4 { rig.send(s, ts: 3000, s == 3 ? .end : .more, at: (100 + UInt64(s)) * ms) }
        rig.send(0, ts: 3400, .end, at: 120 * ms)
        #expect(rig.state.mode == .revoked && rig.state.contradiction == expected)
        #expect(rig.state.open == 3400 && !rig.state.protected)                  // legacy settle again
    }

    /// An update opened under the proof stays protected when a later member
    /// revokes it: it does not settle, and N closes it; the update opened after
    /// the revocation settles again.
    @Test func revocationKeepsTheOpenUpdateProtected() {
        let rig = Rig()
        rig.establish()
        rig.send(0, ts: 1400, .more, at: 20 * ms)
        rig.send(1, ts: 1400, .none, at: 21 * ms)
        #expect(rig.state.mode == .revoked && rig.state.contradiction == .trailer)
        rig.decode(at: 22 * ms)
        rig.poll(after: 22 * ms, through: 35 * ms)
        #expect(rig.taken(1400).isEmpty && rig.state.open == 1400 && rig.state.protected)
        rig.send(2, ts: 1400, .end, at: 35 * ms)                                 // a declaration after revocation is ignored
        #expect(rig.state.open == 1400)
        rig.send(0, ts: 1800, .none, at: 36 * ms)                                // N closes it, opens a legacy update
        #expect(rig.state.open == 1800 && !rig.state.protected)
        rig.decode(at: 37 * ms)
        #expect(rig.taken(1400).map(\.timing.finality) == [.newerTimestamp] && rig.taken(1400).first?.changedStripes == [0, 1, 2])
        rig.poll(after: 37 * ms, through: 42 * ms)
        #expect(rig.taken(1800).map(\.timing.finality) == [.settled] && rig.counters.splitCommits == 0)
    }

    /// The declaring picture arrives in part and the assembler gives it up:
    /// the update is abandoned and recovery requested, never presented.
    @Test(arguments: [true, false])
    func partialLossOfTheDeclaringPictureIsNeverPresented(established: Bool) {
        let rig = Rig()
        rig.establish(tails: established ? [.more, .more, .more, .end] : [.none, .none, .none, .none])
        rig.pipeline.queue.sync { rig.pipeline.setReferenceAcknowledgments(active: true) }
        for s in 0..<3 { rig.send(s, ts: 1400, established ? .more : .none, at: (20 + UInt64(s)) * ms) }
        rig.decode(at: 23 * ms)
        rig.sendIncomplete(3, ts: 1400, at: 23 * ms)
        rig.poll(after: 23 * ms, through: 43 * ms)
        #expect(rig.recoveryRequests == 0 && rig.taken(1400).isEmpty)
        let ack = rig.pipeline.queue.sync {
            rig.pipeline.noteHandedToDecoding(stripe: 0, donl: 4)                // still waiting to be sent
            rig.pipeline.poll(now: 44 * ms)                                      // the gap wait ends: loss
            return rig.pipeline.referenceAcknowledgmentState.counters
        }
        rig.poll(after: 44 * ms, through: 60 * ms)
        #expect(rig.recoveryRequests == 1 && rig.recoveries.all == [3] && ack.dropped == 1)
        #expect(rig.taken(1400).isEmpty && rig.counters.discardedIncomplete == 1 && rig.state.open == nil)
    }

    /// The whole declaring picture is lost; the next update exposes the decode
    /// order gap. Under the proof the update waits and is abandoned; without it
    /// the settle rule presents it incomplete (the limitation it removes).
    @Test(arguments: [true, false])
    func wholeLostDeclaringPictureIsAbandonedUnderTheProof(established: Bool) {
        let rig = Rig(records: true)
        rig.establish(tails: established ? [.more, .more, .more, .end] : [.none, .none, .none, .none])
        for s in 0..<3 { rig.send(s, ts: 1400, established ? .more : .none, at: (20 + UInt64(s)) * ms) }
        rig.lose(3)
        rig.decode(at: 23 * ms)
        rig.poll(after: 23 * ms, through: 36 * ms, every: ms)
        rig.send(0, ts: 1800, .more, at: 36_700_000, handOver: false)            // held: DONL 7 is missing
        rig.poll(after: 36 * ms, through: 60 * ms, every: ms)
        #expect(rig.recoveryRequests == 1)
        if established {
            #expect(rig.taken(1400).isEmpty && rig.counters.discardedIncomplete == 1)
            let records = rig.mailbox.drainRecords().filter { $0.rtpTimestamp == 1400 }
            #expect(records.map(\.outcome) == [.abandoned] && records.first?.members == 0b0111)
        } else {
            #expect(rig.taken(1400).map(\.changedStripes) == [[0, 1, 2]] && rig.counters.discardedIncomplete == 0)
        }
    }

    /// A protected update silent until the horizon is abandoned through recovery
    /// exactly once — not before, never finalized; later members do not extend
    /// the deadline, revocation keeps it. Its late member takes the production
    /// path: decode order holds it until the random-access picture, then drops it
    /// as before random access; late decoder callbacks change nothing.
    @Test func aProtectedUpdateIsAbandonedOnceAtTheHorizon() {
        let rig = Rig(records: true)
        rig.establish()
        rig.pipeline.queue.sync { rig.pipeline.setReferenceAcknowledgments(active: true) }
        let first: UInt64 = 20 * ms
        rig.send(0, ts: 1400, .more, at: first)
        rig.poll(after: first, through: first + 500 * ms, every: 5 * ms)
        rig.send(1, ts: 1400, .more, at: first + 500 * ms)                       // does not extend the deadline
        rig.poll(after: first + 500 * ms, through: first + 600 * ms, every: 5 * ms)
        rig.send(2, ts: 1400, .none, at: first + 600 * ms)                       // revokes; the update stays protected
        #expect(rig.state.mode == .revoked && rig.state.protected)
        rig.poll(after: first + 600 * ms, through: first + UpdateFinality.horizonNanos - 1, every: 5 * ms)
        #expect(rig.recoveryRequests == 0 && rig.state.open == 1400 && rig.taken(1400).isEmpty)
        let ack = rig.pipeline.queue.sync {
            rig.pipeline.noteHandedToDecoding(stripe: 0, donl: 4)
            rig.pipeline.poll(now: first + UpdateFinality.horizonNanos)
            return rig.pipeline.referenceAcknowledgmentState.counters
        }
        #expect(rig.recoveryRequests == 1 && rig.recoveries.all == [0] && ack.dropped == 1)
        #expect(rig.state.open == nil && rig.counters.discardedIncomplete == 1)
        rig.poll(after: first + UpdateFinality.horizonNanos, through: first + 1_500 * ms, every: 5 * ms)
        #expect(rig.recoveryRequests == 1)
        let shown = rig.lastPicture
        rig.send(3, ts: 1400, .end, at: first + 1_501 * ms, handOver: false)    // the late member (DONL 7)
        #expect(rig.lastPicture == shown)                                        // held: no random access yet
        let arrival = first + 1_540 * ms
        rig.send(0, ts: 5000, .more, at: arrival, sps: rig.sps, handOver: false) // random access (DONL 8)
        #expect(rig.lastPicture == arrival)
        #expect(rig.pipeline.counters.snapshot.orderSkips["before random access"] == 1)   // the late member, dropped
        rig.decode(at: first + 1_545 * ms)                                       // late callbacks of its three pictures
        rig.mailbox.noteFinal(rtpTimestamp: 1400, generation: rig.state.generation)
        #expect(rig.taken(1400).isEmpty && rig.state.open == nil && rig.counters.orphanedStripes == 3)
        #expect(rig.counters.discardedIncomplete == 1 && rig.recoveryRequests == 1)
        let records = rig.mailbox.drainRecords().filter { $0.rtpTimestamp == 1400 }
        #expect(records.map(\.outcome) == [.abandoned])                          // one terminal record
    }

    /// An open update under the settle rule is due one settle wait after its
    /// last submission; polling then closes it and nothing stays due.
    @Test func anOpenUpdateIsDueWhenItsSettleWaitEnds() {
        let rig = Rig()
        #expect(rig.deadline == nil)
        rig.send(0, ts: 1000, .end, at: 0, sps: rig.sps)
        #expect(rig.deadline == MediaPipeline.updateSettleNanos)
        rig.send(1, ts: 1000, .more, at: 2 * ms)
        #expect(rig.deadline == 2 * ms + MediaPipeline.updateSettleNanos)
        rig.decode(at: 3 * ms)
        rig.poll(7 * ms - 1)
        #expect(rig.state.open == 1000 && rig.deadline == 7 * ms)
        rig.poll(7 * ms)
        #expect(rig.state.open == nil && rig.deadline == nil)
    }

    /// While a stripe of the open update is still arriving the update cannot
    /// settle: what is due is that stripe's own wait, and its loss ends the
    /// update through recovery.
    @Test func aSettleBlockedByAnArrivingStripeIsDueAtThatStripesWait() {
        let rig = Rig()
        rig.send(0, ts: 1000, .end, at: 0, sps: rig.sps)
        rig.decode(at: ms)
        rig.poll(after: ms, through: 6 * ms)
        rig.send(0, ts: 1400, .more, at: 20 * ms)
        rig.sendIncomplete(1, ts: 1400, at: 21 * ms)                             // its marker arrives at 21.5 ms
        let gap = 21 * ms + ms / 2 + 20 * ms
        #expect(rig.deadline == gap)                                             // not the settle time (25 ms)
        rig.poll(gap - 1)
        #expect(rig.state.open == 1400 && rig.recoveryRequests == 0)
        rig.poll(gap)
        #expect(rig.state.open == nil && rig.recoveryRequests == 1 && rig.taken(1400).isEmpty)
        #expect(rig.deadline == gap + RecoveryRetry.intervalNanos)
    }

    /// A protected update is due at its horizon only: later members do not move it.
    @Test func aProtectedUpdateIsDueAtItsHorizon() {
        let rig = Rig()
        rig.establish()
        #expect(rig.deadline == nil)
        let first: UInt64 = 20 * ms
        rig.send(0, ts: 1400, .more, at: first)
        #expect(rig.deadline == first + UpdateFinality.horizonNanos)
        rig.send(1, ts: 1400, .more, at: first + 500 * ms)
        #expect(rig.deadline == first + UpdateFinality.horizonNanos)
        rig.poll(first + UpdateFinality.horizonNanos)
        #expect(rig.recoveryRequests == 1 && rig.state.open == nil)
        #expect(rig.deadline == first + UpdateFinality.horizonNanos + RecoveryRetry.intervalNanos)
    }

    /// The live timer closes a settling update at its deadline, with no further packet.
    @Test func theLiveTimerSettlesAnOpenUpdateWithoutFurtherPackets() async throws {
        let rig = Rig()
        let now = DispatchTime.now().uptimeNanoseconds
        rig.pipeline.queue.sync { rig.pipeline.startPolling() }
        rig.send(0, ts: 1000, .end, at: now, sps: rig.sps)
        rig.pipeline.queue.sync { rig.pipeline.poll(now: now) }                  // a batch of media work ends: the timer is armed
        #expect(rig.state.open == 1000)
        for _ in 0..<200 where rig.state.open != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(rig.state.open == nil)
        rig.pipeline.queue.sync { rig.pipeline.stopPolling() }
    }

    /// Defence in depth, not a production path: a member of an update abandoned
    /// at the horizon is handed straight to `noteSubmitted`, past the decode
    /// order and random-access gate that would drop it. The mailbox still refuses
    /// it, so the update cannot be resurrected.
    @Test func theMailboxRefusesAMemberOfAnAbandonedUpdateHandedOverDirectly() {
        let rig = Rig(records: true)
        rig.establish()
        let first: UInt64 = 20 * ms
        rig.send(0, ts: 1400, .more, at: first)
        rig.poll(after: first, through: first + UpdateFinality.horizonNanos, every: 5 * ms)
        #expect(rig.recoveryRequests == 1 && rig.counters.discardedIncomplete == 1 && rig.state.open == nil)
        rig.handOverDirectly(3, ts: 1400, .end, at: first + 1_010 * ms)
        #expect(rig.state.open == nil && rig.state.mode == .established)
        rig.decode(at: first + 1_012 * ms)                                       // late callbacks: stripes 0 and 3
        rig.mailbox.noteFinal(rtpTimestamp: 1400, generation: rig.state.generation, how: .endOfUpdate)
        #expect(rig.takeNew() == nil && rig.taken(1400).isEmpty && rig.counters.orphanedStripes == 2)
        let records = rig.mailbox.drainRecords().filter { $0.rtpTimestamp == 1400 }
        #expect(records.map(\.outcome) == [.abandoned])
    }

    /// The declaring picture is lost entirely and nothing follows until the
    /// horizon: the update is abandoned and recovery begins once. The
    /// random-access picture the host then sends, at the next DONL, is released
    /// by decode order on arrival — the lost DONL belonged to the abandoned
    /// update — with no second recovery and no decode-order gap.
    /// Observed where `submit` receives a released picture (`lastPictureNanos`,
    /// `waitingForParameterSets`); its acceptance as random access lies behind
    /// the hardware decoder guard and is not exercised in the simulator.
    @Test func theRecoveryPictureAfterTheHorizonIsReleasedAtOnce() {
        let rig = Rig()
        rig.establish()                                                          // DONL 0–3
        let first: UInt64 = 20 * ms
        rig.send(0, ts: 1400, .more, at: first)                                  // DONL 4, protected
        rig.lose(1)                                                              // DONL 5, the declaring picture
        rig.decode(at: first + ms)
        rig.poll(after: first + ms, through: first + UpdateFinality.horizonNanos - 1, every: 5 * ms)
        #expect(rig.taken(1400).isEmpty && rig.recoveryRequests == 0)
        rig.poll(first + UpdateFinality.horizonNanos)
        let atExpiry = rig.pipeline.counters.snapshot
        #expect(atExpiry.recoveryRequests == 1 && rig.counters.discardedIncomplete == 1)
        let arrival = first + UpdateFinality.horizonNanos + 40 * ms
        rig.send(0, ts: 5000, .more, at: arrival, sps: rig.sps, handOver: false)  // DONL 6, random access
        let released = rig.pipeline.counters.snapshot
        #expect(rig.pipeline.queue.sync { rig.pipeline.lastPictureNanos } == arrival)
        #expect(released.waitingForParameterSets == atExpiry.waitingForParameterSets + 1)
        rig.poll(after: arrival, through: arrival + 100 * ms, every: 5 * ms)
        let after = rig.pipeline.counters.snapshot
        #expect(after.recoveryRequests == 1)
        #expect(after.lostAUs == atExpiry.lostAUs && after.lossReasons["decode-order gap"] == nil,
                "lost \(atExpiry.lostAUs) → \(after.lostAUs), reasons \(after.lossReasons)")
        #expect(rig.taken(1400).isEmpty && rig.counters.discardedIncomplete == 1)
    }

    /// A random-access picture arriving 10 ms before recovery would be given up
    /// reaches `submit` before that deadline, not after it. (Its acceptance,
    /// which ends recovery, lies behind the hardware decoder guard: the simulator
    /// still gives up, so only the order of release and deadline is asserted.)
    @Test func theRecoveryPictureIsReleasedBeforeTheGiveUpDeadline() {
        let rig = Rig()
        let failures = Recorder<String>()
        rig.pipeline.queue.sync { rig.pipeline.onFailure = { failures.add($0) } }
        rig.establish()
        let first: UInt64 = 20 * ms
        rig.send(0, ts: 1400, .more, at: first)
        rig.lose(1)
        let expiry = first + UpdateFinality.horizonNanos, deadline = expiry + RecoveryRetry.limitNanos
        rig.poll(after: first, through: deadline - 10 * ms, every: 5 * ms)
        #expect(rig.recoveryRequests == 1 && failures.all.isEmpty)
        let arrival = deadline - 10 * ms
        rig.send(0, ts: 5000, .more, at: arrival, sps: rig.sps, handOver: false)
        func lastPicture() -> UInt64 { rig.pipeline.queue.sync { rig.pipeline.lastPictureNanos } }
        var releasedAt: UInt64? = lastPicture() >= arrival ? lastPicture() : nil
        var gaveUpAt: UInt64?
        var t = arrival
        while t < deadline + 40 * ms {
            t += 5 * ms
            rig.poll(t)
            if releasedAt == nil, lastPicture() >= arrival { releasedAt = lastPicture() }
            if gaveUpAt == nil, !failures.all.isEmpty { gaveUpAt = t }
        }
        #expect(releasedAt == arrival && gaveUpAt == deadline,
                "released at \(releasedAt.map { "\($0)" } ?? "-"), gave up at \(gaveUpAt.map { "\($0)" } ?? "-"), deadline \(deadline)")
        #expect(rig.recoveryRequests == 1)
    }

    /// A declaration just before the horizon ends the update; an update already
    /// final is never abandoned because its decoding takes longer than the horizon.
    @Test(arguments: [false, true])
    func finalityBeforeTheHorizonPreventsRecovery(lastStripe: Bool) throws {
        let rig = Rig()
        rig.establish()
        let first: UInt64 = 20 * ms
        rig.send(0, ts: 1400, .more, at: first)
        let declared = lastStripe ? first + 3 * ms : first + UpdateFinality.horizonNanos - ms
        if lastStripe {
            for s in 1..<4 { rig.send(s, ts: 1400, s == 3 ? .end : .more, at: first + UInt64(s) * ms) }
        } else {
            rig.poll(after: first, through: declared, every: 5 * ms)
            rig.send(1, ts: 1400, .end, at: declared)
        }
        #expect(rig.state.open == nil)
        rig.poll(after: declared, through: first + 1_400 * ms, every: 5 * ms)    // decoding has not completed
        #expect(rig.recoveryRequests == 0 && rig.taken(1400).isEmpty)
        rig.decode(at: first + 1_450 * ms)
        let snapshot = try #require(rig.taken(1400).first)
        #expect(snapshot.timing.finality == (lastStripe ? .lastStripe : .endOfUpdate))
    }

    /// A stream held and taken up again is the same stream in a generation
    /// that observes again, as after a reset: the update open when it was
    /// held is abandoned, what arrives meanwhile is dropped unseen, and one
    /// random-access picture is asked for when it is taken up again, when the
    /// decoder is made again from the parameter sets the stream gave.
    @Test func aStreamHeldAndTakenUpAgainObservesAgainInANewGeneration() {
        let rig = Rig()
        rig.establish()
        rig.send(0, ts: 1400, .more, at: 20 * ms)
        let old = rig.state
        #expect(old.mode == .established && old.open == 1400 && old.protected && old.codedStripeHeight == 512)
        rig.pipeline.queue.sync { rig.pipeline.setHeld(true, now: 21 * ms) }
        #expect(rig.state.open == nil && rig.state.generation == old.generation && rig.deadline == nil)
        let abandoned = rig.counters
        rig.send(1, ts: 1400, .more, at: 22 * ms, handOver: false)             // dropped on arrival
        rig.send(0, ts: 1800, .more, at: 25 * ms, sps: Pictures.sps(height: 500), handOver: false)
        rig.poll(after: 25 * ms, through: 30_000 * ms, every: 100 * ms)
        #expect(rig.state.generation == old.generation && rig.state.codedStripeHeight == 512)   // the new parameter sets were not looked at
        #expect(rig.recoveries.all.isEmpty && rig.recoveryRequests == 0 && rig.deadline == nil)
        rig.pipeline.queue.sync { rig.pipeline.setHeld(false, now: 30_000 * ms) }
        let new = rig.state
        #expect(new.generation > old.generation && new.mode == .observing && new.contradiction == nil)
        #expect(new.open == nil && !new.protected && new.codedStripeHeight == 512)
        #expect(rig.recoveries.all == [0] && rig.recoveryRequests == 1 && rig.deadline != nil)
        // The old generation's callbacks are void.
        rig.decode(at: 30_001 * ms)
        #expect(rig.counters.staleGenerationDrops == abandoned.staleGenerationDrops + 1)
        #expect(rig.taken(1400).isEmpty)
    }

    /// A held stream is taken up again and its decoder cannot be made (here
    /// none can be made from its parameter sets). The random-access picture
    /// it asked for finds no decoder and ends nothing. Each repeat of the
    /// request first makes the decoder again, and at the recovery's bound,
    /// not before and only once, the stream fails saying that the decoder
    /// could not be made, with what was tried; nothing is made after that.
    @Test func aDecoderThatCannotBeMadeAgainIsMadeAtEachRequestUntilTheStreamFailsSayingSo() {
        let rig = Rig(), failures = Recorder<String>()
        rig.pipeline.queue.sync { rig.pipeline.onFailure = { failures.add($0) } }
        rig.establish()
        rig.pipeline.queue.sync { rig.pipeline.setHeld(true, now: 1_000 * ms) }
        let held = (generation: rig.state.generation, counters: rig.pipeline.counters.snapshot, requests: rig.recoveries.all.count)
        rig.pipeline.queue.sync { rig.pipeline.setHeld(false, now: 2_000 * ms) }
        let takenUp = rig.state.generation
        #expect(takenUp > held.generation && rig.recoveries.all.count == held.requests + 1)
        rig.send(0, ts: 9_000, .more, at: 2_100 * ms, sps: rig.sps, handOver: false)     // the picture asked for
        rig.poll(after: 2_100 * ms, through: 2_500 * ms, every: 100 * ms)
        var c = rig.pipeline.counters.snapshot
        #expect(rig.state.generation == takenUp && c.decoderRebuilds == held.counters.decoderRebuilds)
        #expect(c.recoveries == held.counters.recoveries && failures.all.isEmpty)
        rig.poll(after: 2_500 * ms, through: 7_900 * ms, every: 100 * ms)                 // nine repeats, 600 ms apart
        c = rig.pipeline.counters.snapshot
        #expect(c.decoderRebuilds == held.counters.decoderRebuilds + 9 && c.recoveryRetries == held.counters.recoveryRetries + 9)
        #expect(rig.recoveries.all.count == held.requests + 10 && rig.state.generation > takenUp)
        #expect(failures.all.isEmpty)
        rig.poll(after: 7_900 * ms, through: 60_000 * ms, every: 100 * ms)
        c = rig.pipeline.counters.snapshot
        let failure = failures.all.first ?? ""
        #expect(failures.all.count == 1 && c.recoveryGiveUps == held.counters.recoveryGiveUps + 1)
        #expect(failure.hasPrefix("the hardware decoder could not be made again for 6 s after the stream was held ("))
        #expect(!failure.contains("nothing tried") && !failure.contains("random-access"))
        #expect(c.decoderRebuilds == held.counters.decoderRebuilds + 9 && rig.recoveries.all.count == held.requests + 10)
    }

    enum Reset: String, CaseIterable, Sendable { case resetStream, parameterSets, configureStream, stripeMap, suspend }

    /// Every reset boundary starts a generation that observes again; nothing of
    /// the old one (its open update, horizon, callbacks) reaches the new one.
    @Test(arguments: Reset.allCases)
    func everyResetReturnsToObserving(_ reset: Reset) {
        let rig = Rig()
        rig.establish()
        rig.send(0, ts: 1400, .more, at: 20 * ms)
        let old = rig.state
        #expect(old.mode == .established && old.open == 1400 && old.protected)
        switch reset {
        case .resetStream:
            rig.pipeline.queue.sync { rig.pipeline.resetStream() }
        case .parameterSets:
            rig.send(0, ts: 1800, .more, at: 25 * ms, sps: Pictures.sps(height: 500), handOver: false)
        case .configureStream:
            rig.pipeline.queue.sync {
                rig.pipeline.configureStream(canvas: (64, 1998), stripeCount: 4,
                                             ssrcToStripe: Dictionary(uniqueKeysWithValues: rig.ssrcs.enumerated().map { ($1, $0) }))
            }
        case .stripeMap:
            rig.pipeline.queue.sync { rig.pipeline.updateStripeMap([0x50: 0, 0x51: 1, 0x52: 2, 0x53: 3]) }
        case .suspend:
            let transport = MediaTransport(pipeline: rig.pipeline, evidence: rig.evidence, tiles: 4)
            rig.pipeline.queue.sync { transport.suspend(); transport.stop() }
        }
        let new = rig.state
        #expect(new.generation > old.generation && new.mode == .observing && new.contradiction == nil)
        #expect(new.open == nil && !new.protected)
        #expect(new.codedStripeHeight == (reset == .parameterSets ? 500 : nil))
        // The old generation's callbacks and its update's horizon are void.
        let before = rig.counters
        rig.decode(at: 26 * ms)
        rig.mailbox.noteFinal(rtpTimestamp: 1400, generation: old.generation)
        rig.mailbox.noteAbandoned(rtpTimestamp: 1400, generation: old.generation)
        rig.poll(after: 26 * ms, through: 1_100 * ms, every: 5 * ms)
        #expect(rig.counters.staleGenerationDrops == before.staleGenerationDrops + 1)
        #expect(rig.counters.discardedIncomplete == before.discardedIncomplete && rig.recoveryRequests == 0)
        #expect(rig.taken(1400).isEmpty)
    }

    /// The coded height of the SPS in effect counts the origins, not the visible
    /// height and not another geometry.
    @Test func theSPSInEffectDefinesTheCodedStripeHeight() {
        let cropped = Rig(codedHeight: 512, cropBottom: 12, canvasHeight: 2000)   // visible 500 rows per stripe
        cropped.establish()
        #expect(cropped.state.codedStripeHeight == 512 && cropped.state.mode == .established)
        let visible = Rig(codedHeight: 512, cropBottom: 12, canvasHeight: 2000, originHeight: 500)
        visible.establish()
        #expect(visible.state.mode == .observing && visible.taken(1000).count == 1)
        let other = Rig(codedHeight: 304, canvasHeight: 1200, originHeight: 512)
        other.establish()
        #expect(other.state.codedStripeHeight == 304 && other.state.mode == .observing)
        let phone = Rig(codedHeight: 304, canvasHeight: 1200)
        phone.establish()
        #expect(phone.state.mode == .established)
    }

    /// A parameter-set change replaces the coded height with the new SPS's
    /// (none when it cannot be parsed); trailers of the old geometry are not valid.
    @Test func aParameterSetChangeReplacesTheCodedHeight() {
        let rig = Rig()
        rig.establish()
        let shorter = Pictures.sps(height: 500)
        for s in 0..<4 { rig.send(s, ts: 1400, s == 3 ? .end : .more, at: (20 + UInt64(s)) * ms, sps: s == 0 ? shorter : nil) }
        #expect(rig.state.codedStripeHeight == 500 && rig.state.mode == .observing)    // origins 0/512/1024/1536
        for s in 0..<4 { rig.send(s, ts: 1800, .origin(s * 500, end: s == 3), at: (40 + UInt64(s)) * ms) }
        #expect(rig.state.mode == .observing)            // the trailers of the old geometry already bar the proof
        let fresh = Rig()
        fresh.establish()
        let next = fresh.state.generation
        for s in 0..<4 { fresh.send(s, ts: 1400, .origin(s * 500, end: s == 3), at: (20 + UInt64(s)) * ms, sps: s == 0 ? shorter : nil) }
        #expect(fresh.state.generation > next && fresh.state.codedStripeHeight == 500 && fresh.state.mode == .established)
        fresh.send(0, ts: 1800, .more, at: 40 * ms, sps: [33 << 1, 1, 0x01], handOver: false)   // an SPS that cannot be parsed
        #expect(fresh.state.codedStripeHeight == nil && fresh.state.mode == .observing)
    }
}
