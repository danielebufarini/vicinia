// Vicinia tests — HEVC RTP assembly, control parsing and the media offer.
// SPDX-License-Identifier: MIT

import CoreMedia
import CoreVideo
import Foundation
import Network
import Synchronization
import Testing
@testable import Vicinia

@Suite("HEVC assembler")
struct AssemblerTests {
    private func packet(seq: UInt16, ts: UInt32 = 90_000, ssrc: UInt32 = 0x10, marker: Bool, payload: [UInt8]) -> Data {
        var w = ByteWriter()
        w.u8(0x80); w.u8((marker ? 0x80 : 0) | 100); w.u16(seq); w.u32(ts); w.u32(ssrc); w.append(payload)
        return Data(w.bytes)
    }
    private let slice: [UInt8] = [0x02, 0x01] + (0..<40).map { UInt8($0) }       // TRAIL_R NAL

    /// FU start/end with a DONL in every fragment (Apple variant).
    private func fragments(_ nal: [UInt8]) -> ([UInt8], [UInt8]) {
        let fuHeader = HEVCNAL.type(nal[0])
        let first: [UInt8] = [0x62, 0x01, 0x80 | fuHeader, 0x00, 0x07] + nal[2..<20]
        let last: [UInt8] = [0x62, 0x01, 0x40 | fuHeader, 0x00, 0x07] + nal[20...]
        return (first, last)
    }

    private func assembler() -> HEVCAssembler { HEVCAssembler(stripeForSSRC: { $0 == 0x10 ? 0 : nil }) }

    @Test func reassemblesFragmentsInAnyOrder() throws {
        let a = assembler()
        let (f1, f2) = fragments(slice)
        #expect(a.ingest(packet(seq: 2, marker: true, payload: f2), arrivalNanos: 1).isEmpty)
        let out = a.ingest(packet(seq: 1, marker: false, payload: f1), arrivalNanos: 2)
        guard case .accessUnit(let au)? = out.first else { Issue.record("no AU"); return }
        #expect(au.nalUnits.map { [UInt8]($0) } == [slice] && au.donl == 7)
    }

    @Test func aggregationPacketAndWrap() {
        let a = assembler()
        let vps: [UInt8] = [0x40, 0x01, 1, 2, 3], sps: [UInt8] = [0x42, 0x01, 4, 5]
        var ap: [UInt8] = [0x60, 0x01, 0x00, 0x01]
        for n in [vps, sps] { ap += [0, UInt8(n.count)] + n }
        let (f1, f2) = fragments(slice)
        _ = a.ingest(packet(seq: 65_535, marker: false, payload: ap), arrivalNanos: 1)
        _ = a.ingest(packet(seq: 0, marker: false, payload: f1), arrivalNanos: 2)
        let out = a.ingest(packet(seq: 1, marker: true, payload: f2), arrivalNanos: 3)
        guard case .accessUnit(let au)? = out.first else { Issue.record("no AU"); return }
        #expect(au.nalUnits.map { [UInt8]($0) } == [vps, sps, slice])
    }

    @Test func duplicatesAreIgnored() {
        let a = assembler()
        let (f1, f2) = fragments(slice)
        _ = a.ingest(packet(seq: 1, marker: false, payload: f1), arrivalNanos: 1)
        _ = a.ingest(packet(seq: 1, marker: false, payload: f1), arrivalNanos: 2)
        let out = a.ingest(packet(seq: 2, marker: true, payload: f2), arrivalNanos: 3)
        #expect(out.count == 1)
        #expect(a.counters.duplicates == 1)
    }

    @Test func gapIsReportedAsLossAfterWait() {
        let a = assembler()
        let (f1, f2) = fragments(slice)
        _ = a.ingest(packet(seq: 1, marker: false, payload: f1), arrivalNanos: 0)
        _ = a.ingest(packet(seq: 3, marker: true, payload: f2), arrivalNanos: 1_000_000)
        #expect(a.poll(now: 10_000_000).isEmpty)                 // within the 20 ms gap wait
        guard case .lost(_, _, let reason)? = a.poll(now: 30_000_000).first else { Issue.record("no loss"); return }
        #expect(reason == "sequence gap")
    }

    /// A group whose marker never arrives expires after the 200 ms marker timeout; the next AU
    /// on that SSRC is not dropped for the unknown extent of the hole.
    @Test func markerlessGroupExpiresAndNextAUSelfAnchors() {
        let a = assembler()
        let (f1, _) = fragments(slice)
        let anchor = a.ingest(packet(seq: 5, ts: 0, marker: true, payload: [0x02, 0x01, 0x00, 0x07] + slice[2...]),
                              arrivalNanos: 0)
        guard case .accessUnit? = anchor.first else { Issue.record("no first AU"); return }
        _ = a.ingest(packet(seq: 10, ts: 1, marker: false, payload: f1), arrivalNanos: 0)   // 6–9 and its marker lost
        #expect(a.poll(now: 150_000_000).isEmpty)
        guard case .lost(_, 1, let reason)? = a.poll(now: 210_000_000).first else { Issue.record("no expiry"); return }
        #expect(reason == "RTP marker timeout")
        let out = a.ingest(packet(seq: 40, ts: 2, marker: true, payload: [0x28, 0x01, 0x00, 0x09] + slice[2...]),
                           arrivalNanos: 220_000_000)
        guard case .accessUnit(let au)? = out.first else { Issue.record("next AU dropped"); return }
        #expect(au.containsIRAP && au.donl == 9)
    }

    @Test func truncatedFragmentIsNeverEmitted() {
        #expect(HEVCAssembler.reassemble([Data([0x62, 0x01, 0x81, 0, 1, 9, 9])]) == nil)   // start without end
    }

    /// A NAL unit in `count` fragments (start, continuations, end), DONL in each.
    private func fragments(_ nal: [UInt8], count: Int) -> [[UInt8]] {
        let body = Array(nal[2...]), size = (body.count + count - 1) / count
        return (0..<count).map { i in
            let chunk = body[(i * size) ..< min(body.count, (i + 1) * size)]
            return [0x62, 0x01, (i == 0 ? 0x80 : 0) | (i == count - 1 ? 0x40 : 0) | HEVCNAL.type(nal[0]), 0x00, 0x07] + chunk
        }
    }

