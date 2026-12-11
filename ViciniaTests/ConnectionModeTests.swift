// Vicinia tests — the connection mode chosen for a Mac: the video offer of each
// mode, the stream of single pictures (payloads without a DONL, arrival
// order, a picture padded beyond the desktop, 4:2:0 output), the request for
// a random-access picture when a stream begins without one, isolated pictures
// that are presented without a time, and the saved per-Mac choice.
// SPDX-License-Identifier: MIT

import CoreVideo
import Foundation
import SwiftUI
import Testing
@testable import Vicinia

@Suite("Connection mode offer")
struct ConnectionModeOfferTests {
    /// The varint fields of a protobuf message, and those of its first field-5 message.
    private func fields(_ blob: [UInt8]) -> (top: [UInt64: UInt64], stream: [UInt64: UInt64]) {
        var top: [UInt64: UInt64] = [:], stream: [UInt64: UInt64] = [:]
        var it = ProtoIterator(blob)
        while let (field, wire, value, bytes) = it.next() {
            if wire == 0 { top[field] = value }
            guard field == 5, wire == 2, let bytes, stream.isEmpty else { continue }
            var sub = ProtoIterator(bytes)
            while let (f, w, v, _) = sub.next() { if w == 0 { stream[f] = v } }
        }
        return (top, stream)
    }

