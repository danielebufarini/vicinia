// Vicinia — libsrtp session wrapper: AES-256-ICM + HMAC-SHA1-80, 32-byte key
// + 14-byte salt, per-SSRC rollover and replay protection.
// SPDX-License-Identifier: MIT

import Foundation

enum SRTPError: Error, Equatable, CustomStringConvertible {
    case setup(UInt32)
    case authentication
    case replay
    case other(UInt32)

    /// Raised by this wrapper, in libsrtp's own terms: a packet whose length
    /// cannot be stated to libsrtp, and a result length it cannot have meant.
    static let inputLength = SRTPError.other(srtp_err_status_bad_param.rawValue)
    static let outputLength = SRTPError.other(srtp_err_status_fail.rawValue)

    var description: String {
        switch self {
        case .setup(let s): "SRTP setup failed (\(s))"
        case .authentication: "SRTP authentication failure"
        case .replay: "SRTP replay rejected"
        case .other(let s): "SRTP error \(s)"
        }
    }
}

/// One libsrtp context for one direction of one leg. Not thread-safe: owned
/// by the serial media queue.
final class SRTPSession {
    private var ctx: srtp_t?
    static let replayWindow: UInt = 1024
    private static let initialized: UInt32 = srtp_init().rawValue

    /// `keySalt` is the 46-byte blob from the 0x1c offer; `inbound` selects
    /// ssrc_any_inbound (receive) vs ssrc_any_outbound (send).
    init(keySalt: [UInt8], inbound: Bool) throws {
        guard Self.initialized == srtp_err_status_ok.rawValue else { throw SRTPError.setup(Self.initialized) }
        guard keySalt.count == 46 else { throw SRTPError.setup(0) }
        var policy = srtp_policy_t()
        srtp_crypto_policy_set_aes_cm_256_hmac_sha1_80(&policy.rtp)
        srtp_crypto_policy_set_aes_cm_256_hmac_sha1_80(&policy.rtcp)
        policy.ssrc.type = inbound ? ssrc_any_inbound : ssrc_any_outbound
        policy.window_size = Self.replayWindow
        policy.allow_repeat_tx = 0
        var key = keySalt
        let st = key.withUnsafeMutableBufferPointer { k -> srtp_err_status_t in
            policy.key = k.baseAddress
            return srtp_create(&ctx, &policy)
        }
        for i in key.indices { key[i] = 0 }
        guard st == srtp_err_status_ok else { throw SRTPError.setup(st.rawValue) }
    }

    deinit { if let ctx { srtp_dealloc(ctx) } }

    private static func map(_ st: srtp_err_status_t) -> SRTPError {
        switch st {
        case srtp_err_status_auth_fail: .authentication
        case srtp_err_status_replay_fail, srtp_err_status_replay_old: .replay
        default: .other(st.rawValue)
        }
    }

    /// nil for success, otherwise libsrtp's status as an error.
    private static func failure(_ st: srtp_err_status_t) -> SRTPError? {
        st == srtp_err_status_ok ? nil : map(st)
    }

    /// The writable room libsrtp requires behind a packet it protects: its
    /// `SRTP_MAX_TRAILER_LEN` for RTP and its `SRTP_MAX_SRTCP_TRAILER_LEN` for
    /// RTCP. Swift cannot import the second, a macro of three terms, so it is
    /// written as libsrtp defines it: the SRTCP index, then that same trailer.
    private static let rtpRoom = Int(SRTP_MAX_TRAILER_LEN)
    private static let rtcpRoom = Int(SRTP_SRCTP_INDEX_LEN) + Int(SRTP_MAX_TRAILER_LEN)

    func unprotectRTP(_ packet: Data) throws -> Data {
        try packet.withUnsafeBytes { bytes in
            try Self.transform(bytes, room: 0) { Self.failure(srtp_unprotect(ctx, $0, &$1)) }
        }
    }
    func unprotectRTCP(_ packet: Data) throws -> Data {
        try packet.withUnsafeBytes { bytes in
            try Self.transform(bytes, room: 0) { Self.failure(srtp_unprotect_rtcp(ctx, $0, &$1)) }
        }
    }
    func protectRTP(_ packet: [UInt8]) throws -> Data {
        try packet.withUnsafeBytes { bytes in
            try Self.transform(bytes, room: Self.rtpRoom) { Self.failure(srtp_protect(ctx, $0, &$1)) }
        }
    }
    func protectRTCP(_ packet: [UInt8]) throws -> Data {
        try packet.withUnsafeBytes { bytes in
            try Self.transform(bytes, room: Self.rtcpRoom) { Self.failure(srtp_protect_rtcp(ctx, $0, &$1)) }
        }
    }

    /// Runs one libsrtp operation on a copy of `packet` and returns the result.
    /// libsrtp works in place and requires of its buffer a 32-bit boundary,
    /// `room` writable bytes behind the packet, and lengths it can state in an
    /// `Int32`: the copy goes into a buffer allocated to exactly that, and the
    /// result takes the buffer over without another copy. The caller's bytes
    /// are only read, and a rejected packet yields nothing of what the
    /// operation wrote. `op` is given the buffer and the packet's length,
    /// leaves the result's length there and returns nil, or returns its error.
    /// Internal for tests.
    static func transform(_ packet: UnsafeRawBufferPointer, room: Int,
                          _ op: (UnsafeMutableRawPointer, inout Int32) -> SRTPError?) throws -> Data {
        guard let source = packet.baseAddress, let count = Int32(exactly: packet.count), count > 0,
              let room = Int32(exactly: room), room >= 0, room <= Int32.max - count else { throw SRTPError.inputLength }
        let capacity = count + room
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(capacity), alignment: MemoryLayout<UInt32>.alignment)
        buffer.copyMemory(from: source, byteCount: Int(count))
        // Zeroed, so that no result can carry bytes nobody wrote.
        (buffer + Int(count)).initializeMemory(as: UInt8.self, repeating: 0, count: Int(room))
        var length = count
        let failure = op(buffer, &length) ?? (length > 0 && length <= capacity ? nil : SRTPError.outputLength)
        if let failure {
            buffer.deallocate()
            throw failure
        }
        return Data(bytesNoCopy: buffer, count: Int(length), deallocator: .custom { bytes, _ in bytes.deallocate() })
    }
}