    /// A packet parsed by the caller, also out of a larger buffer, is assembled
    /// as its bytes are, and counted the same.
    @Test func parsedPacketsAreAssembledLikeTheirBytes() throws {
        let (f1, f2) = fragments(slice)
        let fromBytes = assembler(), fromParsed = assembler()
        var units: [[[UInt8]]] = []
        for (a, parsed) in [(fromBytes, false), (fromParsed, true)] {
            var out: [AssemblerOutput] = []
            for (seq, marker, payload) in [(UInt16(1), false, f1), (2, true, f2)] {
                let bytes = packet(seq: seq, marker: marker, payload: payload)
                if parsed {
                    let framed = Data([0xEE, 0xEE, 0xEE]) + bytes
                    let p = try RTPPacket(framed.dropFirst(3))
                    #expect([UInt8](p.payload) == payload && p.sequence == seq && p.marker == marker)
                    out += a.ingest(p, arrivalNanos: UInt64(seq))
                } else {
                    out += a.ingest(bytes, arrivalNanos: UInt64(seq))
                }
            }
            guard case .accessUnit(let au)? = out.first, out.count == 1 else { Issue.record("no AU"); return }
            #expect(au.nalUnits.allSatisfy { $0.startIndex == 0 })
            units.append(au.nalUnits.map { [UInt8]($0) })
        }
        #expect(units == [[slice], [slice]])
        #expect(fromBytes.counters.packets == 2 && fromParsed.counters.packets == 2)
        _ = fromBytes.ingest(Data([0x80, 100]), arrivalNanos: 9)
        #expect(fromBytes.counters.packets == 3 && fromBytes.counters.malformed == 1)
    }

    /// A long picture gives the same NAL unit whether its fragments arrive in
    /// order, reversed or interleaved, also across the 65535→0 sequence wrap.
    @Test(arguments: [UInt16(100), 65_520])
    func aFragmentedPictureIsTheSameInAnyArrivalOrder(first: UInt16) {
        let nal: [UInt8] = [0x02, 0x01] + (0..<3_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        let parts = fragments(nal, count: 30)
        let inOrder = Array(parts.indices)
        let interleaved = inOrder.filter { $0 % 2 == 1 } + inOrder.filter { $0 % 2 == 0 }
        for arrival in [inOrder, Array(inOrder.reversed()), interleaved] {
            let a = assembler()
            var out: [AssemblerOutput] = []
            for (n, i) in arrival.enumerated() {
                out += a.ingest(packet(seq: first &+ UInt16(i), marker: i == parts.count - 1, payload: parts[i]),
                                arrivalNanos: UInt64(n))
            }
            guard case .accessUnit(let au)? = out.first, out.count == 1 else { Issue.record("no AU for \(arrival.prefix(3))"); continue }
            #expect(au.nalUnits.map { [UInt8]($0) } == [nal])
            #expect(au.firstSequence == first && au.lastSequence == first &+ UInt16(parts.count - 1))
        }
    }

    /// A repeated packet is ignored wherever it falls, and an in-order picture stays whole.
    @Test func repeatsOfInOrderPacketsAreIgnored() {
        let a = assembler()
        let parts = fragments(slice, count: 3)
        _ = a.ingest(packet(seq: 1, marker: false, payload: parts[0]), arrivalNanos: 1)
        _ = a.ingest(packet(seq: 2, marker: false, payload: parts[1]), arrivalNanos: 2)
        _ = a.ingest(packet(seq: 2, marker: false, payload: parts[1]), arrivalNanos: 3)     // the newest again
        _ = a.ingest(packet(seq: 1, marker: false, payload: parts[0]), arrivalNanos: 4)     // an older one again
        let out = a.ingest(packet(seq: 3, marker: true, payload: parts[2]), arrivalNanos: 5)
        guard case .accessUnit(let au)? = out.first, out.count == 1 else { Issue.record("no AU"); return }
        #expect(au.nalUnits.map { [UInt8]($0) } == [slice] && a.counters.duplicates == 2)
    }

    /// The deadline is the moment `poll` acts: nothing happens just before it,
    /// the group is resolved at it, and nothing stays due afterwards.
    @Test func theDeadlineIsTheMomentPollActs() {
        let a = assembler()
        let ms: UInt64 = 1_000_000
        let (f1, f2) = fragments(slice)
        #expect(a.nextDeadline == nil)
        // No marker yet: only the marker timeout can end the group.
        _ = a.ingest(packet(seq: 1, ts: 1, marker: false, payload: f1), arrivalNanos: 10 * ms)
        #expect(a.nextDeadline == 10 * ms + a.limits.markerTimeoutNanos)
        // Its marker arrived behind a gap: the gap wait runs from the marker.
        _ = a.ingest(packet(seq: 3, ts: 1, marker: true, payload: f2), arrivalNanos: 12 * ms)
        #expect(a.nextDeadline == 12 * ms + a.limits.gapWaitNanos)
        #expect(a.poll(now: 12 * ms + a.limits.gapWaitNanos - 1).isEmpty)
        #expect(a.poll(now: 12 * ms + a.limits.gapWaitNanos).count == 1)
        #expect(a.nextDeadline == nil)
        // A markerless group behind a newer picture that has its marker waits one gap wait.
        _ = a.ingest(packet(seq: 10, ts: 2, marker: false, payload: f1), arrivalNanos: 100 * ms)
        #expect(a.nextDeadline == 100 * ms + a.limits.markerTimeoutNanos)
        _ = a.ingest(packet(seq: 13, ts: 3, marker: true, payload: f2), arrivalNanos: 101 * ms)
        #expect(a.nextDeadline == 100 * ms + a.limits.gapWaitNanos)
        var polls = 0
        while let deadline = a.nextDeadline, polls < 8 {
            #expect(!a.poll(now: deadline).isEmpty)                             // every deadline resolves something
            #expect(a.nextDeadline.map { $0 > deadline } ?? true)
            polls += 1
        }
        #expect(polls == 2 && a.counters.lost == 3)
    }

    /// A picture that is whole but follows a hole cannot complete until the
    /// hole is given up. When the picture is listed before the group that is
    /// dropped, the same pass still completes it.
    @Test func aDropThatMovesTheAnchorCompletesAPictureListedEarlier() {
        let a = assembler()
        let ms: UInt64 = 1_000_000
        let (f1, f2) = fragments(slice)
        func single(_ donl: UInt8) -> [UInt8] { [0x02, 0x01, 0x00, donl] + slice[2...] }
        guard case .accessUnit? = a.ingest(packet(seq: 2, ts: 0, marker: true, payload: single(1)), arrivalNanos: 0).first
        else { Issue.record("no first AU"); return }
        _ = a.ingest(packet(seq: 6, ts: 2000, marker: false, payload: f1), arrivalNanos: 0)     // the later picture starts first
        _ = a.ingest(packet(seq: 3, ts: 1000, marker: false, payload: f1), arrivalNanos: 1 * ms)
        _ = a.ingest(packet(seq: 5, ts: 1000, marker: true, payload: f2), arrivalNanos: 2 * ms) // 4 never arrives
        #expect(a.ingest(packet(seq: 7, ts: 2000, marker: true, payload: f2), arrivalNanos: 10 * ms).isEmpty)
        let out = a.poll(now: 22 * ms)
        guard out.count == 2, case .lost(_, 1000, "sequence gap") = out[0], case .accessUnit(let au) = out[1]
        else { Issue.record("expected the loss and then the later picture, got \(out.count) outputs"); return }
        #expect(au.rtpTimestamp == 2000 && au.nalUnits.map { [UInt8]($0) } == [slice])
        #expect(a.nextDeadline == nil)
    }
}

@Suite("HEVC decoder input")
struct DecoderInputTests {
    /// The sample handed to the decoder: every NAL unit after its 4-byte
    /// big-endian length, also when a unit is part of a larger buffer.
    @Test func aSampleCarriesEveryNALUnitAfterItsLength() throws {
        let long = [UInt8](repeating: 0x5A, count: 70_000)
        let framed = Data([9, 9, 0x02, 0x01, 0xAA, 0xBB, 0xCC, 9])
        let nals = [Data([0x26, 0x01, 1, 2, 3]), framed[2..<7], Data(long)]
        let length = nals.reduce(0) { $0 + 4 + $1.count }
        let (block, status) = HEVCDecoder.sampleData(nals, length: length)
        #expect(status == noErr)
        let data = try #require(block)
        #expect(CMBlockBufferGetDataLength(data) == length)
        var bytes = [UInt8](repeating: 0xFF, count: length)
        #expect(CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: length, destination: &bytes) == noErr)
        #expect(bytes == [0, 0, 0, 5, 0x26, 0x01, 1, 2, 3] + [0, 0, 0, 5, 0x02, 0x01, 0xAA, 0xBB, 0xCC]
            + [0x00, 0x01, 0x11, 0x70] + long)
    }
}

