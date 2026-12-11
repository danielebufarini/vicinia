// Vicinia tests — control record layer and SRTP/SRTCP protection.
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import Vicinia

@Suite("Record layer")
struct RecordLayerTests {
    /// Reference encrypted records open and authenticate with the native record layer.
    @Test func opensOracleRecords() throws {
        let rl = try RecordLayer(rekey: OracleVectors.recordRekey, wrapKey: OracleVectors.recordWrapKey)
        var r = ByteReader(OracleVectors.recordWire)
        var messages: [[UInt8]] = []
        while r.remaining > 0 {
            let n = Int(try r.u16())
            messages.append(try rl.open(try r.take(n)))
        }
        #expect(messages == OracleVectors.recordMessages)
        #expect(rl.receiveSequence == 2)
    }

    private func pair() throws -> (RecordLayer, RecordLayer) {
        (try RecordLayer(rekey: OracleVectors.recordRekey, wrapKey: OracleVectors.recordWrapKey),
         try RecordLayer(rekey: OracleVectors.recordRekey, wrapKey: OracleVectors.recordWrapKey))
    }

    private func records(_ wire: [UInt8]) throws -> [[UInt8]] {
        var r = ByteReader(wire), out: [[UInt8]] = []
        while r.remaining > 0 { out.append(try r.take(Int(try r.u16()))) }
        return out
    }

    @Test func roundTripIncludingMultiRecordSplit() throws {
        let (a, b) = try pair()
        let big = [UInt8](repeating: 0x5A, count: 70_000)
        let recs = try records(try a.seal([0x14, 0, 0, 4, 0, 1, 0, 4]) + a.seal(big))
        #expect(recs.count == 3)
        #expect(try b.open(recs[0]) == [0x14, 0, 0, 4, 0, 1, 0, 4])
        #expect(try b.open(recs[1]) + b.open(recs[2]) == big)
    }

    @Test func alteredRecordIsFatal() throws {
        let (a, b) = try pair()
        var rec = try records(try a.seal([1, 2, 3]))[0]
        rec[rec.count - 1] ^= 0x01
        #expect(throws: RecordError.integrity(seq: 0)) { _ = try b.open(rec) }
    }

    @Test func outOfSequenceRecordIsFatal() throws {
        let (a, b) = try pair()
        _ = try a.seal([1])                                   // record 0 never delivered
        let second = try records(try a.seal([2]))[0]
        #expect(throws: RecordError.integrity(seq: 0)) { _ = try b.open(second) }
    }

    @Test(arguments: [0, 16, 17, 31, 65_536])
    func invalidFramingIsFatal(_ n: Int) {
        #expect(throws: RecordError.framing(n)) { try RecordLayer.validateLength(n) }
    }

    @Test func rekeyRotationKeepsBothSidesAligned() throws {
        let (a, b) = try pair()
        _ = try b.open(try records(try a.seal([9]))[0])
        let next = [0, 0, 0, 2] + [UInt8](repeating: 7, count: 32)
        try a.rotate(rekey: next); try b.rotate(rekey: next)
        #expect(try b.open(try records(try a.seal([8, 8]))[0]) == [8, 8])
        #expect(a.sendSequence == 2 && b.receiveSequence == 2)
        #expect(throws: RecordError.rekey) { try a.rotate(rekey: [1, 2, 3]) }
    }
}

@Suite("SRTP / SRTCP")
struct SRTPTests {
    let key = (0..<46).map { UInt8($0) }

    private func rtp(seq: UInt16, ssrc: UInt32 = 0x561B_778A) -> [UInt8] {
        var w = ByteWriter()
        w.u8(0x80); w.u8(100); w.u16(seq); w.u32(1000); w.u32(ssrc)
        w.append([0x40, 0x01, 0x00, 0x05, 1, 2, 3, 4])
        return w.bytes
    }