    /// The negotiator mode and the decompressed blob of the video offer in a 0x1c message.
    private func videoOffer(_ m: [UInt8]) throws -> (mode: Int, blob: [UInt8]) {
        let audio = Int(m[10]) << 8 | Int(m[11]), video = Int(m[12]) << 8 | Int(m[13])
        let start = 0x80 + audio + 92
        let plist = try PropertyListSerialization.propertyList(from: Data(m[start ..< start + video]), format: nil)
        let dict = try #require(plist as? [String: Any])
        let blob = try #require(dict["avcMediaStreamNegotiatorMediaBlob"] as? Data)
        return (try #require(dict["avcMediaStreamNegotiatorMode"] as? Int), try zlibDecompress([UInt8](blob), limit: 1 << 20))
    }

    /// Local Network asks for what it always did; Internet asks for one 4:2:0
    /// picture per update at 30 frames a second in its own negotiator mode.
    /// Nothing else in the offer differs.
    @Test func eachModeAsksForItsOwnStream() throws {
        let local = try MediaOffer.make(clientName: "Vicinia 0.1", hardwareModel: "iPad17,1", osBuild: "24B156")
        let internet = try MediaOffer.make(clientName: "Vicinia 0.1", hardwareModel: "iPad17,1", osBuild: "24B156", mode: .internet)
        #expect(Array(local.message[4..<10]) == [0, 3, 0, 0, 0, 5])              // 60 fps, no cursor
        #expect(Array(internet.message[4..<10]) == [0, 3, 0, 0, 0, 4])           // no cursor; 30 fps
        let l = try videoOffer(local.message), i = try videoOffer(internet.message)
        #expect(l.mode == 7 && i.mode == 5)
        let lf = fields(l.blob), inf = fields(i.blob)
        #expect(lf.stream[6] == 4 && lf.stream[8] == 63)
        #expect(inf.stream[6] == 1 && inf.stream[8] == 3)
        for field: UInt64 in [2, 7, 9, 12] { #expect(lf.stream[field] == inf.stream[field], "field \(field)") }
        // The default mode is Local Network, and its blob is the one every earlier offer carried.
        #expect(MediaOffer.mediaBlob(video: true, sessionID: 0x1122_3344, clientName: "Vicinia-Test 0.1.0",
                                     timestampNanos: 1_700_000_000_000_000_000, mode: .localNetwork) == OracleVectors.mediaBlobVideo)
        // Apart from fields 6 and 8 of the video description, the Internet blob is that blob.
        let blob = MediaOffer.mediaBlob(video: true, sessionID: 0x1122_3344, clientName: "Vicinia-Test 0.1.0",
                                        timestampNanos: 1_700_000_000_000_000_000, mode: .internet)
        #expect(blob.count == OracleVectors.mediaBlobVideo.count)
        #expect(zip(blob, OracleVectors.mediaBlobVideo).filter { $0 != $1 }.count == 2)
        // The audio offer does not depend on the mode.
        #expect(MediaOffer.mediaBlob(video: false, sessionID: 0x5566_7788, clientName: "Vicinia-Test 0.1.0",
                                     timestampNanos: 1_700_000_000_000_000_000, mode: .internet) == OracleVectors.mediaBlobAudio)
    }

    @Test func aModeSettlesTheStreamStructure() {
        #expect(ConnectionMode.localNetwork.tilesPerFrame == 4 && ConnectionMode.localNetwork.decodingOrderNumbers)
        #expect(ConnectionMode.internet.tilesPerFrame == 1 && !ConnectionMode.internet.decodingOrderNumbers)
        #expect(MediaOffer.answerConfirms(tiles: 1, offered: 1) && MediaOffer.answerConfirms(tiles: nil, offered: 1))
        for answered in [0, 2, 4] { #expect(!MediaOffer.answerConfirms(tiles: answered, offered: 1), "answered \(answered)") }
    }

    /// The answered canvas is the desktop. Only a single picture may be
    /// rounded up, by less than the padding limit and never down.
    @Test func onlyASinglePictureMayBePaddedBeyondTheDesktop() {
        let desktop = (width: 2752, height: 2064)
        for mode in ConnectionMode.allCases { #expect(mode.canvasFits(desktop, desktop: desktop)) }
        let padded: [(Int, Int)] = [(2752, 2080), (2752, 2127), (2784, 2064), (2815, 2127)]
        for canvas in padded {
            #expect(ConnectionMode.internet.canvasFits(canvas, desktop: desktop), "\(canvas)")
            #expect(!ConnectionMode.localNetwork.canvasFits(canvas, desktop: desktop), "\(canvas)")
        }
        for canvas in [(2752, 2128), (2816, 2064), (2752, 2063), (2751, 2064), (0, 0), (5504, 4128)] {
            #expect(!ConnectionMode.internet.canvasFits(canvas, desktop: desktop), "\(canvas)")
        }
    }
}

@Suite("Single picture stream")
struct SinglePictureStreamTests {
    private let ms: UInt64 = 1_000_000

    /// Plain RFC 7798 payloads: no DONL in the single NAL, aggregation and
    /// fragmentation layouts, and none is reported.
    @Test func payloadsWithoutADecodingOrderNumberAreReassembled() throws {
        let single = Data([0x02, 0x01, 0xAA, 0xBB, 0xCC])                        // TRAIL_R, three body bytes
        let (one, none) = try #require(HEVCAssembler.reassemble([single], decodingOrderNumbers: false))
        #expect(one == [single] && none == nil)
        // Aggregation: hdr(2), then size-prefixed NAL units.
        let vps: [UInt8] = [0x40, 0x01, 1, 2], sps: [UInt8] = [0x42, 0x01, 3, 4, 5]
        let ap = Data([0x60, 0x01, 0, 4] + vps + [0, 5] + sps)
        let (two, apNumber) = try #require(HEVCAssembler.reassemble([ap], decodingOrderNumbers: false))
        #expect(two == [Data(vps), Data(sps)] && apNumber == nil)
        // Fragmentation: hdr(2), FU header (start, middle, end; type 19 = IDR_W_RADL), fragment bytes.
        let fragments = [Data([0x62, 0x01, 0x80 | 19, 1, 2]), Data([0x62, 0x01, 19, 3]), Data([0x62, 0x01, 0x40 | 19, 4, 5])]
        let (idr, fuNumber) = try #require(HEVCAssembler.reassemble(fragments, decodingOrderNumbers: false))
        #expect(idr == [Data([19 << 1, 0x01, 1, 2, 3, 4, 5])] && fuNumber == nil)
        // Read as a stripe stream, the same unit would lose two bytes to a DONL that is not there.
        let asStripe = try #require(HEVCAssembler.reassemble([single]))
        #expect(asStripe.0 == [Data([0x02, 0x01, 0xCC])] && asStripe.1 == 0xAABB)
        // Malformed or incomplete structures yield nothing.
        #expect(HEVCAssembler.reassemble([fragments[0]], decodingOrderNumbers: false) == nil)             // start without end
        #expect(HEVCAssembler.reassemble([fragments[1]], decodingOrderNumbers: false) == nil)             // continuation without start
        #expect(HEVCAssembler.reassemble([Data([0x60, 0x01, 0, 9, 1, 2])], decodingOrderNumbers: false) == nil)   // size beyond the payload
        #expect(HEVCAssembler.reassemble([Data([0x62, 0x01, 0x80 | 19])], decodingOrderNumbers: false) == nil)    // no fragment bytes
        #expect(HEVCAssembler.reassemble([Data([0x02, 0x01])], decodingOrderNumbers: false) == nil)       // header alone
    }

    private func rtp(_ sequence: UInt16, timestamp: UInt32, marker: Bool = true, ssrc: UInt32 = 0x60, _ payload: [UInt8]) -> Data {
        var w = ByteWriter()
        w.u8(0x80); w.u8((marker ? 0x80 : 0) | 100); w.u16(sequence); w.u32(timestamp); w.u32(ssrc)
        w.append(payload)
        return Data(w.bytes)
    }

    /// One picture per packet: `type` 1 is a dependent picture, 19 a random-access one.
    private func picture(_ sequence: UInt16, timestamp: UInt32, type: UInt8) -> Data {
        rtp(sequence, timestamp: timestamp, [type << 1, 0x01, 0x80, 0x11, 0x22])
    }

    /// The end of an IDR or a whole dependent picture can arrive before
    /// the missing fragment. Neither should make the IDR irrecoverable.
    @Test(arguments: [false, true])
    func aDelayedFirstPictureKeepsItsPlace(markerLast: Bool) {
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil,
                                     mailbox: DesktopUpdateMailbox(), evidence: EvidenceLog())
        pipeline.queue.sync {
            pipeline.configureStream(canvas: (64, 64), stripeCount: 1, ssrcToStripe: [:], decodingOrderNumbers: false)
            pipeline.updateStripeMap([0x60: 0])
            let start = rtp(65534, timestamp: .max, marker: false, [0x62, 1, 0x93, 1])
            let middle = rtp(65535, timestamp: .max, marker: false, [0x62, 1, 19, 2])
            let end = rtp(0, timestamp: .max, [0x62, 1, 0x53, 3])
            pipeline.ingest(start, arrival: 0)
            pipeline.ingest(markerLast ? middle : end, arrival: 5 * ms)
            pipeline.poll(now: 25 * ms)
            pipeline.ingest(picture(1, timestamp: 800, type: 1), arrival: 35 * ms)
            #expect(pipeline.counters.snapshot.accessUnits == 0)
            #expect(pipeline.nextDeadline == (markerLast ? 100 : 105) * ms)
            pipeline.ingest(markerLast ? end : middle, arrival: 60 * ms)
            #expect(pipeline.counters.snapshot.accessUnits == 2)
            #expect(pipeline.nextDeadline == nil)
            pipeline.ingest(picture(2, timestamp: 1600, type: 1), arrival: 61 * ms)
            pipeline.poll(now: 1_000 * ms)
            let counts = pipeline.counters.snapshot
            #expect(counts.accessUnits == 3 && counts.lostAUs == 0 && counts.recoveryRequests == 0)
        }
    }

    @Test func aPermanentGapExpiresOnceAndTheRequestedPictureCanStillReorder() {
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil,
                                     mailbox: DesktopUpdateMailbox(), evidence: EvidenceLog())
        pipeline.queue.sync {
            pipeline.configureStream(canvas: (64, 64), stripeCount: 1, ssrcToStripe: [0x60: 0], decodingOrderNumbers: false)
            func startGap(_ n: UInt16, at t: UInt64) -> Data {
                let ts = UInt32(n) * 800
                pipeline.ingest(rtp(n, timestamp: ts, marker: false, [0x62, 1, 0x93, 1]), arrival: t)
                pipeline.ingest(rtp(n + 2, timestamp: ts, [0x62, 1, 0x53, 3]), arrival: t + ms)
                pipeline.poll(now: t + 100 * ms)
                #expect(pipeline.nextDeadline == t + 101 * ms)
                return rtp(n + 1, timestamp: ts, marker: false, [0x62, 1, 19, 2])
            }
            let late = startGap(1, at: 0)
            pipeline.poll(now: 101 * ms)
            pipeline.ingest(late, arrival: 102 * ms)
            let timely = startGap(4, at: 200 * ms)
            pipeline.ingest(timely, arrival: 300 * ms)
            let counts = pipeline.counters.snapshot
            #expect(counts.lostAUs == 1 && counts.recoveryRequests == 1 && counts.accessUnits == 1)
            pipeline.resetStream()
            #expect(pipeline.nextDeadline == nil)
        }
    }

    /// The assembler of a stream without DONL hands out each picture as it
    /// completes, and decode order keeps that arrival order.
    @Test func picturesWithoutANumberAreDecodedInArrivalOrder() {
        let assembler = HEVCAssembler(decodingOrderNumbers: false, stripeForSSRC: { $0 == 0x60 ? 0 : nil })
        var order = DecodeOrderBuffer()
        var decoded: [UInt32] = []
        for (i, timestamp) in [UInt32(3000), 6000, 9000].enumerated() {
            for output in assembler.ingest(picture(UInt16(i + 1), timestamp: timestamp, type: i == 0 ? 19 : 1), arrivalNanos: UInt64(i) * ms) {
                guard case .accessUnit(let au) = output else { Issue.record("lost"); continue }
                #expect(au.donl == nil && au.stripe == 0 && au.nalUnits.first?.count == 5)
                #expect(au.containsIRAP == (i == 0) && au.isDependentPicture == (i != 0))
                for event in order.push(au, now: UInt64(i) * ms) {
                    if case .decode(let unit) = event { decoded.append(unit.rtpTimestamp) }
                }
            }
        }
        #expect(decoded == [3000, 6000, 9000] && order.heldCount == 0 && order.nextDeadline == nil)
    }

    /// 64 × 64 4:2:0 parameter sets and an IDR picture, as size-prefixed NAL units.
    private static let frame = Data(base64Encoded:
        "ABhAAQwB//8BYAAAAwCQAAADAAADAB6VmAkAKEIBAQFgAAADAJAAAAMAAAMAHqAggQWWVmkkyvAWgIAAAAMAgAAACgQAB0QBwXK0IkAADigBrx2A9wFb//JO/szw")!

    /// The parameter sets of a single picture must cover the desktop, and may
    /// exceed it by less than the padding limit at the right and bottom: the
    /// desktop is the picture's top left part. Stripes stay exactly as wide
    /// as the canvas.
    @Test func aSinglePictureMayBeLargerThanTheDesktop() {
        func layout(canvas: (Int, Int), stripes: Int) -> (layout: String?, mismatch: String?) {
            let evidence = EvidenceLog()
            let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil,
                                         mailbox: DesktopUpdateMailbox(), evidence: evidence)
            let map = Dictionary(uniqueKeysWithValues: (0..<stripes).map { (UInt32(0x60 + $0), $0) })
            let numbered = stripes > 1
            pipeline.queue.sync {
                pipeline.configureStream(canvas: canvas, stripeCount: stripes, ssrcToStripe: map, decodingOrderNumbers: numbered)
                let payload: [UInt8] = [48 << 1, 1] + (numbered ? [0, 0] : []) + [UInt8](Self.frame)
                pipeline.ingest(rtp(1, timestamp: 3000, payload), arrival: 0)
                pipeline.resetStream()
            }
            let layout = (1...8).lazy.compactMap { evidence.value("layout.gen\($0)") }.first
            return (layout, evidence.value("media.geometryMismatch"))
        }
        let exact = layout(canvas: (64, 64), stripes: 1)
        #expect(exact.mismatch == nil && exact.layout?.contains("canvas=64x64 picture=64x64") == true)
        let padded = layout(canvas: (60, 48), stripes: 1)                        // the picture is 4 wider and 16 taller
        #expect(padded.mismatch == nil && padded.layout?.contains("stripes=1 canvas=60x48 picture=64x64") == true)
        #expect(layout(canvas: (72, 64), stripes: 1).mismatch != nil)            // narrower than the desktop
        #expect(layout(canvas: (64, 72), stripes: 1).mismatch != nil)            // shorter than the desktop
        #expect(layout(canvas: (60, 64), stripes: 4).mismatch != nil)            // a stripe is never wider than the canvas
        #expect(layout(canvas: (64, 256), stripes: 4).mismatch == nil)
    }

    /// An SPS (H.265 §7.3.2.2) for an 8-bit 4:2:0 picture of the given coded size, without a conformance window.
    private static func sps(width: Int, height: Int) -> [UInt8] {
        var bits: [Bool] = []
        func u(_ value: UInt64, _ count: Int) { for i in (0..<count).reversed() { bits.append((value >> UInt64(i)) & 1 == 1) } }
        func ue(_ value: UInt64) { let x = value + 1, length = 64 - x.leadingZeroBitCount; u(0, length - 1); u(x, length) }
        u(0, 4); u(0, 3); u(1, 1)                                   // VPS id, max_sub_layers_minus1, nesting
        u(0, 2); u(0, 1); u(1, 5)                                   // profile space, tier, profile_idc (Main)
        u(0x6000_0000, 32); u(0b1001, 4); u(0, 43); u(0, 1); u(153, 8)
        ue(0); ue(1)                                                // SPS id, chroma_format_idc 1
        ue(UInt64(width)); ue(UInt64(height)); u(0, 1)              // coded size, no conformance window
        ue(0); ue(0); ue(4); u(1, 1); ue(1); ue(0); ue(0)
        u(1, 1)
        while bits.count % 8 != 0 { bits.append(false) }
        var rbsp = [UInt8](repeating: 0, count: bits.count / 8)
        for (i, bit) in bits.enumerated() where bit { rbsp[i / 8] |= 0x80 >> UInt8(i % 8) }
        var out: [UInt8] = [33 << 1, 0x01], zeros = 0               // emulation prevention
        for byte in rbsp {
            if zeros >= 2 && byte <= 3 { out.append(3); zeros = 0 }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    /// The padding of a single picture is bounded in both dimensions, at the
    /// parameter sets as at the answered canvas: fewer than 64 pixels beyond
    /// the desktop is padding, 64 or more is another picture. Without the
    /// bound a picture of any height would pass for a desktop it only begins
    /// with. Stripes may reach below the canvas, never beside it.
    @Test func theParameterSetsOfASinglePictureAreBoundedInBothDimensions() {
        /// What the pipeline makes of 192 × 192 parameter sets for a desktop of `canvas`.
        func mismatch(canvas: (Int, Int), stripes: Int = 1) -> Bool {
            let evidence = EvidenceLog()
            let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil,
                                         mailbox: DesktopUpdateMailbox(), evidence: evidence)
            let numbered = stripes > 1
            // An aggregation packet: a VPS too short for a decoder, the SPS, a PPS and a random-access picture.
            let units: [[UInt8]] = [[32 << 1, 1, 0x0C, 0x01], Self.sps(width: 192, height: 192), [34 << 1, 1, 0xC1], [19 << 1, 1, 0x80, 0x11]]
            var payload: [UInt8] = [48 << 1, 1] + (numbered ? [0, 0] : [])
            for unit in units { payload += [UInt8(unit.count >> 8), UInt8(unit.count & 0xFF)] + unit }
            pipeline.queue.sync {
                pipeline.configureStream(canvas: canvas, stripeCount: stripes,
                                         ssrcToStripe: Dictionary(uniqueKeysWithValues: (0..<stripes).map { (UInt32(0x60 + $0), $0) }),
                                         decodingOrderNumbers: numbered)
                pipeline.ingest(rtp(1, timestamp: 3000, payload), arrival: 0)
                pipeline.resetStream()
            }
            let known = (1...8).contains { evidence.value("layout.gen\($0)") != nil }
            #expect(known != (evidence.value("media.geometryMismatch") != nil), "\(canvas): parameter sets neither accepted nor refused")
            return !known
        }
        let limit = ConnectionMode.paddingLimit
        #expect(limit == 64)
        for canvas in [(192, 192), (192 - limit + 1, 192), (192, 192 - limit + 1), (192 - limit + 1, 192 - limit + 1)] {
            #expect(!mismatch(canvas: canvas), "\(canvas)")                // exact, or 63 beyond the desktop
        }
        for canvas in [(192 - limit, 192), (192, 192 - limit), (192, 64), (64, 192), (192, 16), (193, 192), (192, 193)] {
            #expect(mismatch(canvas: canvas), "\(canvas)")                 // 64 or more beyond it, or short of it
        }
        #expect(!mismatch(canvas: (192, 700), stripes: 4))                 // four stripes of 192 rows cover 700 and are clipped
        #expect(mismatch(canvas: (192, 769), stripes: 4))                  // and do not cover 769
        #expect(mismatch(canvas: (191, 768), stripes: 4) && mismatch(canvas: (129, 768), stripes: 4))
    }

    /// An acknowledgment names a decoding order number. A stream without
    /// them is never acknowledged and is not reported as acknowledging,
    /// although the Mac's answer enables acknowledgments.
    @Test func aStreamWithoutNumbersAcknowledgesNothing() throws {
        let control = try #require(UserDefaults(suiteName: "vicinia.tests.connection.\(UUID().uuidString)"))
        control.set("on", forKey: "ltrp-ack")
        for numbered in [false, true] {
            let evidence = EvidenceLog()
            let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: DesktopUpdateMailbox(), evidence: evidence)
            let mode: ConnectionMode = numbered ? .localNetwork : .internet
            let transport = MediaTransport(pipeline: pipeline, evidence: evidence, tiles: mode.tilesPerFrame,
                                           decodingOrderNumbers: mode.decodingOrderNumbers)
            let offer = try MediaOffer.make(clientName: "test", hardwareModel: "test", osBuild: "test", mode: mode)
            let sent = Recorder<Int>()
            let active = try pipeline.queue.sync {
                defer { transport.stop(); pipeline.resetStream() }
                try transport.configure(keys: offer.keys, videoSSRC: offer.videoSSRC, audioSSRC: offer.audioSSRC, offerID: 1)
                transport.onReferenceAcknowledgmentSent = { plain, _ in sent.add(plain.count) }
                transport.referenceAcknowledgments(answer: .enabled, codec: .hevc, offerID: 1, defaults: control)
                pipeline.noteHandedToDecoding(stripe: 0, donl: numbered ? 0xBEEF : nil)
                pipeline.noteHandedToDecoding(stripe: 0, donl: 0xBEEF)      // even a number could not be confirmed
                pipeline.poll(now: 1_000_000)
                return pipeline.referenceAcknowledgmentState.active
            }
            #expect(active == numbered && sent.all.count == (numbered ? 1 : 0), "numbered \(numbered)")
        }
    }

    /// The renderer presents the 8-bit two-plane formats of both chroma
    /// resolutions in either sample range, and nothing else.
    @Test func bothChromaResolutionsArePresentable() {
        #expect(DesktopRenderer.presentableRange(kCVPixelFormatType_444YpCbCr8BiPlanarFullRange) == .full)
        #expect(DesktopRenderer.presentableRange(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) == .full)
        #expect(DesktopRenderer.presentableRange(kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange) == .video)
        #expect(DesktopRenderer.presentableRange(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) == .video)
        for format in [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                       kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange] {
            #expect(DesktopRenderer.presentableRange(format) == nil)
        }
    }
}