@Suite("Control parsing")
struct ControlParsingTests {
    private func fbu(_ rects: [(Int32, [UInt8])]) -> [UInt8] {
        var w = ByteWriter()
        w.u8(0); w.u8(0); w.u16(UInt16(rects.count))
        for (enc, body) in rects { w.zeros(8); w.i32(enc); w.append(body) }
        return w.bytes
    }

    @Test func parsesMediaLayoutAndCursorRects() throws {
        var msg1 = [UInt8](repeating: 0, count: 24)
        msg1[1] = 1; msg1[8] = 0x17; msg1[9] = 0x0C; msg1[14] = 0x17; msg1[15] = 0x0D
        var layout = [UInt8](repeating: 0, count: 20)
        layout.putU16(1164, at: 2); layout.putU16(600, at: 4); layout.putU16(2328, at: 6); layout.putU16(1200, at: 8)
        let cursor: [UInt8] = [0, 0, 0, 1, 0, 0, 0, 3, 9, 9, 9]
        let b = fbu([(1010, [0, 24] + msg1), (1105, [0, 20] + layout), (1104, cursor)])
        guard case .complete(.framebufferUpdate(let rects), let n) = try ServerMessageParser.parse(b)
        else { Issue.record("not parsed"); return }
        #expect(n == b.count && rects.count == 3)
        #expect(MediaStreamMessage(rects[0].body)?.ports?.video == 5901)
        #expect(DisplayLayout(rects[1].body) == DisplayLayout(layout))
        #expect(DisplayLayout(layout)?.backingWidth == 2328)
    }

    @Test func truncatedUpdateNeedsMore() throws {
        let b = fbu([(1010, [0, 50, 1, 2])])
        guard case .needMore = try ServerMessageParser.parse(b) else { Issue.record("expected needMore"); return }
    }

    /// No record boundary is trusted as a message boundary: an encoding without
    /// a known length is an explicit failure, never a silent skip.
    @Test func undelimitableEncodingFailsExplicitly() {
        let b = fbu([(1109, [0, 1, 7]), (4242, [1, 2, 3, 4])])
        #expect(throws: WireError.invalid("undelimitable framebuffer encoding 4242")) { _ = try ServerMessageParser.parse(b) }
        let announcedWithoutGrammar = fbu([(1100, [0, 0])])
        #expect(throws: WireError.invalid("undelimitable framebuffer encoding 1100")) {
            _ = try ServerMessageParser.parse(announcedWithoutGrammar)
        }
    }

    @Test func unknownMessageTypeFailsExplicitly() {
        #expect(throws: WireError.invalid("undelimitable server message type 0x7e")) {
            _ = try ServerMessageParser.parse([0x7E, 0, 0, 4, 1, 2, 3, 4])
        }
    }

    /// A message split across records completes by its own grammar and leaves
    /// the following message (in the same record) to the next parse.
    @Test func messageAcrossRecordsIsDelimitedByItsGrammar() throws {
        var msg1 = [UInt8](repeating: 0, count: 24)
        msg1[1] = 1
        let update = fbu([(1010, [0, 24] + msg1)])
        let heartbeat: [UInt8] = [0x14, 0, 0, 4, 0, 1, 0, 4]
        guard case .needMore = try ServerMessageParser.parse(Array(update.prefix(20))) else { Issue.record("expected needMore"); return }
        let joined = update + heartbeat
        guard case .complete(.framebufferUpdate(let rects), let n) = try ServerMessageParser.parse(joined)
        else { Issue.record("not parsed"); return }
        #expect(rects.count == 1 && n == update.count)
        guard case .complete(.miscStatus(4, _), 8) = try ServerMessageParser.parse(Array(joined[n...]))
        else { Issue.record("following message lost"); return }
    }

    @Test func invalidNegotiatedPortIsAControlledError() throws {
        #expect(throws: SessionFailure.self) { _ = try MediaTransport.endpointPort(0, "video") }
        #expect(try MediaTransport.endpointPort(5901, "video").rawValue == 5901)
    }

    @Test func oversizedLengthsAreRejected() {
        #expect(throws: WireError.self) { _ = try ServerMessageParser.parse([0x03, 0, 0, 0, 0x7F, 0xFF, 0xFF, 0xFF]) }
    }

    @Test func miscStatusHeartbeat() throws {
        guard case .complete(.miscStatus(4, _), 8) = try ServerMessageParser.parse([0x14, 0, 0, 4, 0, 1, 0, 4])
        else { Issue.record("not parsed"); return }
    }
}

