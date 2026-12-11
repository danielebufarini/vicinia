// Vicinia — Apple HPSS HEVC RTP depacketization and access-unit assembly.
// SPDX-License-Identifier: MIT
//
// Assembly handles the Apple deviations from RFC 7798 in a stripe stream: a
// DONL after the NAL header of single NALs and APs, no DOND in APs, a DONL in
// every FU fragment. A stream of single pictures carries plain RFC 7798
// payloads without any DONL. Both with (SSRC, RTP timestamp) grouping,
// wrap-aware ordering and incomplete-AU rejection. AU-level CMSampleBuffer input, reorder wait only on a sequence
// gap, bounded groups/bytes, typed outputs. The HPSS update trailer is
// classified by a pure type here; MediaPipeline applies it where the SPS in
// effect for the picture is known.

import Foundation

struct RTPPacket {
    let marker: Bool
    let payloadType: UInt8
    let sequence: UInt16
    let timestamp: UInt32
    let ssrc: UInt32
    /// A slice of the packet it was parsed from: it shares those bytes and
    /// keeps their indices.
    let payload: Data

    /// Parses a plaintext RTP packet (RFC 3550): CSRCs, extension and padding.
    init(_ d: Data) throws {
        let b = d.startIndex
        guard d.count >= 12 else { throw BitstreamError.truncated }
        guard d[b] >> 6 == 2 else { throw BitstreamError.invalid("RTP version") }
        let csrc = Int(d[b] & 0x0F)
        var header = 12 + 4 * csrc
        if d[b] & 0x10 != 0 {
            guard d.count >= header + 4 else { throw BitstreamError.truncated }
            let words = Int(d[b + header + 2]) << 8 | Int(d[b + header + 3])
            header += 4 + 4 * words
        }
        var end = d.count
        if d[b] & 0x20 != 0 {
            let pad = Int(d[b + d.count - 1])
            guard pad > 0, pad <= d.count - header else { throw BitstreamError.invalid("RTP padding") }
            end -= pad
        }
        guard header <= end else { throw BitstreamError.truncated }
        marker = d[b + 1] & 0x80 != 0
        payloadType = d[b + 1] & 0x7F
        sequence = UInt16(d[b + 2]) << 8 | UInt16(d[b + 3])
        timestamp = d[b + 4 ..< b + 8].reduce(0) { $0 << 8 | UInt32($1) }
        ssrc = d[b + 8 ..< b + 12].reduce(0) { $0 << 8 | UInt32($1) }
        payload = d[b + header ..< b + end]
    }
}

/// One HEVC picture of one stripe: every NAL unit of one (SSRC, timestamp)
/// group, in RTP order, DONL removed, without start codes. `donl` is nil for
/// a picture of a stream that carries none.
struct AccessUnit: Sendable {
    let stripe: Int
    let ssrc: UInt32
    let rtpTimestamp: UInt32
    let firstSequence: UInt16
    let lastSequence: UInt16
    let donl: UInt16?
    let nalUnits: [Data]
    let completedNanos: UInt64
    /// Arrival of the first packet of this picture (start of arrival → presentation).
    var firstArrivalNanos: UInt64 = 0

    var containsIRAP: Bool { nalUnits.contains { HEVCNAL.isIRAP(HEVCNAL.type($0[$0.startIndex])) } }
    /// A coded picture that is not a random-access point: it needs earlier pictures.
    var isDependentPicture: Bool {
        !containsIRAP && nalUnits.contains { HEVCNAL.isVCL(HEVCNAL.type($0[$0.startIndex])) }
    }
    var byteCount: Int { nalUnits.reduce(0) { $0 + $1.count } }
}

/// The HPSS update trailer. With `EOD:1` in the offer's codec parameters, the
/// RBSP of a stripe picture ends with eight bytes
/// `stop 00 00 originHigh originLow 00 00 flags`: a non-zero stop byte, the
/// stripe's first row in the stack of coded pictures (stripe index × the coded
/// picture height of the SPS in effect) and flags 0x10 (always set), 0x02 (this
/// picture ends its desktop update) and 0x08 (parameter sets precede it in its
/// access unit). The bytes stay in the slice data handed to the decoder; they
/// are only read here. Only a `valid` trailer is ever interpreted, and only its
/// end flag affects finality; the parameter-set flag is informational.
enum UpdateTrailer: Equatable, Sendable {
    enum Invalid: Equatable, Sendable { case framing, flags, foreignOrigin }
    enum Unsupported: Equatable, Sendable { case origin, layout }
    case valid(end: Bool, parameterSets: Bool)
    case missing
    case invalid(Invalid)
    case unsupported(Unsupported)