    @Test func roundTripAcrossSequenceWrap() throws {
        let tx = try SRTPSession(keySalt: key, inbound: false), rx = try SRTPSession(keySalt: key, inbound: true)
        for seq: UInt16 in [65_533, 65_534, 65_535, 0, 1, 2] {
            #expect([UInt8](try rx.unprotectRTP(try tx.protectRTP(rtp(seq: seq)))) == rtp(seq: seq))
        }
    }

    @Test func tamperedPacketFailsAuthentication() throws {
        let tx = try SRTPSession(keySalt: key, inbound: false), rx = try SRTPSession(keySalt: key, inbound: true)
        var p = [UInt8](try tx.protectRTP(rtp(seq: 10)))
        p[14] ^= 0xFF
        #expect(throws: SRTPError.authentication) { _ = try rx.unprotectRTP(Data(p)) }
    }

    @Test func replayedPacketIsRejected() throws {
        let tx = try SRTPSession(keySalt: key, inbound: false), rx = try SRTPSession(keySalt: key, inbound: true)
        let p = try tx.protectRTP(rtp(seq: 20))
        _ = try rx.unprotectRTP(p)
        #expect(throws: SRTPError.replay) { _ = try rx.unprotectRTP(p) }
    }

    /// The transform works on its own copy: the caller's packet stays as it
    /// was, accepted or rejected, and the result has the exact protected length.
    @Test func callerBytesAreNeverAlteredAndLengthsAreExact() throws {
        let tx = try SRTPSession(keySalt: key, inbound: false), rx = try SRTPSession(keySalt: key, inbound: true)
        let protected = try tx.protectRTP(rtp(seq: 30))
        #expect(protected.count == rtp(seq: 30).count + 10)                 // the 80-bit authentication tag
        let before = [UInt8](protected)
        let plain = try rx.unprotectRTP(protected)
        #expect([UInt8](plain) == rtp(seq: 30) && [UInt8](protected) == before)
        var tampered = try tx.protectRTP(rtp(seq: 31))
        tampered[14] ^= 0xFF
        let tamperedBytes = [UInt8](tampered)
        #expect(throws: SRTPError.authentication) { _ = try rx.unprotectRTP(tampered) }
        #expect([UInt8](tampered) == tamperedBytes)                         // nothing of the attempt reaches the caller
        let rr = RTCPBuild.rr(sender: 0x1234_5678, sources: [ReceptionReport(ssrc: 0x561B_778A, extendedSeq: 7)])
        #expect(try tx.protectRTCP(rr).count == rr.count + 4 + 10)          // SRTCP index, then the tag
    }

    /// A packet handed over as part of a larger buffer gives the same result, indexed from zero.
    @Test func aPacketInsideALargerBufferIsUnprotectedLikeAWholeOne() throws {
        let tx = try SRTPSession(keySalt: key, inbound: false), rx = try SRTPSession(keySalt: key, inbound: true)
        let protected = try tx.protectRTP(rtp(seq: 40))
        let framed = Data([0xAA, 0xBB, 0xCC]) + protected + Data([0xDD])
        let plain = try rx.unprotectRTP(framed[3 ..< 3 + protected.count])
        #expect(plain.startIndex == 0 && [UInt8](plain) == rtp(seq: 40))
        #expect([UInt8](framed) == [0xAA, 0xBB, 0xCC] + [UInt8](protected) + [0xDD])
    }

    @Test func emptyAndTruncatedPacketsAreRejected() throws {
        let rx = try SRTPSession(keySalt: key, inbound: true)
        #expect(throws: SRTPError.self) { _ = try rx.unprotectRTP(Data()) }
        #expect(throws: SRTPError.self) { _ = try rx.unprotectRTP(Data([0x80, 100, 0])) }
        #expect(throws: SRTPError.self) { _ = try rx.unprotectRTCP(Data()) }
    }