@Suite("Media offer")
struct MediaOfferTests {
    /// Verifies serialized HEVC-only video and audio-off MediaBlob payloads against reference vectors.
    @Test func mediaBlobsMatchOracle() {
        #expect(MediaOffer.mediaBlob(video: true, sessionID: 0x1122_3344, clientName: "Vicinia-Test 0.1.0",
                                     timestampNanos: 1_700_000_000_000_000_000) == OracleVectors.mediaBlobVideo)
        #expect(MediaOffer.mediaBlob(video: false, sessionID: 0x5566_7788, clientName: "Vicinia-Test 0.1.0",
                                     timestampNanos: 1_700_000_000_000_000_000) == OracleVectors.mediaBlobAudio)
    }

    @Test func offerLayoutAndFlags() throws {
        let o = try MediaOffer.make(clientName: "Vicinia 0.1", hardwareModel: "iPhone18,4", osBuild: "24B156")
        let m = o.message
        #expect(m[0] == 0x1C)
        let audio = Int(m[10]) << 8 | Int(m[11]), video = Int(m[12]) << 8 | Int(m[13])
        #expect(Int(m[2]) << 8 | Int(m[3]) == audio + video + 0xD8 && m.count == audio + video + 0xD8 + 4)
        #expect(Array(m[4..<10]) == [0, 3, 0, 0, 0, 5])                          // version 3, flags BE 0x05
        #expect(Array(m[0x24..<0x52]) == o.keys.audioToHost && Array(m[0x52..<0x80]) == o.keys.audioFromHost)
        let vo = 0x80 + audio
        #expect(Array(m[vo..<vo + 46]) == o.keys.videoToHost && Array(m[vo + 46..<vo + 92]) == o.keys.videoFromHost)
        #expect(Set([o.keys.audioToHost, o.keys.audioFromHost, o.keys.videoToHost, o.keys.videoFromHost]).count == 4)
    }

    @Test func canvasFromEmbeddedAnswer() throws {
        let pb: [UInt8] = [0x2A, 8, 0x20, 0x98, 0x12, 0x28, 0xB0, 0x09, 0x30, 0x04]   // F5 {4:2328, 5:1200, 6:4}
        let dict: [String: Any] = ["avcMediaStreamNegotiatorMediaBlob": Data(try zlibCompress(pb))]
        let plist = [UInt8](try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0))
        let body = [0, 2, 0, 1, 0, 0, 0, 0] + plist + [0xEE, 0xEE, 0xEE]
        let c = MediaOffer.canvas(inAnswer: body)
        #expect(c?.0 == 2328 && c?.1 == 1200 && c?.2 == 4)
    }
}

// MARK: - Test helpers

/// Records values from escaping callbacks (any thread).
final class Recorder<T: Sendable>: Sendable {
    private let values = Mutex<[T]>([])
    func add(_ v: T) { values.withLock { $0.append(v) } }
    var all: [T] { values.withLock { $0 } }
}

/// Four stripes on four SSRCs with one global DONL.
@Suite("Decode order across stripes")
struct DecodeOrderTests {
    private static let ssrcs: [UInt32] = [0x20, 0x21, 0x22, 0x23]

    private func packet(stripe: Int, seq: UInt16, ts: UInt32, marker: Bool, payload: [UInt8]) -> Data {
        var w = ByteWriter()
        w.u8(0x80); w.u8((marker ? 0x80 : 0) | 100); w.u16(seq); w.u32(ts); w.u32(Self.ssrcs[stripe]); w.append(payload)
        return Data(w.bytes)
    }
    private func single(type: UInt8, donl: UInt16) -> [UInt8] {
        [type << 1, 0x01, UInt8(donl >> 8), UInt8(donl & 0xFF)] + (0..<16).map { UInt8($0) }
    }
    private func fu(type: UInt8, donl: UInt16, start: Bool, end: Bool) -> [UInt8] {
        [0x62, 0x01, (start ? 0x80 : 0) | (end ? 0x40 : 0) | type, UInt8(donl >> 8), UInt8(donl & 0xFF)]
            + (0..<16).map { UInt8($0) }
    }
    private func au(stripe: Int, ts: UInt32, donl: UInt16, irap: Bool = false) -> AccessUnit {
        AccessUnit(stripe: stripe, ssrc: Self.ssrcs[stripe], rtpTimestamp: ts, firstSequence: 0, lastSequence: 0,
                   donl: donl, nalUnits: [Data([(irap ? 20 : 1) << 1, 0x01, 0xAA])], completedNanos: 0)
    }
    private func decoded(_ events: [DecodeOrderBuffer.Event]) -> [UInt16] {
        events.compactMap { if case .decode(let a) = $0 { a.donl } else { nil } }
    }

    /// Stripe 0 of update B waits for a reordered fragment while stripes 1 and 3
    /// complete first; the decoder must still receive B in DONL order, across
    /// the DONL 65535→0 and RTP sequence 65535→0 wraps.
    @Test func accessUnitsCompletingOutOfDecodeOrderAreReleasedInDONLOrder() {
        let map = Dictionary(uniqueKeysWithValues: Self.ssrcs.enumerated().map { ($1, $0) })
        let asm = HEVCAssembler(stripeForSSRC: { map[$0] })
        var order = DecodeOrderBuffer()
        var completed: [UInt16] = [], released: [UInt16] = []
        func feed(_ d: Data, _ t: UInt64) {
            for case .accessUnit(let a) in asm.ingest(d, arrivalNanos: t) {
                completed.append(a.donl!)
                released += decoded(order.push(a, now: t))
            }
        }
        // Update A (ts 1000): IDR on stripe 0, all stripes, in order.
        feed(packet(stripe: 0, seq: 65_534, ts: 1000, marker: true, payload: single(type: 20, donl: 65_532)), 0)
        feed(packet(stripe: 1, seq: 100, ts: 1000, marker: true, payload: single(type: 1, donl: 65_533)), 1)
        feed(packet(stripe: 2, seq: 200, ts: 1000, marker: true, payload: single(type: 1, donl: 65_534)), 2)
        feed(packet(stripe: 3, seq: 300, ts: 1000, marker: true, payload: single(type: 1, donl: 65_535)), 3)
        #expect(released == [65_532, 65_533, 65_534, 65_535])
        // Update B (ts 1400, partial: stripe 2 unchanged): stripe 0's last fragment is late.
        feed(packet(stripe: 0, seq: 65_535, ts: 1400, marker: false, payload: fu(type: 1, donl: 0, start: true, end: false)), 10)
        feed(packet(stripe: 1, seq: 101, ts: 1400, marker: true, payload: single(type: 1, donl: 1)), 11)
        feed(packet(stripe: 3, seq: 301, ts: 1400, marker: true, payload: single(type: 1, donl: 2)), 12)
        #expect(released.count == 4)                                 // B's stripes 1 and 3 are held
        feed(packet(stripe: 0, seq: 0, ts: 1400, marker: true, payload: fu(type: 1, donl: 0, start: false, end: true)), 13)
        #expect(completed == [65_532, 65_533, 65_534, 65_535, 1, 2, 0])  // arrival/completion order
        #expect(released == [65_532, 65_533, 65_534, 65_535, 0, 1, 2])  // decode order
        #expect(order.heldCount == 0)
    }