    var declaresEnd: Bool { if case .valid(end: true, _) = self { true } else { false } }
    var isValid: Bool { if case .valid = self { true } else { false } }

    /// Carried bytes read from the end of a NAL payload. An emulation-prevention
    /// byte follows two zero bytes and resets the zero run, so at most one in three
    /// of them is removed: at least ten RBSP bytes remain, more than the trailer.
    static let carriedTail = 16

    /// The last (up to) eight RBSP bytes of a NAL unit (2-byte header, then the
    /// emulation-prevented payload), reading only the last `carriedTail + 2`
    /// payload bytes. Whether a 0x03 is an emulation-prevention byte depends only
    /// on the zero bytes right before it; any non-zero byte ends a zero run, so the
    /// two bytes before the window give the window the same zero-run state as a
    /// scan from the payload start. Those two bytes can only affect output before
    /// the window's, never the last eight bytes.
    static func rbspTail(_ nal: Data) -> [UInt8] {
        Array(hevcRBSP(nal.dropFirst(2).suffix(carriedTail + 2)).suffix(8))
    }

    /// Classifies the trailer of stripe `k` of `stripeCount` whose picture has the
    /// VCL NAL units `vclNALs`; `codedHeight` is `pic_height_in_luma_samples` of
    /// the SPS in effect (nil: none). Tested in this order: one VCL NAL unit;
    /// `missing` (fewer than eight bytes, T[5] or T[6] non-zero, or no 0x10 flag);
    /// framing (T[1] or T[2] non-zero, or T[0] zero); flags outside 0x1A; the
    /// big-endian origin T[3]T[4], valid only when it is exactly k × codedHeight.
    init(vclNALs: [Data], stripe k: Int, stripeCount n: Int, codedHeight h: Int?) {
        guard vclNALs.count == 1 else { self = .unsupported(.layout); return }
        let t = Self.rbspTail(vclNALs[0])
        guard t.count == 8, t[5] == 0, t[6] == 0, t[7] & 0x10 != 0 else { self = .missing; return }
        guard t[0] != 0, t[1] == 0, t[2] == 0 else { self = .invalid(.framing); return }
        guard t[7] & ~0x1A == 0 else { self = .invalid(.flags); return }
        let origin = Int(t[3]) << 8 | Int(t[4])
        guard let h, h > 0, n > 0, (0..<n).contains(k) else { self = .unsupported(.origin); return }
        let (expected, overflow) = k.multipliedReportingOverflow(by: h)
        if !overflow, origin == expected {
            self = .valid(end: t[7] & 0x02 != 0, parameterSets: t[7] & 0x08 != 0)
        } else if origin % h == 0, origin / h < n {
            self = .invalid(.foreignOrigin)          // the origin of another stripe of this geometry
        } else {
            self = .unsupported(.origin)
        }
    }
}

enum AssemblerOutput {
    case accessUnit(AccessUnit)
    /// A compressed AU was irreversibly lost or malformed; the decoder must
    /// realign at the next random-access point (requested with a FIR).
    case lost(ssrc: UInt32, rtpTimestamp: UInt32, reason: String)
}

/// Not thread-safe: owned by the single serial media context.
final class HEVCAssembler {
    struct Limits {
        var maxPacketsPerAU = 4096
        var maxBytesPerAU = 8 << 20
        var maxPendingAUs = 64
        var gapWaitNanos: UInt64 = 20_000_000      // reorder wait only on a gap
        /// Timeout (0.2 s) after which an incomplete group whose RTP marker never
        /// arrives is abandoned ("RTP marker timeout").
        var markerTimeoutNanos: UInt64 = 200_000_000
    }

    private struct Key: Hashable { let ssrc: UInt32; let timestamp: UInt32 }
    private struct Group {
        var packets: [(seq: UInt16, marker: Bool, payload: Data)] = []
        var bytes = 0
        var firstArrival: UInt64
        var markerArrival: UInt64?
        /// Every packet so far directly followed its predecessor: `packets` is
        /// already in sequence order, without a gap.
        var inOrder = true

        /// False for a sequence number the group already holds. A packet that
        /// continues an in-order group cannot be one: a group is bounded far
        /// below the sequence space.
        mutating func add(_ p: RTPPacket, now: UInt64) -> Bool {
            if let last = packets.last, !(inOrder && p.sequence == last.seq &+ 1) {
                guard !packets.contains(where: { $0.seq == p.sequence }) else { return false }
                inOrder = false
            }
            packets.append((p.sequence, p.marker, p.payload))
            bytes += p.payload.count
            if p.marker, markerArrival == nil { markerArrival = now }
            return true
        }
    }