/// A stream whose first random-access picture was sent before this side could
/// receive it shows dependent pictures only. Injected time, no network.
@Suite("Stream start")
struct StreamStartTests {
    private let ms: UInt64 = 1_000_000

    private func rtp(_ sequence: UInt16, timestamp: UInt32, ssrc: UInt32, _ payload: [UInt8]) -> Data {
        var w = ByteWriter()
        w.u8(0x80); w.u8(0x80 | 100); w.u16(sequence); w.u32(timestamp); w.u32(ssrc)
        w.append(payload)
        return Data(w.bytes)
    }

    /// One whole picture of a stream of single pictures (`type` 1 dependent, 19 random access).
    private func single(_ sequence: UInt16, type: UInt8) -> Data {
        rtp(sequence, timestamp: UInt32(sequence) * 3000, ssrc: 0x60, [type << 1, 0x01, 0x80, 0x11, 0x22])
    }

    /// One whole stripe picture with its DONL.
    private func stripe(_ index: Int, sequence: UInt16, donl: UInt16, timestamp: UInt32, type: UInt8) -> Data {
        rtp(sequence, timestamp: timestamp, ssrc: UInt32(0x60 + index), [type << 1, 0x01, UInt8(donl >> 8), UInt8(donl & 0xFF), 0x80, 0x11])
    }