    /// A picture that never arrives is a gap after the wait: the held successor
    /// is never decoded and release restarts at the next IRAP.
    /// A held picture is due one gap wait after decode order blocked on the
    /// missing one; nothing is due while nothing is awaited.
    @Test func aBlockedDecodeOrderIsDueAfterOneGapWait() {
        var order = DecodeOrderBuffer()
        #expect(order.nextDeadline == nil)
        _ = order.push(au(stripe: 0, ts: 1, donl: 10, irap: true), now: 100)
        #expect(order.nextDeadline == nil)                                      // anchored, nothing held
        #expect(order.push(au(stripe: 1, ts: 1, donl: 12), now: 200).isEmpty)   // 11 is missing
        #expect(order.nextDeadline == 200 + order.gapWaitNanos)
        #expect(order.poll(now: 200 + order.gapWaitNanos - 1).isEmpty)
        guard case .gap(expectedDONL: 11)? = order.poll(now: 200 + order.gapWaitNanos).first else { Issue.record("no gap"); return }
        #expect(order.nextDeadline == nil)                                      // no anchor: only a packet can change that
    }

    @Test func missingPictureIsAGapThenRealignsAtIRAP() {
        var order = DecodeOrderBuffer()
        #expect(decoded(order.push(au(stripe: 1, ts: 5, donl: 9), now: 0)).isEmpty)   // before random access
        #expect(decoded(order.push(au(stripe: 0, ts: 10, donl: 10, irap: true), now: 0)) == [10])
        #expect(decoded(order.push(au(stripe: 1, ts: 10, donl: 11), now: 0)) == [11])
        #expect(decoded(order.push(au(stripe: 1, ts: 20, donl: 13), now: 1_000_000)).isEmpty)   // 12 missing
        #expect(order.poll(now: 15_000_000).isEmpty)
        let expired = order.poll(now: 21_000_000)
        guard case .gap(12)? = expired.first else { Issue.record("no gap"); return }
        #expect(decoded(expired).isEmpty && order.next == nil)
        #expect(decoded(order.push(au(stripe: 2, ts: 20, donl: 14), now: 22_000_000)).isEmpty)
        let restart = order.push(au(stripe: 0, ts: 30, donl: 15, irap: true), now: 23_000_000)
        #expect(decoded(restart) == [15])
        #expect(restart.filter { if case .skip = $0 { true } else { false } }.count == 2)    // 13 and 14 dropped
    }
}