    let limits: Limits
    let payloadType: UInt8
    /// Whether the payloads carry a DONL (a stripe stream) or are plain RFC 7798.
    let decodingOrderNumbers: Bool
    /// Only while acquiring the first single-picture desktop. A large
    /// random-access picture can be overtaken by the next small picture.
    var acquiringFirstPicture = false
    private var gapWait: UInt64 { acquiringFirstPicture ? 100_000_000 : limits.gapWaitNanos }
    private let stripeForSSRC: @Sendable (UInt32) -> Int?
    private var groups: [Key: Group] = [:]
    private var order: [Key] = []
    private var lastMarker: [UInt32: UInt16] = [:]
    private var flushed: Set<Key> = []
    private var flushedOrder: [Key] = []
    private(set) var counters = Counters()

    struct Counters: Sendable {
        var packets = 0, foreignPayloadType = 0, unknownSSRC = 0, malformed = 0
        var duplicates = 0, accessUnits = 0, lost = 0, late = 0
    }

    init(payloadType: UInt8 = 100, limits: Limits = Limits(), decodingOrderNumbers: Bool = true,
         stripeForSSRC: @escaping @Sendable (UInt32) -> Int?) {
        self.payloadType = payloadType
        self.limits = limits
        self.decodingOrderNumbers = decodingOrderNumbers
        self.stripeForSSRC = stripeForSSRC
    }

    func ingest(_ packetBytes: Data, arrivalNanos now: UInt64) -> [AssemblerOutput] {
        guard let p = try? RTPPacket(packetBytes) else {
            counters.packets += 1
            counters.malformed += 1
            return []
        }
        return ingest(p, arrivalNanos: now)
    }

    /// A packet that is already parsed (the live path parses each datagram once).
    func ingest(_ p: RTPPacket, arrivalNanos now: UInt64) -> [AssemblerOutput] {
        counters.packets += 1
        guard p.payloadType == payloadType else { counters.foreignPayloadType += 1; return [] }
        guard stripeForSSRC(p.ssrc) != nil else { counters.unknownSSRC += 1; return [] }
        let key = Key(ssrc: p.ssrc, timestamp: p.timestamp)
        if flushed.contains(key) { counters.late += 1; return [] }
        var out: [AssemblerOutput] = []
        if groups[key] == nil {
            if groups.count >= limits.maxPendingAUs, let oldest = order.first {
                out.append(drop(oldest, reason: "pending AU limit"))
            }
            groups[key] = Group(firstArrival: now)
            if acquiringFirstPicture, let i = order.firstIndex(where: { Self.timestampNewer($0.timestamp, than: key.timestamp) }) {
                order.insert(key, at: i)
            } else {
                order.append(key)
            }
        }
        // In place: a group copied out of the dictionary would copy its whole
        // packet array on the append.
        if !groups[key]!.add(p, now: now) { counters.duplicates += 1 }
        if let g = groups[key], g.packets.count > limits.maxPacketsPerAU || g.bytes > limits.maxBytesPerAU {
            out.append(drop(key, reason: "AU exceeds bounds"))
            return out
        }
        out += flushReady(now: now)
        return out
    }

    /// Drives the gap and marker timeouts when no packets arrive (live use).
    func poll(now: UInt64) -> [AssemblerOutput] { flushReady(now: now) }

    /// True while some stripe picture with this RTP timestamp is still being received.
    func isAssembling(timestamp: UInt32) -> Bool { order.contains { $0.timestamp == timestamp } }

    /// The earliest time at which `poll` drops (or completes) a waiting group;
    /// nil when no group is waiting.
    var nextDeadline: UInt64? {
        var earliest: UInt64?
        for key in order {
            guard let g = groups[key] else { continue }
            var deadline: UInt64
            if let marker = g.markerArrival {
                deadline = marker &+ gapWait
            } else {
                deadline = g.firstArrival &+ limits.markerTimeoutNanos
                if newerCompleted(than: key) { deadline = min(deadline, g.firstArrival &+ gapWait) }
            }
            if acquiringFirstPicture { return deadline }     // only the head can advance the sequence anchor
            earliest = min(earliest ?? deadline, deadline)
        }
        return earliest
    }