    /// A datagram in memory the caller owns, off any 32-bit boundary, is
    /// unprotected like any other and left as it was.
    @Test func anUnalignedPacketInTheCallersMemoryIsUnprotectedAndLeftAlone() throws {
        let tx = try SRTPSession(keySalt: key, inbound: false), rx = try SRTPSession(keySalt: key, inbound: true)
        let rr = RTCPBuild.rr(sender: 0x1234_5678, sources: [ReceptionReport(ssrc: 0x561B_778A, extendedSeq: 7)])
        let cases: [(protected: [UInt8], plain: [UInt8], rtcp: Bool)] = [
            ([UInt8](try tx.protectRTP(rtp(seq: 50))), rtp(seq: 50), false),
            ([UInt8](try tx.protectRTCP(rr)), rr, true)]
        for c in cases {
            let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: c.protected.count + 1, alignment: 4)
            defer { memory.deallocate() }
            let odd = UnsafeMutableRawBufferPointer(rebasing: memory[1...])
            odd.copyBytes(from: c.protected)
            let datagram = Data(bytesNoCopy: odd.baseAddress!, count: odd.count, deallocator: .none)
            let plain = try c.rtcp ? rx.unprotectRTCP(datagram) : rx.unprotectRTP(datagram)
            #expect(plain.startIndex == 0 && [UInt8](plain) == c.plain)
            #expect([UInt8](odd) == c.protected)
        }
    }

    /// libsrtp requires its packet on a 32-bit boundary, with room behind it
    /// to write into. Wherever the caller's bytes sit, the operation works on
    /// an aligned copy followed by that room, zeroed; the caller's bytes are
    /// only read, and what the operation leaves is the result.
    @Test func theOperationWorksOnAnAlignedCopyFollowedByItsRoom() throws {
        let packet = (1...13).map { UInt8($0) }
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: packet.count + 3, alignment: 4)
        defer { memory.deallocate() }
        for offset in 0..<4 {                                           // 1, 2 and 3 are off the boundary
            let source = UnsafeMutableRawBufferPointer(rebasing: memory[offset ..< offset + packet.count])
            source.copyBytes(from: packet)
            var given: (aligned: Bool, length: Int32, bytes: [UInt8])?
            let result = try SRTPSession.transform(UnsafeRawBufferPointer(source), room: 6) { buffer, length in
                given = (UInt(bitPattern: buffer) % 4 == 0, length,
                         [UInt8](UnsafeRawBufferPointer(start: buffer, count: packet.count + 6)))
                buffer.storeBytes(of: 0xFF, as: UInt8.self)             // in place, as libsrtp works
                for i in 0..<6 { buffer.storeBytes(of: 0xEE, toByteOffset: packet.count + i, as: UInt8.self) }
                length += 6
                return nil
            }
            #expect(given?.aligned == true && given?.length == 13 && given?.bytes == packet + [0, 0, 0, 0, 0, 0])
            #expect(result.startIndex == 0
                && [UInt8](result) == [0xFF] + packet.dropFirst() + [0xEE, 0xEE, 0xEE, 0xEE, 0xEE, 0xEE])
            #expect([UInt8](source) == packet)
        }
    }

    /// A result length that libsrtp cannot have meant is an error: never a
    /// trap, never a shortened packet. So is the operation's own error.
    @Test func aResultLengthOutsideTheBufferIsRejected() throws {
        let packet = [UInt8](repeating: 7, count: 20)
        func result(_ reported: Int32, room: Int = 4) throws -> Data {
            try packet.withUnsafeBytes { try SRTPSession.transform($0, room: room) { _, length in length = reported; return nil } }
        }
        for reported: Int32 in [.min, -1, 0, 25, .max] {
            #expect(throws: SRTPError.outputLength) { _ = try result(reported) }
        }
        #expect(throws: SRTPError.outputLength) { _ = try result(21, room: 0) }
        #expect(try result(1).count == 1 && result(24).count == 24)     // the whole buffer is the limit
        #expect(throws: SRTPError.authentication) {
            _ = try packet.withUnsafeBytes { try SRTPSession.transform($0, room: 4) { _, _ in .authentication } }
        }
    }

    /// A packet whose length, alone or with its room, cannot be stated to
    /// libsrtp is rejected by that length: it is not read and not handed over.
    @Test func aPacketLengthThatCannotBeStatedIsRejectedUnread() {
        var handedOver = false
        var byte: UInt8 = 0
        let lengths: [(count: Int, room: Int)] = [
            (0, 0), (0, 4), (Int(Int32.max) + 1, 0), (Int(Int32.max), 1), (100, -1), (100, Int(Int32.max)), (.max, .max)]
        for (count, room) in lengths {
            #expect(throws: SRTPError.inputLength) {
                try withUnsafeBytes(of: &byte) { one in
                    _ = try SRTPSession.transform(UnsafeRawBufferPointer(start: one.baseAddress, count: count), room: room) { _, _ in
                        handedOver = true
                        return nil
                    }
                }
            }
        }
        #expect(!handedOver)
    }

    @Test func wrongLegKeyIsRejected() throws {
        let tx = try SRTPSession(keySalt: key, inbound: false)
        let rx = try SRTPSession(keySalt: key.map { $0 ^ 0x55 }, inbound: true)
        #expect(throws: SRTPError.authentication) { _ = try rx.unprotectRTP(try tx.protectRTP(rtp(seq: 1))) }
    }

    @Test func srtcpAuthenticationAndReplay() throws {
        let tx = try SRTPSession(keySalt: key, inbound: false), rx = try SRTPSession(keySalt: key, inbound: true)
        let rr = RTCPBuild.rr(sender: 0x1234_5678, sources: [ReceptionReport(ssrc: 0x561B_778A, extendedSeq: 7)])
        let p = try tx.protectRTCP(rr)
        #expect([UInt8](try rx.unprotectRTCP(p)) == rr)
        #expect(throws: SRTPError.replay) { _ = try rx.unprotectRTCP(p) }
        var t = [UInt8](try tx.protectRTCP(rr)); t[9] ^= 1
        #expect(throws: SRTPError.authentication) { _ = try rx.unprotectRTCP(Data(t)) }
    }

    @Test func rctlLayout() {
        let p = RTCPBuild.rctl(sender: 0xA, echoTimestamp: 0x1234_5600, holdMs: 3, clockSeconds: 2, delaySeconds: 0.5,
                               received: 4097, lossBurst: 0, bandwidthKbps: 60_000)
        #expect(p.count == 32)
        #expect(Array(p[0..<4]) == [0x80, 204, 0, 7])
        #expect(Array(p[8..<12]) == Array("RCTL".utf8))
        #expect(Array(p[12..<16]) == [0x85, 0, 0, 4])
        #expect(Array(p[16..<18]) == [0x34, 0x56])                    // echo ts >> 8
        #expect(Array(p[28..<30]) == [0x00, 0x01])                    // received mod 4096
    }

    /// The loss burst takes the four bits above the packet count, saturated
    /// at 15; the count keeps its low 12 bits and no other byte changes.
    @Test func rctlLossBurstSharesItsWordWithThePacketCount() {
        func report(_ burst: Int, received: Int = 0x1ABC) -> [UInt8] {
            RTCPBuild.rctl(sender: 0x0102_0304, echoTimestamp: 0x1234_5600, holdMs: 3, clockSeconds: 2, delaySeconds: 0.5,
                           received: received, lossBurst: burst, bandwidthKbps: 60_000)
        }
        let none: [UInt8] = [0x80, 204, 0, 7, 1, 2, 3, 4, 0x52, 0x43, 0x54, 0x4C, 0x85, 0, 0, 4,
                             0x34, 0x56, 0, 0, 0, 0, 0, 3, 0x08, 0x00, 0x10, 0x00, 0x0A, 0xBC, 0xEA, 0x60]
        #expect(report(0) == none)
        for (burst, high): (Int, UInt8) in [(1, 0x1A), (7, 0x7A), (15, 0xFA), (16, 0xFA), (2999, 0xFA), (-1, 0x0A)] {
            var expected = none
            expected[28] = high
            #expect(report(burst) == expected)
        }
        #expect(Array(report(15, received: 4097)[28..<30]) == [0xF0, 0x01])
        #expect(Array(report(3, received: 0x0FFF)[28..<30]) == [0x3F, 0xFF])
    }
}