@Suite("Desktop update contract")
struct DesktopUpdateTests {
    private let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 64, canvasHeight: 64,
                                      pictureWidth: 64, pictureHeight: 16, cropTop: 0, visibleHeight: 16)
    private let buffer: CVPixelBuffer = {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_32BGRA, nil, &pb)
        return pb!
    }()
    private func picture(_ stripe: Int, ts: UInt32, gen: UInt64 = 1) -> DecodedStripe {
        DecodedStripe(pixelBuffer: buffer, stripe: stripe, rtpTimestamp: ts, generation: gen, auSequence: 0,
                      submitNanos: 0, decodedNanos: 0)
    }
    private func mailbox() -> DesktopUpdateMailbox {
        let m = DesktopUpdateMailbox()
        m.reset(generation: 1, layout: layout)
        return m
    }
    private func submit(_ m: DesktopUpdateMailbox, _ ts: UInt32, _ stripes: [Int]) {
        for s in stripes { m.noteSubmitted(stripe: s, rtpTimestamp: ts, generation: 1) }
    }

    /// The last stripe index decoding first must not commit while earlier
    /// members of the same update are still being decoded.
    @Test func lastStripeFirstWaitsForEveryMember() {
        let m = mailbox()
        submit(m, 100, [0, 1, 2, 3])
        for s in [3, 0, 1] { m.deliver(picture(s, ts: 100)) }
        #expect(m.take() == nil)
        m.deliver(picture(2, ts: 100))
        let snap = m.take()
        #expect(snap?.rtpTimestamp == 100 && snap?.changedStripes == [0, 1, 2, 3])
        #expect(m.counters.committedUnique == 1 && m.counters.splitCommits == 0)
    }

    /// Decoder callbacks out of order still commit in decode order; a late
    /// callback of an abandoned (lost) update never overwrites newer content.
    @Test func outOfOrderAndLateCallbacksNeverOverwriteNewerContent() {
        let m = mailbox()
        // These regions must already be initialized in this generation before
        // the partial updates below can preserve them (initial barrier).
        submit(m, 50, [2, 3])
        m.deliver(picture(2, ts: 50)); m.deliver(picture(3, ts: 50))
        submit(m, 100, [0, 1])
        submit(m, 200, [0])                          // newer timestamp: update 100 is final
        m.deliver(picture(0, ts: 200))
        #expect(m.take() == nil)                     // 100 still incomplete: 200 must wait
        m.deliver(picture(0, ts: 100))
        m.deliver(picture(1, ts: 100))
        m.noteFinal(rtpTimestamp: 200, generation: 1)
        let snap = m.take()
        #expect(snap?.rtpTimestamp == 200)
        #expect(snap?.stripes[0]?.rtpTimestamp == 200 && snap?.stripes[1]?.rtpTimestamp == 100)
        submit(m, 300, [0])
        m.noteAbandoned(rtpTimestamp: 300, generation: 1)        // its stripe was lost
        m.deliver(picture(0, ts: 300))                           // late callback of the abandoned update
        m.deliver(picture(0, ts: 100))                           // stale duplicate
        submit(m, 400, [1])
        m.noteFinal(rtpTimestamp: 400, generation: 1)
        m.deliver(picture(1, ts: 400))
        let next = m.take()
        #expect(next?.stripes[0]?.rtpTimestamp == 200 && next?.stripes[1]?.rtpTimestamp == 400)
        let c = m.counters
        #expect(c.committedUnique == 3 && c.orphanedStripes == 2 && c.discardedIncomplete == 1 && c.supersededUnpresented == 1)
    }

    /// A settled partial update commits without waiting for absent stripes; an
    /// update with a failed member is discarded instead of presented.
    @Test func partialUpdateCommitsAndFailedUpdateIsDiscarded() {
        let m = mailbox()
        submit(m, 50, [1, 3])
        m.deliver(picture(1, ts: 50)); m.deliver(picture(3, ts: 50))
        submit(m, 100, [0, 2])
        m.deliver(picture(0, ts: 100)); m.deliver(picture(2, ts: 100))
        #expect(m.take() == nil)                                 // stripe 3 might still come
        m.noteFinal(rtpTimestamp: 100, generation: 1)
        #expect(m.take()?.changedStripes == [0, 2])
        submit(m, 200, [0, 1])
        m.noteFailed(stripe: 1, rtpTimestamp: 200, generation: 1)
        m.deliver(picture(0, ts: 200))
        m.noteFinal(rtpTimestamp: 200, generation: 1)
        #expect(m.take() == nil)
        let c = m.counters
        #expect(c.committedUnique == 1 && c.committedPartial == 1 && c.discardedIncomplete == 1)
    }

    /// A stream reset voids an untaken committed desktop and older callbacks.
    @Test func generationResetVoidsCommittedSnapshotAndOldCallbacks() {
        let m = mailbox()
        submit(m, 100, [0, 1, 2, 3])
        for s in 0..<4 { m.deliver(picture(s, ts: 100)) }
        m.reset(generation: 2, layout: layout)
        #expect(m.take() == nil && !m.isCurrent(generation: 1) && m.isCurrent(generation: 2))
        m.deliver(picture(0, ts: 100, gen: 1))
        #expect(m.counters.staleGenerationDrops == 1)
    }

    /// Neither the last stripe nor the settle heuristic proves initial coverage.
    /// Static regions are usable only after actual decode in the new generation.
    @Test func newGeometryWaitsForEveryInitialRegion() {
        let m = mailbox()
        submit(m, 100, [0, 3])
        m.deliver(picture(0, ts: 100)); m.deliver(picture(3, ts: 100))
        #expect(m.take() == nil && m.counters.committedUnique == 0)
        submit(m, 200, [1]); m.noteFinal(rtpTimestamp: 200, generation: 1)
        m.deliver(picture(1, ts: 200))
        #expect(m.take() == nil)
        submit(m, 300, [2]); m.noteFinal(rtpTimestamp: 300, generation: 1)
        m.deliver(picture(2, ts: 300))
        let desktop = m.take()
        #expect(desktop?.rtpTimestamp == 300 && desktop?.stripes.compactMap { $0 }.count == 4)
        m.reset(generation: 2, layout: layout)
        m.noteSubmitted(stripe: 3, rtpTimestamp: 400, generation: 2)
        m.deliver(picture(3, ts: 400, gen: 2))
        #expect(m.take() == nil)      // cannot borrow the other regions from generation 1
    }

    /// The lost picture belongs to update 100, although update 200 is now open.
    /// Its late callback/members cannot resurrect it or initialize a new desktop.
    @Test func lossInvalidatesAffectedUpdateEvenAfterNewerSubmission() {
        let m = mailbox()
        submit(m, 100, [0, 1, 2, 3])
        for s in 0..<3 { m.deliver(picture(s, ts: 100)) }
        submit(m, 200, [0])
        m.deliver(picture(0, ts: 200))
        m.noteAbandoned(rtpTimestamp: 100, generation: 1)
        m.deliver(picture(3, ts: 100))
        submit(m, 100, [3])          // a later stripe of the lost update
        m.deliver(picture(3, ts: 100))
        m.noteFinal(rtpTimestamp: 200, generation: 1)
        #expect(m.take() == nil)
        submit(m, 300, [0, 1, 2, 3])
        for s in 0..<4 { m.deliver(picture(s, ts: 300)) }
        #expect(m.take()?.stripes.allSatisfy { $0?.rtpTimestamp == 300 } == true)
    }

    @Test func failedPictureCannotBeResurrectedByALateMember() {
        let m = mailbox()
        submit(m, 50, [0, 1, 2, 3])
        for s in 0..<4 { m.deliver(picture(s, ts: 50)) }
        _ = m.take()
        submit(m, 100, [0, 1])
        m.deliver(picture(0, ts: 100))
        m.noteFailed(stripe: 1, rtpTimestamp: 100, generation: 1)
        m.noteFinal(rtpTimestamp: 100, generation: 1)
        #expect(m.take() == nil)
        submit(m, 100, [3])               // the late last stripe cannot make a failed timestamp usable
        m.deliver(picture(3, ts: 100))
        #expect(m.take() == nil)
        submit(m, 200, [0, 1, 2, 3])
        for s in 0..<4 { m.deliver(picture(s, ts: 200)) }
        #expect(m.take()?.rtpTimestamp == 200)
    }

    @Test func lossInvalidatesSnapshotsAlreadyHandedToRenderer() throws {
        let m = mailbox()
        submit(m, 100, [0, 1, 2, 3])
        for s in 0..<4 { m.deliver(picture(s, ts: 100)) }
        let valid = try #require(m.take())
        submit(m, 200, [0]); m.noteFinal(rtpTimestamp: 200, generation: 1)
        m.deliver(picture(0, ts: 200))
        let affected = try #require(m.take())
        // A later partial desktop inherits stripe 0 of the affected update.
        submit(m, 300, [1]); m.noteFinal(rtpTimestamp: 300, generation: 1)
        m.deliver(picture(1, ts: 300))
        let inherited = try #require(m.take())
        #expect(m.isCurrent(affected) && m.isCurrent(inherited))
        m.noteAbandoned(rtpTimestamp: 200, generation: 1)
        #expect(m.isCurrent(generation: 1))              // still the same media generation
        #expect(!m.isCurrent(affected) && !m.isCurrent(inherited))
        #expect(m.isCurrent(valid))                     // previous valid desktop remains usable
    }

    /// What a presentation callback keeps of a snapshot (generation and stripe
    /// timestamps) answers exactly as the snapshot does.
    @Test func aSnapshotsIdentityAnswersAsTheSnapshot() throws {
        let m = mailbox()
        func same(_ s: DesktopSnapshot) -> Bool? {
            let whole = m.isCurrent(s), identity = m.isCurrent(generation: s.generation, stripeTimestamps: s.stripeTimestamps)
            return whole == identity ? whole : nil
        }
        submit(m, 100, [0, 1, 2, 3])
        for s in 0..<4 { m.deliver(picture(s, ts: 100)) }
        let valid = try #require(m.take())
        submit(m, 200, [0]); m.noteFinal(rtpTimestamp: 200, generation: 1)
        m.deliver(picture(0, ts: 200))
        let affected = try #require(m.take())
        #expect(valid.stripeTimestamps == [100, 100, 100, 100] && affected.stripeTimestamps == [200, 100, 100, 100])
        #expect(same(valid) == true && same(affected) == true)
        m.noteAbandoned(rtpTimestamp: 200, generation: 1)
        #expect(same(valid) == true && same(affected) == false)
        m.reset(generation: 2, layout: layout)
        #expect(same(valid) == false && same(affected) == false)
    }

    /// The display side may stop refreshing only while no committed desktop is
    /// untaken; the next commit then wakes it, once per arming.
    @Test func aCommitWakesAnIdleDisplayOncePerArming() throws {
        let m = mailbox()
        let wakes = Recorder<Int>()
        #expect(m.wakeOnCommit { wakes.add(1) })
        submit(m, 100, [0, 1, 2, 3])
        for s in 0..<3 { m.deliver(picture(s, ts: 100)) }
        #expect(wakes.all.isEmpty)                      // still being decoded: no desktop yet
        m.deliver(picture(3, ts: 100))
        #expect(wakes.all == [1])
        #expect(!m.wakeOnCommit { wakes.add(2) })       // committed and untaken: the display keeps running
        _ = try #require(m.take())
        #expect(m.wakeOnCommit { wakes.add(3) })
        for ts: UInt32 in [200, 300] {
            submit(m, ts, [0]); m.noteFinal(rtpTimestamp: ts, generation: 1)
            m.deliver(picture(0, ts: ts))
        }
        #expect(wakes.all == [1, 3])
    }

    /// The wake runs once the mailbox has let go of its lock, whichever call
    /// made the commit: it can take the desktop that woke it and read the
    /// counters there and then.
    @Test func aWakeMayUseTheMailboxWhicheverCallCommitted() {
        let m = mailbox()
        let taken = Recorder<UInt32?>()
        func arm() -> Bool { m.wakeOnCommit { taken.add(m.take()?.rtpTimestamp); _ = m.counters } }

        #expect(arm())                                  // committed by the last decoded picture
        submit(m, 100, [0, 1, 2, 3])
        for s in 0..<4 { m.deliver(picture(s, ts: 100)) }
        #expect(taken.all == [100])

        #expect(arm())                                  // … by the update settling
        submit(m, 200, [0])
        m.deliver(picture(0, ts: 200))
        m.noteFinal(rtpTimestamp: 200, generation: 1)
        #expect(taken.all == [100, 200])

        #expect(arm())                                  // … by the submission that ends it
        submit(m, 300, [0])
        m.deliver(picture(0, ts: 300))
        submit(m, 400, [1])
        #expect(taken.all == [100, 200, 300])

        #expect(arm())                                  // … by the loss of the update ahead of it
        submit(m, 500, [0])
        m.deliver(picture(0, ts: 500))
        m.noteFinal(rtpTimestamp: 500, generation: 1)
        #expect(taken.all == [100, 200, 300])
        m.noteAbandoned(rtpTimestamp: 400, generation: 1)
        #expect(taken.all == [100, 200, 300, 500])

        #expect(arm())                                  // … by a decoding failure ahead of it
        submit(m, 600, [0, 1])
        submit(m, 700, [2])
        m.deliver(picture(2, ts: 700))
        m.noteFinal(rtpTimestamp: 700, generation: 1)
        #expect(taken.all == [100, 200, 300, 500])
        m.noteFailed(stripe: 1, rtpTimestamp: 600, generation: 1)
        #expect(taken.all == [100, 200, 300, 500, 700])

        #expect(m.take() == nil && m.counters.committedUnique == 5)     // each wake took its desktop
    }
}