    func reset() {
        groups.removeAll(); order.removeAll(); lastMarker.removeAll()
        flushed.removeAll(); flushedOrder.removeAll()
    }

    // MARK: -

    private func flushReady(now: UInt64) -> [AssemblerOutput] {
        var out: [AssemblerOutput] = []
        var i = 0
        while i < order.count {
            // Until the first usable picture, the single source retires in
            // timestamp order. Completion and loss both restart at the head.
            if acquiringFirstPicture && i > 0 { break }
            let key = order[i]
            guard let g = groups[key] else { order.remove(at: i); continue }
            let waited = now &- (g.markerArrival ?? g.firstArrival) >= gapWait
            let expired = g.markerArrival == nil && now &- g.firstArrival >= limits.markerTimeoutNanos
            // Without its marker a group cannot complete, and before a wait has
            // run out it cannot be dropped: its packets need no examination.
            guard g.markerArrival != nil || waited || expired else { i += 1; continue }
            let sorted = g.inOrder ? g.packets : Self.sortedBySequence(g.packets)
            let gapFree = g.inOrder || zip(sorted, sorted.dropFirst()).allSatisfy { $1.seq &- $0.seq == 1 }
            let anchored = lastMarker[key.ssrc].map { sorted.first!.seq == $0 &+ 1 } ?? true
            let markerLast = sorted.last?.marker == true
            // The first packet must begin a NAL (not an FU continuation);
            // otherwise the AU's start is still missing (e.g. reordered).
            let first = sorted.first!.payload
            let startsNAL = first.count >= 3 && (HEVCNAL.type(first[first.startIndex]) != HEVCNAL.fragmentation
                || first[first.startIndex + 2] & 0x80 != 0)
            if g.markerArrival != nil, gapFree, markerLast, anchored, startsNAL {
                out.append(complete(key, sorted, firstArrival: g.firstArrival, now: now))
                i = 0                       // a completed AU may unblock earlier logic
                continue
            }
            // A drop moves the sequence anchor of its source, which may complete
            // a group listed earlier: like a completion, it restarts the scan.
            if waited && (g.markerArrival != nil || newerCompleted(than: key)) {
                if let m = sorted.last(where: { $0.marker }) { lastMarker[key.ssrc] = m.seq }
                out.append(drop(key, reason: gapFree ? "AU start missing" : "sequence gap"))
                i = 0
                continue
            }
            if expired {
                lastMarker[key.ssrc] = nil          // hole of unknown extent: next AU self-anchors
                out.append(drop(key, reason: "RTP marker timeout"))
                i = 0
                continue
            }
            i += 1
        }
        return out
    }

    /// A newer picture of the same source already has its marker.
    private func newerCompleted(than key: Key) -> Bool {
        order.contains { other in
            other.ssrc == key.ssrc && other != key && groups[other]?.markerArrival != nil
                && Self.timestampNewer(other.timestamp, than: key.timestamp)
        }
    }

    private func complete(_ key: Key, _ sorted: [(seq: UInt16, marker: Bool, payload: Data)],
                          firstArrival: UInt64, now: UInt64) -> AssemblerOutput {
        remove(key)
        lastMarker[key.ssrc] = sorted.last!.seq
        guard let (nals, donl) = Self.reassemble(sorted.map(\.payload), decodingOrderNumbers: decodingOrderNumbers),
              !nals.isEmpty else {
            counters.lost += 1
            return .lost(ssrc: key.ssrc, rtpTimestamp: key.timestamp, reason: "malformed payload")
        }
        counters.accessUnits += 1
        return .accessUnit(AccessUnit(
            stripe: stripeForSSRC(key.ssrc)!, ssrc: key.ssrc, rtpTimestamp: key.timestamp,
            firstSequence: sorted.first!.seq, lastSequence: sorted.last!.seq, donl: donl,
            nalUnits: nals, completedNanos: now, firstArrivalNanos: firstArrival))
    }

    private func drop(_ key: Key, reason: String) -> AssemblerOutput {
        remove(key)
        counters.lost += 1
        return .lost(ssrc: key.ssrc, rtpTimestamp: key.timestamp, reason: reason)
    }

    private func remove(_ key: Key) {
        groups[key] = nil
        order.removeAll { $0 == key }
        flushed.insert(key)
        flushedOrder.append(key)
        if flushedOrder.count > 1024 { flushed.remove(flushedOrder.removeFirst()) }
    }