    private struct Rig {
        let pipeline: MediaPipeline
        let requests = Recorder<Int>(), failures = Recorder<String>()

        init(stripes: Int) {
            pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil,
                                     mailbox: DesktopUpdateMailbox(), evidence: EvidenceLog())
            let map = Dictionary(uniqueKeysWithValues: (0..<stripes).map { (UInt32(0x60 + $0), $0) })
            let requests = self.requests, failures = self.failures
            pipeline.queue.sync {
                pipeline.configureStream(canvas: (64, 64), stripeCount: stripes, ssrcToStripe: map, decodingOrderNumbers: stripes > 1)
                pipeline.onRecoveryNeeded = { requests.add($0) }
                pipeline.onFailure = { failures.add($0) }
            }
        }
    }

    /// Dependent pictures and no random-access picture: one is requested once
    /// the wait has run out, repeated at the bounded rate of any recovery, and
    /// given up once. Further dependent pictures change nothing.
    @Test func aStreamThatBeginsWithoutARandomAccessPictureAsksForOne() {
        let rig = Rig(stripes: 1), pipeline = rig.pipeline
        let wait = MediaPipeline.startWaitNanos
        let t0: UInt64 = 1_000 * ms
        let c = pipeline.queue.sync {
            #expect(pipeline.nextDeadline == nil)
            pipeline.ingest(single(1, type: 1), arrival: t0)
            #expect(rig.requests.all.isEmpty && pipeline.nextDeadline == t0 + wait)
            pipeline.ingest(single(2, type: 1), arrival: t0 + 33 * ms)                       // the wait is not extended
            #expect(pipeline.nextDeadline == t0 + wait)
            pipeline.poll(now: t0 + wait - 1)
            #expect(rig.requests.all.isEmpty)
            pipeline.poll(now: t0 + wait)
            #expect(rig.requests.all == [0])
            #expect(pipeline.nextDeadline == t0 + wait + RecoveryRetry.intervalNanos)
            pipeline.ingest(single(3, type: 1), arrival: t0 + wait + 10 * ms)                // no second wait
            pipeline.poll(now: t0 + wait + 500 * ms)
            #expect(rig.requests.all == [0])
            pipeline.poll(now: t0 + wait + RecoveryRetry.intervalNanos)
            #expect(rig.requests.all == [0, 0] && rig.failures.all.isEmpty)
            pipeline.poll(now: t0 + wait + RecoveryRetry.limitNanos)
            pipeline.poll(now: t0 + wait + RecoveryRetry.limitNanos + 1_000 * ms)
            return pipeline.counters.snapshot
        }
        #expect(c.recoveryRequests == 1 && c.recoveryRetries == 1 && c.recoveryGiveUps == 1 && c.lostAUs == 0)
        #expect(rig.failures.all.count == 1)
    }

    /// A stream that starts with its random-access picture, or whose
    /// random-access picture comes within the wait, asks for nothing — however
    /// long it then runs.
    @Test func aStreamThatStartsInOrderAsksForNothing() {
        let wait = MediaPipeline.startWaitNanos
        for dependentFirst in [false, true] {
            let rig = Rig(stripes: 1), pipeline = rig.pipeline
            let c = pipeline.queue.sync {
                var sequence: UInt16 = 1
                if dependentFirst {
                    pipeline.ingest(single(sequence, type: 1), arrival: 0)
                    sequence += 1
                    #expect(pipeline.nextDeadline == wait)
                }
                pipeline.ingest(single(sequence, type: 19), arrival: wait - 1)
                #expect(pipeline.nextDeadline == nil)
                for i in 1...40 {
                    pipeline.ingest(single(sequence + UInt16(i), type: 1), arrival: wait + UInt64(i) * 33 * ms)
                    pipeline.poll(now: wait + UInt64(i) * 33 * ms + 1)
                }
                pipeline.poll(now: 60_000 * ms)
                return pipeline.counters.snapshot
            }
            #expect(rig.requests.all.isEmpty && rig.failures.all.isEmpty, "dependent first: \(dependentFirst)")
            #expect(c.recoveryRequests == 0 && c.recoveryRetries == 0 && c.accessUnits == (dependentFirst ? 42 : 41))
        }
    }

    /// Four stripes: the dependent stripes of the first update may complete
    /// before its random-access picture on the first stripe. Nothing is
    /// requested when that picture follows; one request when it never does.
    @Test func fourStripesAskOnlyWhenTheFirstStripeNeverBringsRandomAccess() {
        let wait = MediaPipeline.startWaitNanos
        let clean = Rig(stripes: 4)
        clean.pipeline.queue.sync {
            for i in 1...3 { clean.pipeline.ingest(stripe(i, sequence: 1, donl: UInt16(100 + i), timestamp: 9000, type: 1), arrival: UInt64(i) * ms) }
            #expect(clean.pipeline.nextDeadline == ms + wait)
            clean.pipeline.ingest(stripe(0, sequence: 1, donl: 100, timestamp: 9000, type: 19), arrival: 8 * ms)
            #expect(clean.pipeline.nextDeadline == nil)
            for update in 1...30 {
                let now = UInt64(8 + update * 16) * ms
                for i in 0...3 {
                    clean.pipeline.ingest(stripe(i, sequence: UInt16(1 + update), donl: UInt16(100 + update * 4 + i),
                                                 timestamp: UInt32(9000 + update * 1500), type: 1), arrival: now)
                }
                clean.pipeline.poll(now: now + 1)
            }
            clean.pipeline.poll(now: 30_000 * ms)
        }
        #expect(clean.requests.all.isEmpty && clean.failures.all.isEmpty)
        #expect(clean.pipeline.counters.snapshot.recoveryRequests == 0)

        // The stream is first heard from its third stripe on: no random-access picture arrives.
        let late = Rig(stripes: 4)
        late.pipeline.queue.sync {
            var donl: UInt16 = 500
            for update in 0..<8 {
                for i in (update == 0 ? 2 : 0)...3 {
                    late.pipeline.ingest(stripe(i, sequence: UInt16(1 + update), donl: donl, timestamp: UInt32(9000 + update * 1500), type: 1),
                                         arrival: UInt64(update * 16) * ms)
                    donl += 1
                }
            }
            #expect(late.requests.all.isEmpty && late.pipeline.nextDeadline == wait)
            late.pipeline.poll(now: wait)
            #expect(late.requests.all == [0])                                   // the random-access picture comes on the first stripe
            // The request is answered: the stream is anchored there and decoded from it.
            late.pipeline.ingest(stripe(0, sequence: 9, donl: donl, timestamp: 60_000, type: 19), arrival: wait + 40 * ms)
            late.pipeline.poll(now: wait + 41 * ms)
        }
        let c = late.pipeline.counters.snapshot
        #expect(late.requests.all == [0] && c.recoveryRequests == 1 && c.lostAUs == 0)
        #expect(c.orderSkips["before random access"] == 30)
    }

    /// Every offer starts a new stream: the wait of an earlier one is gone,
    /// and the new stream gets its own.
    @Test func aNewStreamOwesNothingToTheOldStart() {
        let rig = Rig(stripes: 1), pipeline = rig.pipeline
        let wait = MediaPipeline.startWaitNanos
        pipeline.queue.sync {
            pipeline.ingest(single(1, type: 1), arrival: 0)
            pipeline.resetStream()                                              // resize, new offer or teardown
            #expect(pipeline.nextDeadline == nil)
            pipeline.poll(now: 10_000 * ms)
            #expect(rig.requests.all.isEmpty)
            pipeline.ingest(single(2, type: 1), arrival: 20_000 * ms)
            pipeline.poll(now: 20_000 * ms + wait)
            #expect(rig.requests.all == [0])
        }
    }
}