@Suite("GPU pass sources")
struct GPURetainerTests {
    /// Reports its own release.
    private final class Tracked {
        private let name: String, released: Recorder<String>
        init(_ name: String, _ released: Recorder<String>) { self.name = name; self.released = released }
        deinit { released.add(name) }
    }

    /// A pass can hold the last reference to everything it reads. It lets go
    /// of the textures first, then of the pixel buffers they map, then of the
    /// cache they came from.
    @Test func whatAPassReadsIsReleasedTexturesThenPixelBuffersThenTheCache() {
        let released = Recorder<String>()
        let textures = ["luma 0", "chroma 0", "luma 1", "chroma 1", "cursor"], pixelBuffers = ["picture 0", "picture 1"]
        withExtendedLifetime(GPURetainer(textures: textures.map { Tracked($0, released) },
                                         pixelBuffers: pixelBuffers.map { Tracked($0, released) },
                                         cache: Tracked("cache", released))) {
            #expect(released.all.isEmpty)
        }
        let order = released.all
        #expect(order.count == 8 && Set(order.prefix(5)) == Set(textures))
        #expect(Set(order.dropFirst(5).prefix(2)) == Set(pixelBuffers) && order.last == "cache")
    }
}

@Suite("Live media timeouts", .serialized)
struct LiveTimeoutTests {
    /// No packet follows an incomplete AU: the live poll on the media queue
    /// expires it and requests recovery (nothing is decoded).
    @Test func livePollExpiresIncompleteAUAndRequestsRecovery() async throws {
        let pipeline = MediaPipeline(ssrcToStripe: [0x10: 0], canvas: (64, 16), ruleOverride: nil,
                                     mailbox: DesktopUpdateMailbox(), evidence: EvidenceLog())
        let requests = Recorder<Int>()
        let first: [UInt8] = [0x62, 0x01, 0x80 | 1, 0x00, 0x03] + [UInt8](repeating: 7, count: 20)
        let last: [UInt8] = [0x62, 0x01, 0x40 | 1, 0x00, 0x03] + [UInt8](repeating: 7, count: 20)
        func rtp(_ seq: UInt16, _ marker: Bool, _ payload: [UInt8]) -> Data {
            var w = ByteWriter()
            w.u8(0x80); w.u8((marker ? 0x80 : 0) | 100); w.u16(seq); w.u32(4000); w.u32(0x10); w.append(payload)
            return Data(w.bytes)
        }
        pipeline.queue.sync {
            pipeline.onRecoveryNeeded = { stripe in requests.add(stripe) }
            pipeline.startPolling()
            let now = DispatchTime.now().uptimeNanoseconds
            pipeline.ingest(rtp(1, false, first), arrival: now)
            pipeline.ingest(rtp(3, true, last), arrival: now)        // seq 2 never arrives
        }
        try await Task.sleep(for: .milliseconds(80))
        let c = pipeline.queue.sync { pipeline.stopPolling(); return pipeline.counters.snapshot }
        #expect(c.lostAUs == 1 && c.lossReasons["sequence gap"] == 1)
        #expect(c.recoveryRequests == 1 && requests.all == [0])
        #expect(c.decodeSubmitted == 0)
    }