    /// Sequence order with 65535→0 wrap: start after the largest circular gap.
    static func sortedBySequence(_ p: [(seq: UInt16, marker: Bool, payload: Data)])
        -> [(seq: UInt16, marker: Bool, payload: Data)] {
        let s = p.sorted { $0.seq < $1.seq }
        guard s.count > 1, s.last!.seq &- s.first!.seq > 0x8000 else { return s }
        var best = 0, bestGap: UInt16 = 0
        for i in s.indices {
            let gap = s[(i + 1) % s.count].seq &- s[i].seq
            if gap > bestGap { bestGap = gap; best = i }
        }
        let start = (best + 1) % s.count
        return Array(s[start...] + s[..<start])
    }

    static func timestampNewer(_ a: UInt32, than b: UInt32) -> Bool {
        a != b && (a &- b) < 0x8000_0000
    }

    /// HPSS HEVC payloads → NAL units. With `decodingOrderNumbers` each layout
    /// carries a two-byte DONL (the first one is returned); without, the
    /// payloads are plain RFC 7798 and no DONL is returned. Returns nil on any
    /// malformed or incomplete structure (no truncated NAL is ever produced).
    static func reassemble(_ payloads: [Data], decodingOrderNumbers: Bool = true) -> ([Data], UInt16?)? {
        let don = decodingOrderNumbers ? 2 : 0
        var out: [Data] = []
        var donl: UInt16?
        var fu: Data?
        func number(_ pay: Data, at offset: Int) {
            guard decodingOrderNumbers, donl == nil else { return }
            donl = UInt16(pay[pay.startIndex + offset]) << 8 | UInt16(pay[pay.startIndex + offset + 1])
        }
        for (index, pay) in payloads.enumerated() {
            let b = pay.startIndex
            guard pay.count >= 2 else { return nil }
            let type = HEVCNAL.type(pay[b])
            switch type {
            case HEVCNAL.aggregation:           // hdr(2) [DONL(2)] [size(2) nal]...
                guard fu == nil, pay.count >= 2 + don else { return nil }
                number(pay, at: 2)
                var pos = 2 + don
                while pos < pay.count {
                    guard pos + 2 <= pay.count else { return nil }
                    let size = Int(pay[b + pos]) << 8 | Int(pay[b + pos + 1])
                    pos += 2
                    guard size >= 2, pos + size <= pay.count else { return nil }
                    out.append(pay.subdata(in: b + pos ..< b + pos + size))
                    pos += size
                }
            case HEVCNAL.fragmentation:         // hdr(2) FU(1) [DONL(2)] data
                guard pay.count > 3 + don else { return nil }
                let fuHeader = pay[b + 2]
                let start = fuHeader & 0x80 != 0, end = fuHeader & 0x40 != 0
                number(pay, at: 3)
                if start {
                    guard fu == nil else { return nil }
                    // One allocation for the whole NAL unit: its fragments run to
                    // the first one that carries the end bit.
                    var size = 2
                    for fragment in payloads[index...] {
                        size += max(fragment.count - 3 - don, 0)
                        if fragment.count > 2, fragment[fragment.startIndex + 2] & 0x40 != 0 { break }
                    }
                    var nal = Data(capacity: size)
                    nal.append(contentsOf: [(pay[b] & 0x81) | ((fuHeader & 0x3F) << 1), pay[b + 1]])
                    nal.append(pay[(b + 3 + don)...])
                    fu = nal
                } else {
                    guard fu != nil else { return nil }
                    fu!.append(pay[(b + 3 + don)...])
                }
                if end {
                    out.append(fu!)
                    fu = nil
                }
            default:                            // single NAL: hdr(2) [DONL(2)] body
                guard fu == nil, pay.count > 2 + don else { return nil }
                number(pay, at: 2)
                var nal = Data(capacity: pay.count - don)
                nal.append(pay[b ..< b + 2])
                nal.append(pay[(b + 2 + don)...])
                out.append(nal)
            }
        }
        return fu == nil ? (out, donl) : nil
    }
}

/// Global decode order of the stripe group (one shared decoder and DPB).
///
/// Observed on real HPSS sessions: the DONL is
/// one 16-bit counter across the stripe SSRCs, +1 per picture in (RTP
/// timestamp, stripe) order; stripes absent from a partial update take no
/// number. VideoToolbox requires `(timestamp, tile)` decode order; feeding in
/// arrival order breaks that invariant whenever one stripe's AU waits for a
/// reordered packet while a later stripe's AU completes. This buffer releases
/// complete AUs strictly by DONL: early AUs are held (bounded), a missing
/// number is awaited at most `gapWaitNanos` and then reported as a gap (loss).
/// Release (re)starts only at an IRAP; AUs before it are dropped, never decoded.
/// Not thread-safe: owned by the serial media context.
struct DecodeOrderBuffer {
    enum Event {
        case decode(AccessUnit)
        case skip(AccessUnit, reason: String)
        case gap(expectedDONL: UInt16)
    }