@Suite("Isolated pictures", .serialized)
struct IsolatedPictureTests {
    private let ms: UInt64 = 1_000_000

    /// A desktop whose first update is presented without a time has been
    /// presented: it completes the start, a resize or a recovery like a timed
    /// one, once, and a still picture of it can be taken. Only a timed
    /// presentation counts as a new desktop.
    @Test func theFirstUpdateOfAGenerationCountsWithoutAPresentationTime() {
        typealias ID = RenderStats.UpdateID
        typealias Presentation = RenderStats.Presentation
        var v = RenderStats.Values()
        #expect(v.notePresented(ID(generation: 3, rtpTimestamp: 100), timed: false) == Presentation(outcome: .noPresentedTime, firstInGeneration: true))
        #expect(v.lastPresented == ID(generation: 3, rtpTimestamp: 100) && v.presentationsWithoutTime == 1 && v.newDesktopsPresented == 0)
        // The following updates of the generation, timed or not, are not its first.
        #expect(v.notePresented(ID(generation: 3, rtpTimestamp: 200), timed: false) == Presentation(outcome: .noPresentedTime, firstInGeneration: false))
        #expect(v.notePresented(ID(generation: 3, rtpTimestamp: 300), timed: true) == Presentation(outcome: .presented, firstInGeneration: false))
        #expect(v.notePresented(ID(generation: 3, rtpTimestamp: 300), timed: true) == Presentation(outcome: .repeated, firstInGeneration: false))
        #expect(v.newDesktopsPresented == 1 && v.repeatedUpdatePresentations == 1 && v.presentationsWithoutTime == 2)
        // A new generation (a resize, a new offer, a recovery of the decoder) starts over, timed or not.
        #expect(v.notePresented(ID(generation: 4, rtpTimestamp: 300), timed: true) == Presentation(outcome: .presented, firstInGeneration: true))
        #expect(v.notePresented(ID(generation: 5, rtpTimestamp: 300), timed: false) == Presentation(outcome: .noPresentedTime, firstInGeneration: true))
        #expect(v.lastPresented?.generation == 5)
        // The same update presented again is another presentation of the update shown last, not a new desktop.
        #expect(v.notePresented(ID(generation: 5, rtpTimestamp: 300), timed: true) == Presentation(outcome: .repeated, firstInGeneration: false))
        #expect(v.notePresented(ID(generation: 5, rtpTimestamp: 300), timed: false) == Presentation(outcome: .noPresentedTime, firstInGeneration: false))
        #expect(v.newDesktopsPresented == 2 && v.repeatedUpdatePresentations == 2 && v.presentationsWithoutTime == 4)
        // Timed presentations alone behave as they always did.
        var timed = RenderStats.Values()
        let outcomes = [(7, 1), (7, 1), (7, 2), (8, 2), (8, 2)].map { timed.notePresented(ID(generation: $0.0, rtpTimestamp: $0.1), timed: true) }
        #expect(outcomes.map(\.outcome) == [.presented, .repeated, .presented, .presented, .repeated])
        #expect(outcomes.map(\.firstInGeneration) == [true, false, false, true, false])
        #expect(timed.newDesktopsPresented == 3 && timed.repeatedUpdatePresentations == 2 && timed.presentationsWithoutTime == 0)
    }