    /// Without a timer and with injected time: the pipeline's deadline is the
    /// moment `poll` acts, from the gap wait through every recovery retry to
    /// giving up; after each poll at a deadline nothing is left due, and at the
    /// end nothing is pending at all.
    @Test func everyDeadlineResolvesSomethingUntilNothingIsPending() {
        let pipeline = MediaPipeline(ssrcToStripe: [0x10: 0], canvas: (64, 16), ruleOverride: nil,
                                     mailbox: DesktopUpdateMailbox(), evidence: EvidenceLog())
        let first: [UInt8] = [0x62, 0x01, 0x80 | 1, 0x00, 0x03] + [UInt8](repeating: 7, count: 20)
        let last: [UInt8] = [0x62, 0x01, 0x40 | 1, 0x00, 0x03] + [UInt8](repeating: 7, count: 20)
        func rtp(_ seq: UInt16, _ marker: Bool, _ payload: [UInt8]) -> Data {
            var w = ByteWriter()
            w.u8(0x80); w.u8((marker ? 0x80 : 0) | 100); w.u16(seq); w.u32(4000); w.u32(0x10); w.append(payload)
            return Data(w.bytes)
        }
        let ms: UInt64 = 1_000_000, start: UInt64 = 1_000 * ms
        pipeline.queue.sync {
            #expect(pipeline.nextDeadline == nil)
            pipeline.ingest(rtp(1, false, first), arrival: start)
            #expect(pipeline.nextDeadline == start + 200 * ms)                  // only the marker timeout
            pipeline.ingest(rtp(3, true, last), arrival: start + ms)            // seq 2 never arrives
            let gap = start + 21 * ms
            #expect(pipeline.nextDeadline == gap)
            pipeline.poll(now: gap - 1)
            #expect(pipeline.counters.snapshot.lostAUs == 0 && pipeline.nextDeadline == gap)
            pipeline.poll(now: gap)
            #expect(pipeline.counters.snapshot.recoveryRequests == 1)
            #expect(pipeline.nextDeadline == gap + RecoveryRetry.intervalNanos)
            var polls = 0
            while let deadline = pipeline.nextDeadline, polls < 32 {
                pipeline.poll(now: deadline)
                #expect(pipeline.nextDeadline.map { $0 > deadline } ?? true)
                polls += 1
            }
            let c = pipeline.counters.snapshot
            #expect(polls == 10 && c.recoveryRetries == 9 && c.recoveryGiveUps == 1)
            #expect(pipeline.nextDeadline == nil)
        }
    }
}

@Suite("Session lifecycle", .serialized)
struct SessionLifecycleTests {
    /// Closed before its startup task ran: the session never connects and
    /// saves no identity.
    @Test func disconnectBeforeRunNeverConnects() async throws {
        let host = try FakeHost(behavior: .valid)
        let port = try await host.start()
        defer { host.stop() }
        let phases = Recorder<SessionPhase>()
        let config = SessionConfiguration(host: "127.0.0.1", port: port, username: "u", logicalWidth: 1164,
                                          logicalHeight: 600, hardwareModel: "test", osBuild: "test", osVersion: (27, 2, 1))
        let session = HPSSSession(
            config: config, password: SecretBytes("correct horse"),
            pipeline: MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil,
                                    mailbox: DesktopUpdateMailbox(), evidence: EvidenceLog()),
            evidence: EvidenceLog(),
            onPhase: { p, _, _ in phases.add(p) })
        await session.disconnect()
        await session.run()
        #expect(!phases.all.contains(.connecting))
        #expect(try HostKeyPinStore.pinned(host: HostTrust.identifier(for: ConnectionEndpoint(host: "127.0.0.1", port: port))) == nil)
    }
}

/// A UDP socket on 127.0.0.1 with a port the system chose: the Mac's end of
/// the media legs, so the transport connects to a port that is in use.
private final class LoopbackDatagramSocket {
    let descriptor: Int32
    let port: UInt16

    init() throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        var address = Self.loopback(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard bound == 0, named == 0 else { Darwin.close(fd); throw POSIXError(.EADDRNOTAVAIL) }
        descriptor = fd
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { Darwin.close(descriptor) }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}

/// The fixed local media ports belong to one live transport at a time.
@Suite("Media transport ownership", .serialized)
struct MediaTransportOwnershipTests {
    private func onQueue<T: Sendable>(_ pipeline: MediaPipeline, _ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in pipeline.queue.async { c.resume(returning: body()) } }
    }

    /// Stop queued before bind: the stopped transport refuses the bind, so it
    /// opens no socket and takes no callback. A successor on the same pipeline
    /// then binds the fixed local ports (both legs become ready), takes the
    /// callbacks, and its own stop releases both again.
    @Test func aStoppedTransportNeverBindsAndItsSuccessorBindsInItsPlace() async throws {
        let evidence = EvidenceLog()
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: DesktopUpdateMailbox(), evidence: evidence)
        let mac = try LoopbackDatagramSocket()
        let stopped = MediaTransport(pipeline: pipeline, evidence: evidence, tiles: ConnectionMode.localNetwork.tilesPerFrame)
        let port = mac.port
        let refused = await onQueue(pipeline) {
            stopped.stop()
            do {
                try stopped.bind(remote: .ipv4(.loopback), audioPort: port, videoPort: port)
                return false
            } catch {
                return error is CancellationError && !stopped.holdsSockets && pipeline.onRecoveryNeeded == nil
            }
        }
        #expect(refused)
        let legs = [MediaTransport.localAudioPort, MediaTransport.localVideoPort].map { "udp.\($0).state" }
        #expect(legs.allSatisfy { evidence.value($0) == nil })                  // nothing was ever started

        let successor = MediaTransport(pipeline: pipeline, evidence: evidence, tiles: ConnectionMode.localNetwork.tilesPerFrame)
        let bound = await onQueue(pipeline) {
            (try? successor.bind(remote: .ipv4(.loopback), audioPort: port, videoPort: port)) != nil
                && successor.holdsSockets && pipeline.onRecoveryNeeded != nil
        }
        #expect(bound)
        let deadline = ContinuousClock.now + .seconds(5)
        while !legs.allSatisfy({ evidence.value($0) == "ready" }) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(legs.allSatisfy { evidence.value($0) == "ready" }, "\(legs.map { evidence.value($0) ?? "none" })")
        let released = await onQueue(pipeline) {
            successor.stop()
            return !successor.holdsSockets && pipeline.onRecoveryNeeded == nil
        }
        #expect(released)
    }
}