    var gapWaitNanos: UInt64 = 20_000_000
    var maxHeld = 64
    /// Beyond this distance a DONL is a stream discontinuity, not a reorder.
    static let discontinuity: UInt16 = 1024
    private(set) var next: UInt16?                 // nil: not anchored (start, after a loss)
    private var held: [UInt16: AccessUnit] = [:]
    private var blockedSince: UInt64?

    var heldCount: Int { held.count }
    func holds(timestamp: UInt32) -> Bool { held.values.contains { $0.rtpTimestamp == timestamp } }
    /// When `poll` gives up the wait for a missing DONL; nil when none is awaited.
    var nextDeadline: UInt64? { next == nil ? nil : blockedSince.map { $0 &+ gapWaitNanos } }

    mutating func reset() {
        next = nil
        held = [:]
        blockedSince = nil
    }

    mutating func push(_ au: AccessUnit, now: UInt64) -> [Event] {
        guard let d = au.donl else { return [.decode(au)] }     // a profile without DONL keeps arrival order
        guard held[d] == nil else { return [.skip(au, reason: "duplicate DONL")] }
        guard let n = next else {
            if au.containsIRAP { return anchor(at: au, now: now) }
            held[d] = au
            return trimUnanchored()
        }
        let ahead = d &- n
        if ahead == 0 { return release(au, now: now) }
        if ahead <= Self.discontinuity {                        // earlier pictures still missing: hold
            held[d] = au
            if blockedSince == nil { blockedSince = now }
            return held.count > maxHeld ? declareGap(now: now) : []
        }
        if ahead >= 0 &- Self.discontinuity {                   // its turn has passed (given up as lost)
            return [.skip(au, reason: "late (decode order passed)")]
        }
        return declareGap(now: now) + push(au, now: now)       // far jump: continuity lost
    }

    /// Expires a head-of-line wait for a missing DONL.
    mutating func poll(now: UInt64) -> [Event] {
        guard next != nil, let since = blockedSince, now &- since >= gapWaitNanos else { return [] }
        return declareGap(now: now)
    }

    /// Loss reported elsewhere (assembler, decoder): drop the anchor and restart
    /// at the first held IRAP, if any.
    mutating func realign(now: UInt64) -> [Event] {
        next = nil
        blockedSince = nil
        let sorted = orderedHeld()
        guard let irap = sorted.first(where: { $0.containsIRAP }) else { return [] }
        return anchor(at: irap, now: now)
    }

    // MARK: -

    private mutating func declareGap(now: UInt64) -> [Event] {
        guard let n = next else { return [] }
        return [.gap(expectedDONL: n)] + realign(now: now)
    }

    private mutating func anchor(at au: AccessUnit, now: UInt64) -> [Event] {
        let d = au.donl!
        held[d] = nil
        var out: [Event] = []
        for h in orderedHeld() where Int16(bitPattern: h.donl! &- d) < 0 || h.donl! &- d > Self.discontinuity {
            held[h.donl!] = nil
            out.append(.skip(h, reason: "before random access"))   // or another stream segment
        }
        return out + release(au, now: now)
    }

    private mutating func release(_ au: AccessUnit, now: UInt64) -> [Event] {
        var out: [Event] = [.decode(au)]
        var n = au.donl! &+ 1
        while let h = held.removeValue(forKey: n) {
            out.append(.decode(h))
            n &+= 1
        }
        next = n
        blockedSince = held.isEmpty ? nil : now
        return out
    }

    /// Unanchored: keep at most `maxHeld` AUs waiting for an IRAP.
    private mutating func trimUnanchored() -> [Event] {
        var out: [Event] = []
        for h in orderedHeld().prefix(max(0, held.count - maxHeld)) {
            held[h.donl!] = nil
            out.append(.skip(h, reason: "before random access"))
        }
        return out
    }

    /// Held AUs in circular DONL order (the held span is far below 2^15).
    private func orderedHeld() -> [AccessUnit] {
        guard let pivot = held.keys.first else { return [] }
        return held.values.sorted { Int16(bitPattern: $0.donl! &- pivot) < Int16(bitPattern: $1.donl! &- pivot) }
    }
}