    /// A stream of single pictures sends a picture now and then while the
    /// desktop is still. Each is drawn after a pause, and the system reports
    /// such a presentation without a time. That is progress: the session goes
    /// on. Pictures that are never drawn at all are still a stall.
    @Test func picturesPresentedWithoutATimeAreNotAStall() throws {
        let evidence = EvidenceLog()
        let mailbox = DesktopUpdateMailbox()
        let pipeline = MediaPipeline(ssrcToStripe: [:], canvas: nil, ruleOverride: nil, mailbox: mailbox, evidence: evidence)
        let transport = MediaTransport(pipeline: pipeline, evidence: evidence, tiles: 1, decodingOrderNumbers: false)
        let offer = try MediaOffer.make(clientName: "test", hardwareModel: "test", osBuild: "test", mode: .internet)
        let events = Recorder<MediaLiveness>()
        let half = 500 * ms
        try pipeline.queue.sync {
            defer { transport.stop(); pipeline.resetStream() }
            try transport.configure(keys: offer.keys, videoSSRC: offer.videoSSRC, audioSSRC: offer.audioSSRC, offerID: 1)
            transport.onLiveness = { events.add($0) }
            let host = try SRTPSession(keySalt: offer.keys.videoFromHost, inbound: false)
            // The mailbox stamps an outcome with the real clock: the pictures are laid out before it,
            // so no presentation with a time is involved and only these outcomes can count.
            let clock = DispatchTime.now().uptimeNanoseconds
            try #require(clock > 60_000 * ms, "the scenario needs a minute of uptime behind it")
            var t = clock - 60_000 * ms
            transport.checkLiveness(now: t)
            for _ in 0..<60 {                                                   // 30 s: one isolated picture every 0.5 s
                t += half
                transport.ingestVideo(try host.protectRTCP(RTCPBuild.rr(sender: 0x5150, sources: [])), now: t)
                pipeline.notePicture(now: t - 100 * ms)
                mailbox.note(UpdateRecord(), .noPresentedTime)
                transport.checkLiveness(now: t)
            }
            #expect(events.all.isEmpty && transport.counters.mediaStalls == 0)
            #expect(transport.counters.longestUnshownNanos == 0)
            // From here on the pictures arrive and nothing is drawn any more: shown at 1.5 s, one failure at the bound.
            let onset = DispatchTime.now().uptimeNanoseconds + 1_000 * ms
            t = onset
            transport.checkLiveness(now: t)                                     // a long pause: the clock restarts
            while t < onset + 13_000 * ms {
                t += half
                transport.ingestVideo(try host.protectRTCP(RTCPBuild.rr(sender: 0x5150, sources: [])), now: t)
                pipeline.notePicture(now: t)
                transport.checkLiveness(now: t)
            }
            let unshown = events.all.filter { if case .unshown = $0 { true } else { false } }
            #expect(events.all.first == .stalled(seconds: 1.5) && unshown.count == 1)
        }
    }
}

@MainActor
@Suite("Connection mode of a saved Mac", .serialized)
struct ConnectionModePreferenceTests {
    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: "vicinia connection mode \(UUID().uuidString)")
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    /// A Mac is reached over the local network until Internet is chosen for
    /// it. The choice belongs to that Mac, survives a restart and is not
    /// touched by what a session saves.
    @Test func theChoiceIsSavedPerMacAndDefaultsToLocalNetwork() async throws {
        let d = Directory()
        let store = ProfileStore(directory: d.url, legacyDefaults: nil)
        let home = try store.create(name: "Home", endpoint: ConnectionEndpoint(host: "mac.local", port: 5900), username: "anna").get()
        let away = try store.create(name: "Away", endpoint: ConnectionEndpoint(host: "10.0.0.7", port: 5900), username: "anna").get()
        #expect(store.profile(home)?.preferences.connectionMode == .localNetwork)
        #expect(store.unsavedBinding().preferences.connectionMode == .localNetwork)
        var chosen = ProfilePreferences(audio: AudioPreference(enabled: false))
        chosen.connection = ConnectionPreference(mode: .internet)
        #expect((try? store.setPreferences(away, chosen).get()) != nil)
        // A session of that Mac starts from the choice and saves its own settings beside it.
        let session = try #require(store.binding(for: away))
        #expect(session.preferences.connectionMode == .internet)
        session.save(ProfilePreferences(audio: AudioPreference(enabled: true)))
        session.save(ProfilePreferences(clipboard: ClipboardPreference(automaticSync: true)))
        await store.flush()
        #expect(store.lastWriteError == nil)
        let again = ProfileStore(directory: d.url, legacyDefaults: nil)
        #expect(again.loadIssue == nil)
        #expect(again.profile(away)?.preferences.connectionMode == .internet && again.profile(away)?.preferences.audio?.enabled == true)
        #expect(again.profile(home)?.preferences == ProfilePreferences() && again.profile(home)?.preferences.connectionMode == .localNetwork)
        #expect(again.document.defaults.connection == nil)                     // never a setting for every Mac
        // Should a document name a connection among the settings for every Mac, no Mac takes it:
        // a session reads the connection from the Mac's own preferences.
        #expect((try? again.setDefaults(ProfilePreferences(connection: ConnectionPreference(mode: .internet))).get()) != nil)
        #expect(again.binding(for: home)?.preferences.connectionMode == .localNetwork)
        #expect(again.binding(for: away)?.preferences.connectionMode == .internet)
    }

    /// The editor's picker shows a mode and stores only an Internet choice:
    /// Local Network is the unset choice, however a document spelled it.
    @Test func theEditorStoresOnlyAnInternetChoice() {
        var preferences = ProfilePreferences(pointer: PointerPreference(mode: .direct))
        let binding = MacEditor.connectionMode(Binding(get: { preferences }, set: { preferences = $0 }))
        #expect(binding.wrappedValue == .localNetwork)
        binding.wrappedValue = .internet
        #expect(preferences.connection == ConnectionPreference(mode: .internet) && binding.wrappedValue == .internet)
        binding.wrappedValue = .localNetwork
        #expect(preferences == ProfilePreferences(pointer: PointerPreference(mode: .direct)))
        preferences.connection = ConnectionPreference(mode: .localNetwork)      // as a document may name it
        #expect(binding.wrappedValue == .localNetwork)
        binding.wrappedValue = .localNetwork
        #expect(preferences.connection == nil)
    }

    /// A document written before the choice existed names no connection: every Mac in it is a Local Network Mac.
    @Test func earlierDocumentsReadAsLocalNetwork() throws {
        let json = """
        {"schemaVersion":2,"migratedLegacyDefaults":true,"defaults":{"pointer":{"mode":"direct"}},"profiles":[
        {"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","endpoint":{"host":"mac.local","port":5900},"username":"anna",
         "preferences":{"display":{"profile":"moreSpace"}},"created":"2026-11-01T10:00:00Z"}]}
        """
        let document = try ProfileStore.decode(Data(json.utf8)).get()
        let preferences = try #require(document.profiles.first).preferences
        #expect(preferences.connection == nil && preferences.connectionMode == .localNetwork)
        #expect(preferences.resolved(over: document.defaults).connectionMode == .localNetwork)
        #expect(preferences.display == DisplayPreference(profile: .moreSpace))
    }
}
